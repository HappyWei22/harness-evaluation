param(
    [Parameter(Mandatory)][string]$WorkDirectory,
    [string]$CheckpointName = '@@CFG:yuanbao.checkpoint_1_name@@',
    [ValidateRange(20,1800)][int]$TurnSeconds = 300,
    [switch]$Probe,
    [switch]$Resume,
    [switch]$Skip,
    [switch]$SaveFailureProbe,
    [string]$SaveFailureRunId
)
$Work = (Get-Item -LiteralPath $WorkDirectory -ErrorAction Stop).FullName
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$vmName = '@@CFG:yuanbao.vm_name@@'
$vmId = [guid]'@@CFG:yuanbao.vm_id@@'
$user = '@@CFG:yuanbao.computer@@\@@CFG:yuanbao.user@@'
$gate = $PSScriptRoot
$registered = [IO.File]::ReadAllText((Join-Path $gate 'yuanbao_checkpoints.json')) | ConvertFrom-Json
$targetCheckpoint = $registered.PSObject.Properties[$CheckpointName]
if (-not $targetCheckpoint -or $targetCheckpoint.Name -cne $CheckpointName) {
    throw '元宝检查点没有登记。'
}
$checkpointId = [guid]$targetCheckpoint.Value
. (Join-Path $gate 'harness_guest_credential.ps1')
. (Join-Path $gate 'workbuddy_workspace_files.ps1')
$readWorkspaceFile = (Get-Item Function:\Get-WorkBuddyWorkspaceFile).ScriptBlock
$request = [IO.File]::ReadAllText((Join-Path $Work 'request.json')) | ConvertFrom-Json
$delivery = [IO.File]::ReadAllText((Join-Path $Work 'delivery-plan.json')) | ConvertFrom-Json
$run = [string]$request.request_id
if ($run -cnotmatch '^(?:wb|yb)-[a-f0-9]{24}$' -or (Split-Path -Leaf $Work) -cne $run) { throw 'Unexpected run identity.' }
if (($SaveFailureProbe -and -not $Probe) -or ($SaveFailureRunId -and
    ($SaveFailureRunId -cne $run -or $Resume -or $Skip -or
    (-not $SaveFailureProbe -and ($delivery.Outputs.Count -ne 1 -or $delivery.Outputs[0].path -cne 'output/result.txt'))))) {
    throw '首次保存故障的场次或文件绑定不符。'
}
$workspace = "C:\Users\@@CFG:yuanbao.user@@\Documents\YUANBAO-$($run.Substring(3))"
$guestRoot = "C:\Users\@@CFG:yuanbao.user@@\AppData\Local\Temp\$run"
$taskName = "$run-desktop"
$reportName = 'host-report.json'
if ($Resume -or $Skip) {
    if ($Probe) { throw '零提交预检无法恢复为原场观察。' }
    $taskName = "$run-resume-" + [guid]::NewGuid().ToString('N').Substring(0,12)
    $guestRoot = Join-Path $guestRoot $taskName
    $reportName = 'recovery-report.json'
}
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
    $path = Join-Path $Work $reportName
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
function Collect-GuestRecord([string]$name,[string]$destinationName=$name) {
    $raw = Read-GuestRecord $name
    if (-not $raw) { return }
    $path = Join-Path $Work $destinationName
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

function Restore-YuanbaoCheckpoint {
    $target = Get-VM -Id $vmId
    if ($target.State -eq 'Running') { Stop-VM -VM $target -Confirm:$false }
    if ((Get-VM -Id $vmId).State -ne 'Off') { throw '元宝虚拟机没有正常关机。' }
    Restore-VMSnapshot -VMSnapshot $checkpoint[0] -Confirm:$false
    $restored = Get-VM -Id $vmId
    if ($restored.State -ne 'Off' -or $restored.ParentSnapshotId -ne $checkpointId) {
        throw '恢复后的虚拟机状态或检查点 ID 不一致。'
    }
}

function Save-YuanbaoOutputs($session) {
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

function Confirm-YuanbaoArchive {
    $missing = @($report.Outputs | Where-Object { $_.Missing -or $_.HostMatches -ne $true } | ForEach-Object Path)
    if ($missing.Count) { throw ('宿主机仍缺少可核对的交付物：' + ($missing -join '、')) }
    $report.ArchiveComplete=$true
}

function Initialize-YuanbaoDesktop($session,$plan) {
    Invoke-Command -Session $session -ArgumentList $guestRoot,($plan | ConvertTo-Json -Depth 6) -ScriptBlock {
        param($root,$json)
        [IO.Directory]::CreateDirectory($root) | Out-Null
        [IO.File]::WriteAllText((Join-Path $root 'plan.json'),$json)
    }
    foreach ($script in 'yuanbao_desktop.ps1','yuanbao_run_settings.ps1','yuanbao_task_ui.ps1','workbuddy_workspace_files.ps1') {
        Copy-Item -LiteralPath (Join-Path $gate $script) -Destination (Join-Path $guestRoot $script) -ToSession $session
    }
    Invoke-Command -Session $session -ArgumentList $guestRoot,$taskName,$user,$TurnSeconds,$Resume.IsPresent -ScriptBlock {
        param($root,$name,$user,$turnSeconds,$resume)
        $command = @'
$ErrorActionPreference = 'Stop'
$trace = Join-Path $PSScriptRoot 'desktop-startup.txt'
try {
    [IO.File]::WriteAllText($trace,'started')
    & (Join-Path $PSScriptRoot 'yuanbao_desktop.ps1')@MODE@
} catch {
    [IO.File]::AppendAllText($trace,([Environment]::NewLine + ($_ | Out-String)))
    exit 1
}
'@
        $entry = Join-Path $root 'desktop-entry.ps1'
        $resumeFlag = if ($resume) { ' -Resume' } else { '' }
        [IO.File]::WriteAllText($entry,$command.Replace('@MODE@',$resumeFlag))
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "' + $entry + '"'
        $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds ($turnSeconds + 240))
        Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings | Out-Null
    }
}

try {
    Save-HostReport
    $vm = Get-VM -Id $vmId
    $checkpoint = @(Get-VMSnapshot -VM $vm | Where-Object Id -eq $checkpointId)
    $disks = @(Get-VMHardDiskDrive -VM $vm)
    if ($vm.Name -cne $vmName -or $vm.AutomaticCheckpointsEnabled -or
        $checkpoint.Count -ne 1 -or $checkpoint[0].Name -cne $checkpointName -or $disks.Count -ne 1 -or
        -not $disks[0].Path.StartsWith("@@CFG:yuanbao.disk_path@@",[StringComparison]::OrdinalIgnoreCase)) {
        throw '元宝虚拟机或所选检查点与登记信息不符。'
    }
    $credential = Get-HarnessGuestCredential -VmName $vmName -RequireSaved
    if ($credential.UserName -ine $user) { throw '已保存的 Windows 凭据不属于元宝测试账号。' }
    if ($Resume -or $Skip) {
        $original = [IO.File]::ReadAllText((Join-Path $Work 'host-report.json')) | ConvertFrom-Json
        $ready = [IO.File]::ReadAllText((Join-Path $Work 'dispatch-ready.json')) | ConvertFrom-Json
        $dispatch = [IO.File]::ReadAllText((Join-Path $Work 'dispatch-invoked.json')) | ConvertFrom-Json
        if (($vm.State -ne 'Running' -and -not ($Skip -and $vm.State -eq 'Off')) -or $vm.ParentSnapshotId -ne $checkpointId -or
            $original.RunId -cne $run -or $original.VmId -cne [string]$vmId -or
            $original.Workspace -cne $workspace -or $original.ProductSubmissions -ne 1 -or $original.CleanRestore -or
            $original.CheckpointName -cne $CheckpointName -or $original.CheckpointId -cne [string]$checkpointId -or
            $ready.RunId -cne $run -or $ready.CheckpointId -cne [string]$checkpointId -or
            $dispatch.RunId -cne $run -or $dispatch.InvokedAt -cne $original.InvokedAt) {
            throw '无法核对仍在运行的原场元宝虚拟机。'
        }
        if ($vm.State -eq 'Running') {
            $session = New-PSSession -VMId $vmId -Credential $credential
            $boot = Invoke-Command -Session $session -ScriptBlock {
                (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
            }
            if ($boot -cne $original.Desktop.BootUtc) { throw '虚拟机已重启，无法核对原场。' }
        }
        foreach ($key in 'Desktop','ProductVersion','Transport','Permissions','Isolation','InvokedAt','StartedAt') {
            $report[$key] = $original.$key
        }
        $report.Activity='product_run'
        $report.RecoveryAction='resume_original'
        $report.ProductSubmissions=1
        $report.Model=$dispatch.Model
        $report.ThinkingMode=$dispatch.ThinkingMode
        $report.SettingsVerifiedAt=$dispatch.SettingsVerifiedAt
        if ($Skip) {
            $report.RecoveryAction='skip_original'
            $report.Accepted=$original.Accepted -eq $true
            $report.TerminalObserved=$original.TerminalObserved -eq $true
            if ($session) {
                $report.Stage='collect_output'
                Save-HostReport
                try { Save-YuanbaoOutputs $session } catch { $report.CollectionError=$_.Exception.Message }
                Remove-PSSession $session
                $session=$null
            } else {
                $report.Outputs=@($original.Outputs)
            }
            $report.Stage='restore_checkpoint'
            Save-HostReport
            Restore-YuanbaoCheckpoint
            $report.RestoredState='Off'
            $report.RestoredCheckpointId=[string]$checkpointId
            $report.CleanRestore=$true
            $report.Verdict='skipped'
            $report.Stage='ready_to_close'
            return
        }
        $report.Stage='observe_original_turn'
        Save-HostReport
        $plan = [ordered]@{ RunId=$run; Workspace=$workspace; RenderedPrompt=$delivery.RenderedPrompt
            Outputs=@($delivery.Outputs); TurnSeconds=[Math]::Min($TurnSeconds,60)
            ProcessId=$ready.ProcessId; WindowHandle=$ready.WindowHandle; SubmittedAt=$dispatch.At }
        Initialize-YuanbaoDesktop $session $plan
        $scheduled=$true
        Invoke-Command -Session $session -ArgumentList $taskName -ScriptBlock { param($name) Start-ScheduledTask -TaskName $name }
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds($plan.TurnSeconds + 65)
        do {
            $ui = Collect-GuestRecord 'desktop-result.json' "$taskName.json"
            if ($ui) { break }
            $taskStatus = Invoke-Command -Session $session -ArgumentList $taskName -ScriptBlock {
                param($name)
                $task = Get-ScheduledTask -TaskName $name
                $info = Get-ScheduledTaskInfo -InputObject $task
                [pscustomobject]@{ State=[string]$task.State; Result=$info.LastTaskResult; LastRun=$info.LastRunTime }
            }
            if ($taskStatus.State -eq 'Ready' -and $taskStatus.LastRun -gt (Get-Date).AddMinutes(-2)) {
                $trace = Read-GuestRecord 'desktop-startup.txt'
                if ($trace) { [IO.File]::WriteAllText((Join-Path $Work "$taskName-startup.txt"),$trace) }
                $ui = Collect-GuestRecord 'desktop-result.json' "$taskName.json"
                if ($ui) { break }
                if ($taskStatus.Result -ne 0) { throw "原场界面脚本退出且没有写入回执，任务退出码 $($taskStatus.Result)。" }
            }
            Start-Sleep -Milliseconds 750
        } while ([DateTimeOffset]::UtcNow -lt $deadline)
        if (-not $ui -or $ui.RunId -cne $run -or $ui.ProductSubmissions -ne 0) { throw '原场复核没有返回相符的零重发回执。' }
        $report.ResumeEvidence="$taskName.json"
        $report.Accepted=$ui.Accepted -eq $true
        $report.TerminalObserved=$ui.TerminalObserved -eq $true
        $report.TerminalCriterion=$ui.TerminalCriterion
        $report.Stage='collect_output'
        Save-HostReport
        Save-YuanbaoOutputs $session
        if ($ui.Error -or -not $report.Accepted -or -not $report.TerminalObserved -or $ui.DeliveryChecked -ne $true) {
            throw $(if ($ui.Error) { $ui.Error } else { '原场回执缺少接收、结束或交付证据。' })
        }
        Confirm-YuanbaoArchive
        $report.Verdict='pass'
        $report.Stage='ready_to_close'
        $ownsVm=$true
        return
    }
    if ($vm.State -ne 'Off' -and $vm.State -ne 'Running') { throw '元宝虚拟机不是可正常恢复的状态。' }
    $report.Stage='restore_before_run'
    Save-HostReport
    $ownsVm = $true
    Restore-YuanbaoCheckpoint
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
            if ($signIn.Computer -ceq '@@CFG:yuanbao.computer@@' -and $signIn.Profile -ieq 'C:\Users\@@CFG:yuanbao.user@@' -and
                $signIn.ConsoleUser -ieq $user -and $signIn.Explorer -eq 1) { break }
        } catch {
            if ($session) { Remove-PSSession $session }
            $session = $null
        }
        Start-Sleep -Seconds 3
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $session -or $signIn.ConsoleUser -ine $user -or $signIn.Computer -cne '@@CFG:yuanbao.computer@@' -or
        $signIn.Profile -ine 'C:\Users\@@CFG:yuanbao.user@@' -or $signIn.Explorer -ne 1) {
        throw '从所选元宝检查点启动后没有核实到预期的 Windows 自动登录桌面。'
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
                    Where-Object { $_.DisplayName -match '^(?:元宝|Yuanbao)$' } |
                    Select-Object -ExpandProperty DisplayVersion
            })
            LauncherVersion=(Get-Item -LiteralPath (Join-Path $env:ProgramFiles 'Tencent\Yuanbao\yuanbao.exe')).VersionInfo.FileVersion }
    }
    if ($desktop.Computer -cne '@@CFG:yuanbao.computer@@' -or $desktop.Profile -ine 'C:\Users\@@CFG:yuanbao.user@@' -or
        $desktop.ConsoleUser -ine $user -or $desktop.Sessions.Count -ne 1) { throw 'The automatic Windows desktop is not ready.' }
    $report.Desktop = $desktop | Select-Object Computer,Profile,ConsoleUser,BootUtc,Sessions,AppVersion,LauncherVersion
    $report.ProductVersion = $desktop.LauncherVersion
    $report.Transport = $delivery.Transport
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
            throw '元宝虚拟机的防火墙或共享文件夹状态与预期不符。'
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
        RenderedPrompt=$delivery.RenderedPrompt; OriginalPromptSha256=$request.prompt_sha256
        RenderedPromptSha256=$delivery.RenderedPromptSha256; Inputs=@($delivery.Inputs); Outputs=@($delivery.Outputs)
        Probe=$Probe.IsPresent; TurnSeconds=$TurnSeconds; SaveFailureProbe=$SaveFailureProbe.IsPresent
        SaveFailureRunId=$SaveFailureRunId; Expected=$(if ($SaveFailureProbe) { $request.expect }) }
    $report.Stage='desktop_ready_check'
    Save-HostReport
    Initialize-YuanbaoDesktop $session $plan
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
            if ($release.RunId -cne $run -or $release.OriginalPromptSha256 -cne $request.prompt_sha256) { throw 'The host release belongs to a different run.' }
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
    if ($SaveFailureRunId) {
        $null = Collect-GuestRecord 'save-failure.json'
        $report.SaveFailure = $ui.SaveFailure
        $snapshot = Join-Path $guestRoot 'save-failure-window.png'
        if (Invoke-Command -Session $session -ArgumentList $snapshot -ScriptBlock { param($p) [IO.File]::Exists($p) }) {
            Copy-Item -LiteralPath $snapshot -Destination (Join-Path $Work 'save-failure-window.png') -FromSession $session
        }
    }
    if ($SaveFailureProbe) {
        $report.SaveProbePassed = $ui.SaveProbePassed -eq $true -and $ui.ProductSubmissions -eq 0 -and -not $invoked
        $report.SaveProbeResultSha256 = $ui.SaveProbeResultSha256
    }
    $report.Accepted = $ui.Accepted -eq $true
    $report.TerminalObserved = $ui.TerminalObserved -eq $true
    $report.Model = $ready.Model
    $report.ThinkingMode = $ready.ThinkingMode
    $report.SettingsVerifiedAt = if ($invoked) { $dispatch.SettingsVerifiedAt } else { $ready.SettingsVerifiedAt }
    $report.Permissions = '虚拟机本地测试账号和元宝附件界面'
    $report.TerminalCriterion = $ui.TerminalCriterion
    $report.PreparationStage = $ui.PreparationStage
    $report.ObservationLimitAt = $ui.ObservationLimitAt
    if ($ui.Error) { $report.Error = $ui.Error }
    if ($Probe -and -not $ui.Error -and -not $invoked -and
        ($report.SaveProbePassed -or ($ready.Model -ceq 'Hy4' -and $ready.ThinkingMode -ceq '专家模式'))) {
        $report.Stage='probe_complete'
        $report.Verdict='pass'
    } elseif ($invoked) {
        $report.Stage='collect_output'
        Save-HostReport
        Save-YuanbaoOutputs $session
        if ($report.Accepted -and $report.TerminalObserved -and $ui.DeliveryChecked -eq $true) {
            Confirm-YuanbaoArchive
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
    $safePreSendRestore = $noRelease -and ($(if ($SaveFailureProbe) {
        -not $invoked -and $noReady
    } elseif ($Probe) { $report.Verdict -eq 'pass' } else { $noReady }))
    if ($ownsVm -and ($report.ArchiveComplete -or $safePreSendRestore)) {
        try {
            Restore-YuanbaoCheckpoint
            $report.RestoredState='Off'
            $report.RestoredCheckpointId=[string]$checkpointId
            $report.CleanRestore=$true
        } catch {
            $report.Verdict='blocked'
            $report.Error="恢复元宝基线失败 $($_.Exception.Message)"
        }
    }
    $report.FinishedAt=[DateTimeOffset]::Now.ToString('o')
    Save-HostReport
}
if ($report.Verdict -ne 'pass') { exit 1 }

