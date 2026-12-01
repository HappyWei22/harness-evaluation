$ErrorActionPreference = 'Stop'
$root = (Get-Location).Path
$request = Get-Content -LiteralPath (Join-Path $root 'request.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$result = [ordered]@{
    Mode = $request.Mode
    StartedAt = (Get-Date).ToString('o')
    SessionId = (Get-Process -Id $PID).SessionId
    ProductSubmissions = 0
    Error = $null
}

function Get-WorkBuddyWindow($exe) {
    $deadline = (Get-Date).AddSeconds(65)
    do {
        $processes = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $exe -and $_.SessionId -eq $result.SessionId })
        $windows = @(foreach ($candidate in $processes) {
            $handle = $candidate.MainWindowHandle
            if ($handle -eq [IntPtr]::Zero) { continue }
            try { $element = [Windows.Automation.AutomationElement]::FromHandle($handle) } catch { continue }
            $rect = $element.Current.BoundingRectangle
            [pscustomobject]@{
                Process = $candidate
                Element = $element
                Class = $element.Current.ClassName
                Width = $rect.Width
                Height = $rect.Height
                Area = $rect.Width * $rect.Height
            }
        })
        $result.WindowCandidates = @($windows | Select-Object @{n='ProcessId';e={$_.Process.Id}},Class,Width,Height)
        $main = @($windows | Where-Object { $_.Width -ge 480 -and $_.Height -ge 320 } | Sort-Object Area -Descending)
        if ($main.Count -eq 1 -or ($main.Count -gt 1 -and $main[0].Area -gt 1.2 * $main[1].Area)) {
            return $main[0]
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw 'A unique main WorkBuddy window did not appear in the test desktop.'
}

function Get-VisibleControls($element) {
    $condition = [Windows.Automation.Condition]::TrueCondition
    $element.FindAll([Windows.Automation.TreeScope]::Descendants, $condition) |
        Where-Object { -not $_.Current.IsOffscreen }
}

function Describe-Control($element) {
    $c = $element.Current
    [pscustomobject]@{
        Name = $c.Name
        Type = $c.ControlType.ProgrammaticName
        Id = $c.AutomationId
        Class = $c.ClassName
        Help = $c.HelpText
        Focusable = $c.IsKeyboardFocusable
        Focused = $c.HasKeyboardFocus
        Enabled = $c.IsEnabled
        Patterns = @($element.GetSupportedPatterns() | ForEach-Object ProgrammaticName)
    }
}

try {
    if ($result.SessionId -eq 0 -or $env:USERNAME -ne '@@CFG:workbuddy.user@@') { throw 'Wrong interactive Windows session.' }
    if ($request.Mode -eq 'install') {
        $setup = Start-Process -FilePath $request.Installer -WorkingDirectory (Split-Path $request.Installer -Parent) -ArgumentList '/S' -PassThru
        if (-not $setup.WaitForExit(180000)) { throw 'The signed WorkBuddy installer is still running after three minutes.' }
        $result.SetupExitCode = $setup.ExitCode
        if ($setup.ExitCode -ne 0) { throw "WorkBuddy setup exited with $($setup.ExitCode)." }
    } else {
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
        $exe = $request.Executable
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Configured WorkBuddy executable not found.' }
        if ($request.Mode -eq 'close') {
            $running = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -eq $exe -and $_.SessionId -eq $result.SessionId -and $_.MainWindowHandle -ne [IntPtr]::Zero })
            $result.WindowCloseRequested = @($running | ForEach-Object { $_.CloseMainWindow() })
        } else {
            $existing = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -eq $exe -and $_.SessionId -eq $result.SessionId -and $_.MainWindowHandle -ne [IntPtr]::Zero })
            $result.WindowAlreadyOpen = [bool]$existing.Count
            if (-not $existing.Count) {
                if ($request.AccessibilityArgument) {
                    Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe -Parent) -ArgumentList $request.AccessibilityArgument
                } else {
                    Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe -Parent)
                }
            }
            $selected = Get-WorkBuddyWindow $exe
            $process = $selected.Process
            Start-Sleep -Seconds 3
            $window = $selected.Element
            $result.Window = Describe-Control $window
            $result.ProcessId = $process.Id
            if ($request.AccessibilityArgument) {
                $commandLine = (Get-CimInstance Win32_Process -Filter "ProcessId=$($process.Id)").CommandLine
                $result.AccessibilityArgumentObserved = -not @($request.AccessibilityArgument.Split(' ') |
                    Where-Object { $commandLine -notmatch [regex]::Escape($_) }).Count
                $until = (Get-Date).AddSeconds(28)
                do {
                    $visible = @(Get-VisibleControls $window)
                    if ($visible.Count -gt 8) { break }
                    Start-Sleep -Seconds 2
                } while ((Get-Date) -lt $until)
            }
            $result.Executable = $process.Path
            $result.ProductVersion = (Get-Item -LiteralPath $process.Path).VersionInfo.ProductVersion
            if ($request.RequestedModel) {
                $source = [IO.File]::ReadAllText((Join-Path $root 'workbuddy_model_ui.ps1'))
                . ([scriptblock]::Create($source))
                Set-WorkBuddyModel $request.RequestedModel
            }
            if ($request.Mode -in @('workspace','diagnostic')) {
                $source = [IO.File]::ReadAllText((Join-Path $root 'workbuddy_workspace_ui.ps1'))
                . ([scriptblock]::Create($source))
            }
            if ($request.Mode -eq 'diagnostic') {
                $source = [IO.File]::ReadAllText((Join-Path $root 'workbuddy_copy_line_ui.ps1'))
                . ([scriptblock]::Create($source))
            }
            $result.Controls = @(Get-VisibleControls $window | Select-Object -First 260 | ForEach-Object { Describe-Control $_ })
        }
    }
    $result.Outcome = 'pass'
} catch {
    $result.Error = $_ | Out-String
    $result.Outcome = 'blocked'
    if ($window) {
        try {
            $result.Controls = @(Get-VisibleControls $window | Select-Object -First 260 | ForEach-Object { Describe-Control $_ })
        } catch { $result.ControlReadError = $_.Exception.Message }
    }
} finally {
    $result.FinishedAt = (Get-Date).ToString('o')
    $temp = Join-Path $root 'desktop-result.tmp'
    $result | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temp -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination (Join-Path $root 'desktop-result.json')
}
