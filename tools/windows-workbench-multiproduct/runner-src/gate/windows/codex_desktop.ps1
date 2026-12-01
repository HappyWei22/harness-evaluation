$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$plan = [IO.File]::ReadAllText((Join-Path $root 'plan.json')) | ConvertFrom-Json
$result = [ordered]@{
    RunId = $plan.RunId; ProductSubmissions = 0; ProductVersion = 'unknown'
    StartedAt = [DateTimeOffset]::UtcNow.ToString('o'); Stage = 'launch'; Error = $null
}

function Write-CodexJson($name, $value) {
    $path = Join-Path $root $name
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, ($value | ConvertTo-Json -Depth 16))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Get-CodexWindow {
    $windows = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $desktopId -and $_.MainWindowHandle -ne [IntPtr]::Zero -and
            $_.Path -ieq $exe })
    if ($windows.Count -eq 1) {
        return [Windows.Automation.AutomationElement]::FromHandle($windows[0].MainWindowHandle)
    }
}

function Get-CodexControls($window) {
    $window.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition) |
        Where-Object { -not $_.Current.IsOffscreen }
}

try {
    $desktopId = (Get-Process -Id $PID).SessionId
    if ($desktopId -le 0 -or $env:COMPUTERNAME -ne '@@CFG:codex.computer@@' -or $env:USERNAME -ne '@@CFG:codex.user@@') {
        throw 'Unexpected Codex desktop identity.'
    }
    $app = Get-AppxPackage -Name 'OpenAI.Codex'
    if (-not $app -or -not $app.InstallLocation) { throw 'The OpenAI Codex desktop package is missing.' }
    $result.ProductVersion = [string]$app.Version
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $manifest = Get-AppxPackageManifest -Package $app.PackageFullName
    $entry = $manifest.SelectSingleNode("//*[local-name()='Applications']/*[local-name()='Application' and @Id='App']")
    if (-not $entry) { throw 'The Codex desktop entry is missing from its package.' }
    $exe = Join-Path $app.InstallLocation ($entry.GetAttribute('Executable').Replace('/','\'))
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'The Codex desktop executable is missing.' }
    $window = Get-CodexWindow
    if (-not $window) {
        $result.ExecutableName = Split-Path -Leaf $exe
        $result.LaunchProcessId = (Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe) -ArgumentList '--force-renderer-accessibility=complete' -PassThru).Id
    }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
    do {
        $window = Get-CodexWindow
        if ($window) { break }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $window) {
        $result.Processes = @(Get-Process -Name '*codex*','*chatgpt*' -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{ Name = $_.ProcessName; SessionId = $_.SessionId
                HasWindow = $_.MainWindowHandle -ne [IntPtr]::Zero; Path = $_.Path }
        })
        throw 'The Codex desktop window did not appear.'
    }
    $until = [DateTimeOffset]::UtcNow.AddSeconds(30)
    do {
        $controls = @(Get-CodexControls $window)
        if (@($controls | Where-Object { $_.Current.ClassName -notlike 'ChromeNode*' -and
                $_.Current.ControlType -in @([Windows.Automation.ControlType]::Button,[Windows.Automation.ControlType]::Edit) }).Count -gt 1) { break }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $until)
    $result.Stage = 'inspect'
    $result.ControlCount = $controls.Count
    $result.ControlTypes = @($controls | Group-Object { $_.Current.ControlType.ProgrammaticName } | Select-Object Name,Count)
    $result.VisibleControls = @($controls | Select-Object -First 250 | ForEach-Object {
        $current = $_.Current
        if ($current.Name -or $current.AutomationId -or $current.IsKeyboardFocusable) {
            $name = if ($current.Name -match '(?i)codex|chatgpt|^log.?in|^sign.?in|^continue\b|^get started$|登录|开始|project|folder|workspace|项目|文件夹|工作区|^send$|发送|message|ask|prompt|权限|permission|model|模型|default|本地|local|open|打开|select|选择|new thread|新建|沙盒|sandbox|连接|connect|sign up|retry|try again') {
                $current.Name
            }
            [pscustomobject]@{ Name = $name; Type = $current.ControlType.ProgrammaticName
                Id = $current.AutomationId; Class = $current.ClassName; Enabled = $current.IsEnabled
                Focusable = $current.IsKeyboardFocusable
                Patterns = @($_.GetSupportedPatterns() | ForEach-Object ProgrammaticName) }
        }
    })
    if ($plan.Mode -ne 'run' -and $controls.Count -lt 30) {
        Add-Type -AssemblyName System.Drawing
        $bounds = $window.Current.BoundingRectangle
        if ($bounds.Width -ge 100 -and $bounds.Height -ge 100 -and $bounds.Width -le 3840 -and $bounds.Height -le 2160) {
            $bitmap = [Drawing.Bitmap]::new([int]$bounds.Width,[int]$bounds.Height)
            $graphics = [Drawing.Graphics]::FromImage($bitmap)
            try {
                $graphics.CopyFromScreen([int]$bounds.X,[int]$bounds.Y,0,0,$bitmap.Size)
                $bitmap.Save((Join-Path $root 'window.png'), [Drawing.Imaging.ImageFormat]::Png)
            } catch {
                $result.WindowCaptureError = $_.Exception.Message
            } finally {
                $graphics.Dispose()
                $bitmap.Dispose()
            }
        }
    }
    $result.Stage = 'inspected'
    if ($plan.Mode -eq 'probe') { return }
    $controls = @(Get-CodexControls $window)
    if (@($controls | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.Name -match '^(Log in|Sign in|Continue with ChatGPT|Sign in with ChatGPT|使用 ChatGPT 登录|登录)(\s|$)'
    }).Count) {
        throw 'The restored Codex desktop requires account sign-in.'
    }
    . (Join-Path $root 'codex_task_ui.ps1')
    . (Join-Path $root 'codex_native_events.ps1')
    . (Join-Path $root 'workbuddy_workspace_files.ps1')
    $result.Stage = 'workspace'
    Set-CodexWorkspace $window $plan
    $result.Stage = 'workspace_trust'
    Confirm-CodexWorkspaceTrust $window $plan
    Assert-CodexWorkspace $window $plan
    $result.Stage = 'draft'
    $null = Set-CodexForeground $window
    $composer = Get-CodexComposer $window
    $before = Read-CodexDraft $composer
    if (-not [String]::IsNullOrWhiteSpace($before) -and $before.Trim() -notin @('随心输入','Ask anything')) {
        throw 'The new Codex composer already contains a draft.'
    }
    Set-CodexControlText $composer $plan.Prompt
    if ((Get-CodexTextHash (Read-CodexDraft $composer)) -cne $plan.PromptSha256) {
        throw 'The drafted text did not match the frozen prompt.'
    }
    $send = Get-CodexSend $window
    Assert-CodexWorkspace $window $plan
    Assert-CodexStagedInputs $plan
    $result.Stage = 'draft_verified'
    $result.DraftVerified = $true
    $result.Workspace = $plan.Workspace
    if ($plan.Mode -eq 'prepare') { return }

    $binding = [ordered]@{
        RunId = $plan.RunId; VmId = $plan.VmId; CheckpointId = $plan.CheckpointId; Workspace = $plan.Workspace
        PromptSha256 = $plan.PromptSha256; Inputs = @($plan.Inputs); Outputs = @($plan.Outputs)
        VerifiedDraft = $true; SendEnabled = $true
    }
    Write-CodexJson 'dispatch-ready.json' $binding
    $readyHash = (Get-FileHash -LiteralPath (Join-Path $root 'dispatch-ready.json')).Hash.ToLowerInvariant()
    $releasePath = Join-Path $root 'dispatch-release.json'
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
    do {
        if (Test-Path -LiteralPath $releasePath -PathType Leaf) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not (Test-Path -LiteralPath $releasePath -PathType Leaf)) { throw 'No one-time Codex submission permit arrived.' }
    $release = [IO.File]::ReadAllText($releasePath) | ConvertFrom-Json
    if ($release.RunId -cne $plan.RunId -or $release.PermitId -cnotmatch '^[a-f0-9]{32}$' -or
        $release.BindingSha256 -cne $readyHash -or ([DateTimeOffset]$release.ExpiresAt) -le [DateTimeOffset]::UtcNow) {
        throw 'The Codex submission permit expired or was bound to a different draft.'
    }
    Assert-CodexWorkspace $window $plan
    if ((Get-CodexTextHash (Read-CodexDraft (Get-CodexComposer $window))) -cne $plan.PromptSha256) {
        throw 'The Codex draft changed after the submission permit was obtained.'
    }
    Assert-CodexStagedInputs $plan
    $send = Get-CodexSend $window
    if (Test-Path -LiteralPath (Join-Path $root 'dispatch-attempted.json')) { throw 'This Codex run already attempted submission.' }
    $attemptedAt = [DateTimeOffset]::UtcNow
    Write-CodexJson 'dispatch-attempted.json' @{ RunId = $plan.RunId; At = $attemptedAt.ToString('o'); PermitId = $release.PermitId }
    $result.Stage = 'one_send_attempt'
    $result.ProductSubmissions = 'unconfirmed'
    Invoke-CodexControl $send
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($plan.TurnSeconds)
    do {
        $native = Find-CodexNativeTurn $plan $attemptedAt
        if ($native) {
            $result.Accepted = $true
            $result.ProductSubmissions = 1
            $result.NativeEvidence = $native
            if ($native.Model) { $result.Model = $native.Model }
            $result.CodexPermissions = @{ ApprovalPolicy = $native.ApprovalPolicy; SandboxPolicy = $native.SandboxPolicy }
            if ($native.TerminalStatus) {
                $result.TerminalObserved = $true
                $result.TerminalStatus = $native.TerminalStatus
                $result.Stage = 'terminal_observed'
                return
            }
        }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw 'The Codex native log did not confirm that the submitted turn finished before the deadline.'
} catch {
    $result.Error = $_.Exception.Message
} finally {
    $result.FinishedAt = [DateTimeOffset]::UtcNow.ToString('o')
    Write-CodexJson 'desktop-result.json' $result
}
