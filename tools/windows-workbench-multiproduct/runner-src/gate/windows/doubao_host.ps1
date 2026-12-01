param(
    [Parameter(Mandatory)][string]$WorkDirectory,
    [ValidateSet('@@CFG:doubao.checkpoint_1_name@@')][string]$CheckpointName = '@@CFG:doubao.checkpoint_1_name@@',
    [ValidateRange(20,1800)][int]$TurnSeconds = 300,
    [ValidateSet('高')][string]$Reasoning = '高',
    [ValidateSet('Retry','Skip')][string]$RecoveryAction,
    [switch]$Probe
)
$Work = (Get-Item -LiteralPath $WorkDirectory -ErrorAction Stop).FullName
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$vmName = '@@CFG:doubao.vm_name@@'
$vmId = [guid]'@@CFG:doubao.vm_id@@'
$checkpointId = [guid]'@@CFG:doubao.checkpoint_1_id@@'
$user = '@@CFG:doubao.computer@@\@@CFG:doubao.user@@'
$gate = $PSScriptRoot
. (Join-Path $gate 'harness_guest_credential.ps1')
. (Join-Path $gate 'workbuddy_workspace_files.ps1')
$readWorkspaceFile = (Get-Item Function:\Get-WorkBuddyWorkspaceFile).ScriptBlock
$request = [IO.File]::ReadAllText((Join-Path $Work 'request.json')) | ConvertFrom-Json
$run = [string]$request.request_id
if ($run -cnotmatch '^wb-[a-f0-9]{24}$' -or (Split-Path -Leaf $Work) -cne $run) { throw 'Unexpected run identity.' }
$workspace = "C:\Users\@@CFG:doubao.user@@\Documents\DOUBAO-$($run.Substring(3))"
$guestRoot = "C:\Users\@@CFG:doubao.user@@\AppData\Local\Temp\$run"
$taskName = "$run-desktop"
$report = [ordered]@{
    RunId=$run; Activity='interface_preflight'; TaskId=$request.task_id; TaskVersion=$request.task_version
    Workspace=$workspace; VmId=[string]$vmId; CheckpointId=[string]$checkpointId
    CheckpointName=$CheckpointName; Tools=@('Hyper-V','PowerShell Direct','Windows UI Automation')
    Skills='未知，未取得原生技能配置'; Verdict='blocked'
    StartedAt=[DateTimeOffset]::Now.ToString('o'); Stage='verify_vm'
    ProductSubmissions=0; Accepted=$false; TerminalObserved=$false
    ArchiveComplete=$false; CleanRestore=$false; Outputs=@()
}
function Save-HostReport {
    $name = if ($RecoveryAction) { 'recovery-report.json' } else { 'host-report.json' }
    $path = Join-Path $Work $name
    $temporary = "$path.tmp"
    [IO.File]::WriteAllText($temporary,($report | ConvertTo-Json -Depth 12))
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary,$path,[NullString]::Value) }
    else { [IO.File]::Move($temporary,$path) }
}
function Read-GuestRecord([string]$name) {
    Invoke-Command -Session $session -ArgumentList (Join-Path $guestRoot $name) -ScriptBlock {
        param($path)
        if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) }
    }
}
function Collect-GuestRecord([string]$name) {
    $raw = Read-GuestRecord $name
    if (-not $raw) { return }
    $path = Join-Path $Work $name
    if (-not [IO.File]::Exists($path)) {
        [IO.File]::WriteAllText("$path.tmp",$raw)
        [IO.File]::Move("$path.tmp",$path)
    }
    $raw | ConvertFrom-Json
}
$session = $null
$scheduled = $false
$ownsVm = $false
$invoked = $false

function Restore-DoubaoCheckpoint {
    $target = Get-VM -Id $vmId
    if ($target.State -eq 'Running') { Stop-VM -VM $target -Confirm:$false }
    if ((Get-VM -Id $vmId).State -ne 'Off') { throw '豆包工作虚拟机没有正常关机。' }
    Restore-VMSnapshot -VMSnapshot $checkpoint[0] -Confirm:$false
    $restored = Get-VM -Id $vmId
    if ($restored.State -ne 'Off' -or $restored.ParentSnapshotId -ne $checkpointId) {
        throw '恢复后的虚拟机状态或检查点 ID 不一致。'
    }
}

function Save-DoubaoOutputs($session) {
    $results = Join-Path $Work 'results'
    [IO.Directory]::CreateDirectory($results) | Out-Null
    foreach ($relative in $request.outputs) {
        $output = Invoke-Command -Session $session -ArgumentList $workspace,$relative,512MB -ScriptBlock $readWorkspaceFile
        if (-not $output.Missing) {
            $destination = Join-Path $results $relative
            [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
            if (-not (Test-Path -LiteralPath $destination)) {
                Copy-Item -LiteralPath $output.File -Destination "$destination.incoming" -FromSession $session
                if ((Get-FileHash -LiteralPath "$destination.incoming").Hash.ToLowerInvariant() -cne $output.Sha256) {
                    throw "宿主机回收文件指纹与虚拟机不一致 $relative"
                }
                [IO.File]::Move("$destination.incoming",$destination)
            }
            $output.HostMatches = (Get-FileHash -LiteralPath $destination).Hash.ToLowerInvariant() -ceq $output.Sha256
            if (-not $output.HostMatches) { throw "已有的宿主机交付物与虚拟机不一致 $relative" }
        }
        $report.Outputs += $output | Select-Object Path,Size,Sha256,HostMatches,Missing
    }
}

try {
    Save-HostReport
    $vm = Get-VM -Id $vmId
    $checkpoint = @(Get-VMSnapshot -VM $vm | Where-Object Id -eq $checkpointId)
    $disks = @(Get-VMHardDiskDrive -VM $vm)
    if ($vm.Name -cne $vmName -or $vm.AutomaticCheckpointsEnabled -or
        $checkpoint.Count -ne 1 -or $checkpoint[0].Name -cne $checkpointName -or $disks.Count -ne 1 -or
        -not $disks[0].Path.StartsWith("@@CFG:doubao.disk_path@@",[StringComparison]::OrdinalIgnoreCase)) {
        throw 'The current VM did not match the prepared Doubao VM or the registered v2 checkpoint.'
    }
    $credential = Get-HarnessGuestCredential -VmName $vmName -RequireSaved
    if ($credential.UserName -ine $user) { throw '已保存的 Windows 凭据不属于豆包工作测试账号。' }
    if ($RecoveryAction) {
        . (Join-Path $gate 'doubao_recovery.ps1')
        Invoke-DoubaoRecovery
        return
    }
    if ($vm.State -ne 'Off' -and $vm.State -ne 'Running') { throw '豆包工作虚拟机不是可正常恢复的状态。' }
    $report.Stage='restore_before_run'
    Save-HostReport
    $ownsVm = $true
    Restore-DoubaoCheckpoint
    Start-VM -VM (Get-VM -Id $vmId) | Out-Null
    $report.Stage='wait_for_desktop'
    Save-HostReport
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(150)
    do {
        try {
            if (-not $session) { $session = New-PSSession -VMId $vmId -Credential $credential }
            $signIn = Invoke-Command -Session $session -ScriptBlock {
                [pscustomobject]@{
                    Computer=$env:COMPUTERNAME; Profile=$env:USERPROFILE
                    ConsoleUser=(Get-CimInstance Win32_ComputerSystem).UserName
                    Explorer=@(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object SessionId -gt 0).Count
                }
            }
            if ($signIn.Computer -ceq '@@CFG:doubao.computer@@' -and $signIn.Profile -ieq 'C:\Users\@@CFG:doubao.user@@' -and
                $signIn.ConsoleUser -ieq $user -and $signIn.Explorer -eq 1) { break }
        } catch {
            if ($session) { Remove-PSSession $session }
            $session = $null
        }
        Start-Sleep -Seconds 3
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $session -or $signIn.ConsoleUser -ine $user -or $signIn.Computer -cne '@@CFG:doubao.computer@@' -or
        $signIn.Profile -ine 'C:\Users\@@CFG:doubao.user@@' -or $signIn.Explorer -ne 1) {
        throw '从 v2 启动后没有核实到预期的 Windows 自动登录桌面。'
    }
    $desktop = Invoke-Command -Session $session -ScriptBlock {
        $shell = @(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object SessionId -gt 0)
        $registry = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        [pscustomobject]@{ Computer=$env:COMPUTERNAME; Profile=$env:USERPROFILE
            ConsoleUser=(Get-CimInstance Win32_ComputerSystem).UserName
            BootUtc=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
            Sessions=@($shell | Select-Object -ExpandProperty SessionId -Unique)
            AppVersion=@(foreach ($key in $registry) {
                Get-ItemProperty -Path "$key\*" -ErrorAction SilentlyContinue |
                    Where-Object { $_.DisplayName -match '^(?:豆包工作|Doubao\s*Work)$' } |
                    Select-Object -ExpandProperty DisplayVersion
            })
            LauncherVersion=(Get-Item -LiteralPath (Join-Path $env:LOCALAPPDATA 'DoubaoWork\Application\DoubaoWork.exe')).VersionInfo.FileVersion }
    }
    if ($desktop.Computer -cne '@@CFG:doubao.computer@@' -or $desktop.Profile -ine 'C:\Users\@@CFG:doubao.user@@' -or
        $desktop.ConsoleUser -ine $user -or $desktop.Sessions.Count -ne 1) { throw 'The automatic Windows desktop is not ready.' }
    $report.Desktop = $desktop | Select-Object Computer,Profile,ConsoleUser,BootUtc,Sessions,AppVersion,LauncherVersion
    $report.ProductVersion = @{ InstalledRegistration=@($desktop.AppVersion); LauncherFile=$desktop.LauncherVersion; ActiveBuild='未知' }
    $report.Stage = 'stage_workspace'
    Save-HostReport
    $addresses = @(Get-NetIPAddress -AddressState Preferred | Where-Object {
        $_.IPAddress -notin @('127.0.0.1','::1') -and $_.IPAddress -notlike 'fe80:*'
    } | Select-Object -ExpandProperty IPAddress -Unique)
    if (-not $addresses.Count) { throw '未找到可核对的宿主机地址。' }
    $stage = @{ Workspace=$workspace; GuestRoot=$guestRoot; Rule=$run; Addresses=$addresses
        Paths=@($request.inputs | ForEach-Object path) + @($request.outputs) }
    $report.Isolation = Invoke-Command -Session $session -ArgumentList $stage -ScriptBlock {
        param($stage)
        $ErrorActionPreference = 'Stop'
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
        if (-not $profiles.Count -or @($profiles | Where-Object Enabled -ne 'True').Count -or
            @(Get-SmbMapping -ErrorAction SilentlyContinue).Count -or
            @(Get-SmbConnection -ErrorAction SilentlyContinue).Count -or
            @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4').Count -or
            (Test-Path -LiteralPath '\\tsclient\C' -ErrorAction SilentlyContinue)) {
            throw '豆包虚拟机的防火墙或共享文件夹状态与预期不符。'
        }
        $ruleArgs = @{ Name=$stage.Rule; DisplayName=$stage.Rule; Direction='Outbound'; Action='Block'
            Protocol='TCP'; RemotePort=@('139','445'); RemoteAddress=[string[]]$stage.Addresses; Profile='Any' }
        New-NetFirewallRule @ruleArgs | Out-Null
        $rule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $stage.Rule
        if ($rule.Enabled -ne 'True' -or $rule.Action -ne 'Block' -or $rule.Direction -ne 'Outbound' -or
            (Compare-Object @($stage.Addresses) @($rule | Get-NetFirewallAddressFilter | ForEach-Object RemoteAddress)) -or
            (Compare-Object @('139','445') @($rule | Get-NetFirewallPortFilter | ForEach-Object RemotePort))) {
            throw '虚拟机到宿主机的 SMB 阻止规则未生效。'
        }
        foreach ($target in $stage.Workspace,$stage.GuestRoot) {
            $parent = Get-Item -LiteralPath (Split-Path -Parent $target) -Force
            if (-not $parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                (Test-Path -LiteralPath $target)) { throw '本场工作目录或控制目录与预期不符。' }
            [IO.Directory]::CreateDirectory($target) | Out-Null
        }
        foreach ($path in $stage.Paths) {
            $full = [IO.Path]::GetFullPath((Join-Path $stage.Workspace $path))
            if (-not $full.StartsWith("$($stage.Workspace)\",[StringComparison]::OrdinalIgnoreCase)) {
                throw '题包路径超出虚拟机独立目录。'
            }
            [IO.Directory]::CreateDirectory((Split-Path -Parent $full)) | Out-Null
        }
        [pscustomobject]@{ HostSmbBlocked=$true; NoMappedFileShares=$true; Rule=$stage.Rule }
    } | Select-Object HostSmbBlocked,NoMappedFileShares,Rule
    $packageRoot = Split-Path -Parent $request.task_file
    foreach ($file in $request.inputs) {
        $source = Get-WorkBuddyWorkspaceFile $packageRoot $file.path 512MB
        if ($source.Missing -or $source.Sha256 -cne $file.sha256) { throw "题包输入发生变化 $($file.path)" }
        Copy-Item -LiteralPath $source.File -Destination (Join-Path $workspace $file.path) -ToSession $session
        $staged = Invoke-Command -Session $session -ArgumentList $workspace,$file.path,512MB -ScriptBlock $readWorkspaceFile
        if ($staged.Missing -or $staged.Sha256 -cne $file.sha256) { throw "虚拟机输入校验失败 $($file.path)" }
    }
    $plan = [ordered]@{ RunId=$run; VmId=[string]$vmId; CheckpointId=[string]$checkpointId; Workspace=$workspace
        Prompt=$request.prompt; PromptSha256=$request.prompt_sha256; Inputs=@($request.inputs); Outputs=@($request.outputs)
        Probe=$Probe.IsPresent; TurnSeconds=$TurnSeconds; Reasoning=$Reasoning }
    Invoke-Command -Session $session -ArgumentList $guestRoot,($plan | ConvertTo-Json -Depth 6) -ScriptBlock {
        param($root,$json)
        [IO.File]::WriteAllText((Join-Path $root 'plan.json'),$json)
    }
    foreach ($script in 'doubao_desktop.ps1','doubao_desktop_setup.ps1','workbuddy_workspace_files.ps1') {
        Copy-Item -LiteralPath (Join-Path $gate $script) -Destination (Join-Path $guestRoot $script) -ToSession $session
    }
    $report.Stage='desktop_ready_check'
    Save-HostReport
    Invoke-Command -Session $session -ArgumentList $guestRoot,$taskName,$user,$TurnSeconds -ScriptBlock {
        param($root,$name,$user,$turnSeconds)
        $script = Join-Path $root 'doubao_desktop.ps1'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "' + $script + '"'
        $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds ($turnSeconds + 240))
        Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings | Out-Null
    }
    $scheduled = $true
    Invoke-Command -Session $session -ArgumentList $taskName -ScriptBlock { param($name) Start-ScheduledTask -TaskName $name }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TurnSeconds + 230)
    $copiedRelease = $false
    $accepted = $null
    do {
        $ready = Collect-GuestRecord 'dispatch-ready.json'
        $releasePath = Join-Path $Work 'dispatch-release.json'
        if (-not $Probe -and $ready -and -not $copiedRelease -and [IO.File]::Exists($releasePath)) {
            $release = [IO.File]::ReadAllText($releasePath) | ConvertFrom-Json
            if ($release.RunId -cne $run -or $release.PromptSha256 -cne $request.prompt_sha256) { throw 'The host release belongs to a different run.' }
            $guestRelease = Join-Path $guestRoot 'dispatch-release.json'
            Copy-Item -LiteralPath $releasePath -Destination "$guestRelease.incoming" -ToSession $session
            Invoke-Command -Session $session -ArgumentList $guestRelease -ScriptBlock {
                param($path)
                [IO.File]::Move("$path.incoming",$path)
            }
            $copiedRelease = $true
        }
        if (-not $invoked) {
            $attempted = Collect-GuestRecord 'dispatch-attempted.json'
            if ($attempted) { $report.DispatchAttempted = $true }
            $dispatch = Collect-GuestRecord 'dispatch-invoked.json'
            if ($dispatch) {
                $invoked = $true
                $report.ProductSubmissions=1
                $report.Activity='product_run'
                $report.InvokedAt=$dispatch.InvokedAt
                $report.Stage='observing_product'
                Save-HostReport
            }
        }
        if ($invoked -and -not $accepted) {
            $accepted = Collect-GuestRecord 'first-accepted.json'
            if ($accepted.RunId -ceq $run -and $accepted.ExactConversationPrompt -eq 1) {
                $report.Accepted=$true
                Save-HostReport
            }
        }
        $ui = Collect-GuestRecord 'desktop-result.json'
        if ($ui) { break }
        Start-Sleep -Milliseconds 750
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $ui -or $ui.RunId -cne $run) { throw 'The interactive desktop did not publish a matching result.' }
    $report.Accepted = $ui.Accepted -eq $true
    $report.TerminalObserved = $ui.TerminalObserved -eq $true
    $report.Model = $ready.Model
    $report.Reasoning = $ready.Reasoning
    $report.ReasoningBefore = $ui.ReasoningBefore
    $report.Permissions = $ready.Permission
    $report.TerminalCriterion = $ui.TerminalCriterion
    $report.PreparationStage = $ui.PreparationStage
    $report.ObservationLimitAt = $ui.ObservationLimitAt
    if ($ui.Error) { $report.Error = $ui.Error }
    if ($Probe -and -not $ui.Error -and $ready.Reasoning -ceq $Reasoning -and -not $invoked) {
        $report.Stage='probe_complete'
        $report.Verdict='pass'
    } elseif ($invoked) {
        $report.Stage='collect_output'
        Save-HostReport
        Save-DoubaoOutputs $session
        if ($report.Accepted -and $report.TerminalObserved) {
            $report.ArchiveComplete=$true
            $report.Verdict='pass'
            $report.Stage='ready_to_close'
        }
    }
    if ($report.Verdict -ne 'pass' -and -not $report.Error) {
        $report.Error='未取得完整的提交、接收及结束证据。'
    }
} catch {
    $report.Error=$_.Exception.Message
} finally {
    if ($session) {
        if ($scheduled) {
            Invoke-Command -Session $session -ArgumentList $taskName -ErrorAction SilentlyContinue -ScriptBlock {
                param($name)
                if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
                    $task = Get-ScheduledTask -TaskName $name
                    if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
                    Unregister-ScheduledTask -TaskName $name -Confirm:$false
                }
            }
        }
        Remove-PSSession $session
    }
    $noRelease = -not (Test-Path -LiteralPath (Join-Path $Work 'dispatch-release.json'))
    $noReady = -not (Test-Path -LiteralPath (Join-Path $Work 'dispatch-ready.json'))
    if ($ownsVm -and ($report.ArchiveComplete -or ($noRelease -and ($Probe -or $noReady)))) {
        try {
            Restore-DoubaoCheckpoint
            $report.RestoredState='Off'
            $report.RestoredCheckpointId=[string]$checkpointId
            $report.CleanRestore=$true
        } catch {
            $report.Verdict='blocked'
            $report.Error="恢复豆包工作基线失败 $($_.Exception.Message)"
        }
    }
    $report.FinishedAt=[DateTimeOffset]::Now.ToString('o')
    Save-HostReport
}
if ($report.Verdict -ne 'pass') { exit 1 }
