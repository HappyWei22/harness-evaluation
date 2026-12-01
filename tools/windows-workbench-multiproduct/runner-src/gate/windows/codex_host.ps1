param(
    [Parameter(Mandatory)][string]$WorkDirectory,
    [ValidateSet('probe','prepare','run','recover')][string]$Mode = 'probe',
    [ValidateRange(10,600)][int]$TurnSeconds = 300,
    [ValidateSet('@@CFG:codex.checkpoint_1_name@@','@@CFG:codex.checkpoint_2_name@@','@@CFG:codex.checkpoint_3_name@@')]
    [string]$CheckpointName = '@@CFG:codex.checkpoint_1_name@@',
    [guid]$CheckpointId = '@@CFG:codex.checkpoint_1_id@@'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$vmId = [guid]'@@CFG:codex.vm_id@@'
$vmName = '@@CFG:codex.vm_name@@'
$windowsUser = '@@CFG:codex.computer@@\@@CFG:codex.user@@'
. (Join-Path $PSScriptRoot 'harness_guest_credential.ps1')
. (Join-Path $PSScriptRoot 'workbuddy_workspace_files.ps1')

$work = Get-Item -LiteralPath $WorkDirectory
$runId = $work.Name
if ($runId -cnotmatch '^(codex|wb)-[a-f0-9]{24}$') { throw 'Invalid Codex run ID.' }
$guestRoot = "C:\Users\@@CFG:codex.user@@\AppData\Local\Temp\$runId"
$workspace = "C:\Users\@@CFG:codex.user@@\Documents\$runId"
$taskName = "Harness-$runId"
$request = if ($Mode -ne 'probe') {
    [IO.File]::ReadAllText((Join-Path $work.FullName 'request.json')) | ConvertFrom-Json
}
$report = [ordered]@{ RunId = $runId; Activity = 'interface_preflight'; CaseVersion = 'Codex desktop probe v1'
    ProductVersion = 'unknown'; Model = 'unknown'; Tools = 'Hyper-V, PowerShell Direct, Windows UI Automation'
    Permissions = 'host administrator; virtual machine interactive test user'; Skills = 'not applicable'
    StartedAt = [DateTimeOffset]::UtcNow.ToString('o'); EvidenceLevel = 'E2'; Verdict = 'running'
    VmId = [string]$vmId; CheckpointId = [string]$CheckpointId; CheckpointName = $CheckpointName
    ProductSubmissions = 0; Error = $null
    Stage = 'verify_identity'; Mode = $Mode; Accepted = $false; TerminalObserved = $false
    ArchiveComplete = $false; CleanRestore = $false; Outputs = @() }
if ($request) { $report.CaseVersion = "$($request.task_id) $($request.task_version)" }

function Save-HostReport {
    $leaf = if ($Mode -eq 'recover') { 'recovery-report.json' } else { 'host-report.json' }
    $path = Join-Path $work.FullName $leaf
    [IO.File]::WriteAllText("$path.tmp", ($report | ConvertTo-Json -Depth 20))
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
}

function Export-CodexResults($native) {
    [IO.File]::WriteAllText((Join-Path $work.FullName 'codex-native-events.json'),
        ($native | ConvertTo-Json -Depth 16))
    foreach ($relative in $request.outputs) {
        $file = Invoke-Command -Session $session -ArgumentList $workspace,$relative,512MB -ScriptBlock ${function:Get-WorkBuddyWorkspaceFile}
        if (-not $file.Missing) {
            $destination = Join-Path (Join-Path $work.FullName 'results') $relative
            $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
            Copy-Item -LiteralPath $file.File -Destination $destination -FromSession $session
            $file.HostMatches = (Get-FileHash -LiteralPath $destination).Hash -eq $file.Sha256
            if (-not $file.HostMatches) { throw "A collected file differs from its guest hash: $relative" }
            $report.EvidenceLevel = 'E1 and E2'
        }
        $report.Outputs += $file
    }
    $report.ArchiveComplete = $true
}

function Restore-CodexVm {
    $target = Get-VM -Id $vmId
    if ($target.State -eq 'Running') { Stop-VM -VM $target -Confirm:$false }
    if ((Get-VM -Id $vmId).State -ne 'Off') { throw 'The Codex VM did not shut down normally.' }
    Restore-VMSnapshot -VMSnapshot $checkpoint[0] -Confirm:$false
    if ((Get-VM -Id $vmId).State -ne 'Off') { throw 'The Codex checkpoint did not restore to an off state.' }
}

try {
    Save-HostReport
    $vm = Get-VM -Id $vmId
    $checkpoint = @(Get-VMSnapshot -VM $vm | Where-Object Id -eq $checkpointId)
    $disks = @(Get-VMHardDiskDrive -VM $vm)
    if ($vm.Name -ne $vmName -or $vm.AutomaticCheckpointsEnabled -or $disks.Count -ne 1 -or
        -not $disks[0].Path.StartsWith("@@CFG:codex.disk_path@@", [StringComparison]::OrdinalIgnoreCase) -or
        $checkpoint.Count -ne 1 -or $checkpoint[0].Name -ne $CheckpointName) {
        throw 'The Codex VM or checkpoint does not match Hyper-V.'
    }
    $credential = Get-HarnessGuestCredential -VmName $vmName -RequireSaved
    if ($credential.UserName -ine $windowsUser) { throw 'The cached credential does not match the Codex test user.' }
    if ($request) {
        if ($request.request_id -cne $runId -or -not $request.outputs.Count -or $request.prompt_sha256 -cnotmatch '^[a-f0-9]{64}$') {
            throw 'Invalid frozen Codex task.'
        }
        if ($Mode -ne 'recover') {
            $report.Stage = 'restore_before_run'
            Save-HostReport
            Restore-CodexVm
            $restored = $true
            $restoredAt = [DateTimeOffset]::UtcNow
            Start-VM -VM (Get-VM -Id $vmId) | Out-Null
        }
    }
    $report.Stage = 'wait_for_desktop'
    Save-HostReport
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(150)
    do {
        try {
            if (-not $session) { $session = New-PSSession -VMId $vmId -Credential $credential }
            $desktop = Invoke-Command -Session $session -ScriptBlock {
                $proxy = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
                $vpn = @(Get-Process -Name iKuuuVPNCore -ErrorAction SilentlyContinue)
                $ports = @([regex]::Matches([string]$proxy.ProxyServer, '(?i)(?:localhost|127\.0\.0\.1|\[::1\]):(\d+)') |
                    ForEach-Object { [int]$_.Groups[1].Value })
                $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                    Where-Object { $_.LocalPort -in $ports -and $_.OwningProcess -in $vpn.Id })
                $shell = @(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object SessionId -gt 0)
                $configPath = Join-Path $env:USERPROFILE '.codex\config.toml'
                $respectProxy = $null
                if (Test-Path -LiteralPath $configPath -PathType Leaf) {
                    $setting = [regex]::Match([IO.File]::ReadAllText($configPath),
                        '(?m)^[ \t]*respect_system_proxy[ \t]*=[ \t]*(true|false)\b')
                    if ($setting.Success) { $respectProxy = $setting.Groups[1].Value -eq 'true' }
                }
                [pscustomobject]@{ Computer = $env:COMPUTERNAME; Profile = $env:USERPROFILE
                    ConsoleUser = (Get-CimInstance Win32_ComputerSystem).UserName
                    BootUtc = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
                    ExplorerSessions = @($shell | Select-Object -ExpandProperty SessionId -Unique)
                    ProxyEnabled = $proxy.ProxyEnable -eq 1; VpnProxyListening = [bool]$listeners.Count
                    CodexRespectSystemProxy = $respectProxy }
            }
            $signedIn = $desktop.Computer -eq '@@CFG:codex.computer@@' -and $desktop.Profile -eq 'C:\Users\@@CFG:codex.user@@' -and
                $desktop.ConsoleUser -eq $windowsUser -and $desktop.ExplorerSessions.Count -eq 1
            if ($signedIn -and ($Mode -in @('probe','recover') -or ($desktop.ProxyEnabled -and $desktop.VpnProxyListening))) { break }
            if ($Mode -in @('probe','recover')) { break }
        } catch {
            if ($session) { Remove-PSSession -Session $session; $session = $null }
        }
        Start-Sleep -Seconds 3
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $report.Desktop = $desktop
    if (-not $signedIn) {
        throw 'The Codex virtual machine desktop is not signed in as the test user.'
    }
    if ($restored -and (([DateTimeOffset]$desktop.BootUtc) -lt $restoredAt.AddSeconds(-3) -or
        -not $desktop.ProxyEnabled -or -not $desktop.VpnProxyListening)) {
        throw 'A fresh boot with the expected VPN proxy was not verified.'
    }
    $plan = @{ RunId = $runId; Mode = $Mode; VmId = [string]$vmId; CheckpointId = [string]$checkpointId
        Workspace = $workspace; Prompt = $request.prompt; PromptSha256 = $request.prompt_sha256
        Inputs = @($request.inputs | Where-Object { $_ }); Outputs = @($request.outputs | Where-Object { $_ })
        TurnSeconds = $TurnSeconds }
    if ($Mode -eq 'recover') {
        $original = [IO.File]::ReadAllText((Join-Path $work.FullName 'host-report.json')) | ConvertFrom-Json
        $release = [IO.File]::ReadAllText((Join-Path $work.FullName 'dispatch-release.json')) | ConvertFrom-Json
        $attempt = [IO.File]::ReadAllText((Join-Path $work.FullName 'dispatch-attempted.json')) | ConvertFrom-Json
        $releaseDelivered = $true
        if ($original.RunId -cne $runId -or $attempt.RunId -cne $runId -or $attempt.PermitId -cne $release.PermitId -or
            $original.Desktop.BootUtc -cne $desktop.BootUtc -or $original.CleanRestore -or $release.Workspace -ine $workspace -or
            $release.CheckpointId -ine [string]$CheckpointId) {
            throw 'The running Codex VM is not the preserved session of the admitted attempt.'
        }
        $report.StartedAt = $original.StartedAt
        $report.ProductVersion = $original.ProductVersion
        $report.Workspace = $workspace
        $report.Stage = 'recover_existing_native_turn'
        Save-HostReport
        $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'codex_native_events.ps1'))
        $native = Invoke-Command -Session $session -ArgumentList $source,$plan,$attempt.At -ScriptBlock {
            param($source,$plan,$attempt)
            . ([scriptblock]::Create($source))
            Find-CodexNativeTurn $plan ([DateTimeOffset]$attempt)
        }
        if (-not $native) { throw 'The preserved Codex session does not confirm the admitted prompt.' }
        $report.Activity = 'product_run'
        $report.ProductSubmissions = 1
        $report.Accepted = $true
        $report.Model = $native.Model
        $report.CodexPermissions = @{ ApprovalPolicy = $native.ApprovalPolicy; SandboxPolicy = $native.SandboxPolicy }
        $report.Skills = 'No skill requested; native skill use is unknown'
        if (-not $native.TerminalStatus) { throw 'The preserved Codex turn has not reached a verified ending.' }
        $report.TerminalStatus = $native.TerminalStatus
        $report.TerminalObserved = $true
        Export-CodexResults $native
        $report.Stage = 'recovered'
        $report.Verdict = 'pass'
        return
    }
    if ($request) {
        $report.Stage = 'stage_workspace'
        Save-HostReport
        $adapter = @(Get-VMNetworkAdapter -VM (Get-VM -Id $vmId))
        if ($adapter.Count -ne 1 -or $adapter[0].SwitchName -ne 'Default Switch') {
            throw 'The Codex virtual machine is not on the expected Default Switch.'
        }
        $hostAddresses = @(Get-NetIPAddress -AddressState Preferred | Where-Object {
            $_.IPAddress -notin @('127.0.0.1','::1') -and $_.IPAddress -notlike 'fe80:*'
        } | Select-Object -ExpandProperty IPAddress -Unique)
        if (-not $hostAddresses.Count) { throw 'The host addresses could not be verified.' }
        $stage = @{ Workspace = $workspace; Addresses = $hostAddresses; Rule = $runId
            Paths = @($request.inputs | ForEach-Object path) + @($request.outputs) }
        $report.Isolation = Invoke-Command -Session $session -ArgumentList $stage -ScriptBlock {
            param($stage)
            $ErrorActionPreference = 'Stop'
            $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
            if (-not $profiles.Count -or @($profiles | Where-Object Enabled -ne 'True').Count -or
                @(Get-SmbMapping -ErrorAction SilentlyContinue).Count -or
                @(Get-SmbConnection -ErrorAction SilentlyContinue).Count -or
                @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4').Count -or
                (Test-Path -LiteralPath '\\tsclient\C' -ErrorAction SilentlyContinue)) {
                throw 'The guest firewall or file sharing configuration was unexpected.'
            }
            $ruleArgs = @{ Name = $stage.Rule; DisplayName = $stage.Rule; Direction = 'Outbound'; Action = 'Block'
                Protocol = 'TCP'; RemotePort = @('139','445'); RemoteAddress = [string[]]$stage.Addresses; Profile = 'Any' }
            New-NetFirewallRule @ruleArgs | Out-Null
            $rule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $stage.Rule
            if ($rule.Enabled -ne 'True' -or $rule.Action -ne 'Block' -or $rule.Direction -ne 'Outbound' -or
                (Compare-Object @($stage.Addresses) @($rule | Get-NetFirewallAddressFilter | ForEach-Object RemoteAddress)) -or
                (Compare-Object @('139','445') @($rule | Get-NetFirewallPortFilter | ForEach-Object RemotePort))) {
                throw 'The Codex guest SMB block rule is inactive.'
            }
            $directory = Get-Item -LiteralPath (Split-Path -Parent $stage.Workspace) -Force
            if (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                (Test-Path -LiteralPath $stage.Workspace)) { throw 'The Codex workspace parent or target is unexpected.' }
            $null = [IO.Directory]::CreateDirectory($stage.Workspace)
            foreach ($relative in $stage.Paths) {
                $fullPath = [IO.Path]::GetFullPath((Join-Path $stage.Workspace $relative))
                if (-not $fullPath.StartsWith("$($stage.Workspace)\",[StringComparison]::OrdinalIgnoreCase)) {
                    throw 'A task path points outside the Codex workspace.'
                }
                $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $fullPath))
            }
            [pscustomobject]@{ Verified = $true; Rule = $rule.Name }
        }
        foreach ($inputFile in $request.inputs) {
            $source = Get-WorkBuddyWorkspaceFile (Split-Path -Parent $request.task_file) $inputFile.path
            if ($source.Missing -or $source.Sha256 -cne $inputFile.sha256) { throw 'A frozen input changed.' }
            Copy-Item -LiteralPath $source.File -Destination (Join-Path $workspace $inputFile.path) -ToSession $session
            $guestFile = Invoke-Command -Session $session -ArgumentList $workspace,$inputFile.path -ScriptBlock ${function:Get-WorkBuddyWorkspaceFile}
            if ($guestFile.Missing -or $guestFile.Sha256 -cne $inputFile.sha256) { throw 'A staged input hash differs.' }
        }
        $report.Workspace = $workspace
    }
    $report.Stage = 'desktop_automation'
    Save-HostReport
    $planJson = $plan | ConvertTo-Json -Depth 10
    Invoke-Command -Session $session -ArgumentList $guestRoot,$planJson -ScriptBlock {
        param($root,$json)
        if (Test-Path -LiteralPath $root) { throw 'The Codex run directory already exists.' }
        New-Item -ItemType Directory -Path $root | Out-Null
        [IO.File]::WriteAllText((Join-Path $root 'plan.json'), $json)
    }
    $ownedRoot = $true
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'codex_desktop.ps1') -Destination $guestRoot -ToSession $session
    if ($request) {
        foreach ($helper in 'codex_task_ui.ps1','codex_native_events.ps1','workbuddy_workspace_files.ps1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $helper) -Destination $guestRoot -ToSession $session
        }
    }
    Invoke-Command -Session $session -ArgumentList $guestRoot,$taskName,$windowsUser -ScriptBlock {
        param($root,$name,$user)
        $script = Join-Path $root 'codex_desktop.ps1'
        $argument = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File `"$script`""
        $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $argument
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 12)
        Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName $name
    }
    $desktopTimeout = if ($Mode -eq 'probe') { 80 } else { 180 + $TurnSeconds }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($desktopTimeout)
    $markers = @('dispatch-ready.json','dispatch-attempted.json')
    do {
        if ($Mode -eq 'run') {
            foreach ($marker in $markers) {
                $path = Join-Path $work.FullName $marker
                if (Test-Path -LiteralPath $path) { continue }
                $json = Invoke-Command -Session $session -ArgumentList (Join-Path $guestRoot $marker) -ScriptBlock {
                    param($path)
                    if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) }
                }
                if ($json) {
                    [IO.File]::WriteAllText("$path.tmp", $json)
                    [IO.File]::Move("$path.tmp", $path)
                }
            }
            $release = Join-Path $work.FullName 'dispatch-release.json'
            if (-not $releaseDelivered -and (Test-Path -LiteralPath $release -PathType Leaf)) {
                $copy = Join-Path $guestRoot 'dispatch-release.json'
                Copy-Item -LiteralPath $release -Destination "$copy.tmp" -ToSession $session
                $releaseDelivered = $true
                Invoke-Command -Session $session -ArgumentList "$copy.tmp",$copy -ScriptBlock {
                    param($source,$destination)
                    [IO.File]::Move($source,$destination)
                }
            }
        }
        $raw = Invoke-Command -Session $session -ArgumentList (Join-Path $guestRoot 'desktop-result.json') -ScriptBlock {
            param($path)
            if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) }
        }
        if ($raw) { break }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $raw) { throw 'Codex desktop probe timed out.' }
    $report.Probe = $raw | ConvertFrom-Json
    $report.ProductVersion = $report.Probe.ProductVersion
    $windowCapture = Join-Path $guestRoot 'window.png'
    if ($Mode -ne 'run' -and (Invoke-Command -Session $session -ArgumentList $windowCapture -ScriptBlock {
            param($path)
            Test-Path -LiteralPath $path -PathType Leaf
        })) {
        Copy-Item -LiteralPath $windowCapture -Destination (Join-Path $work.FullName 'window.png') -FromSession $session
    }
    if ($Mode -eq 'run') {
        $report.ProductSubmissions = $report.Probe.ProductSubmissions
        $report.Accepted = [bool]$report.Probe.Accepted
        $report.TerminalObserved = [bool]$report.Probe.TerminalObserved
        $report.TerminalStatus = $report.Probe.TerminalStatus
        $report.Model = $report.Probe.Model
        $report.CodexPermissions = $report.Probe.CodexPermissions
        $report.Skills = 'No skill requested; native skill use is unknown'
        if ($report.Accepted) { $report.Activity = 'product_run' }
        $report.Stage = 'collect'
        Save-HostReport
        if ($report.Probe.NativeEvidence -and -not $report.TerminalObserved) {
            [IO.File]::WriteAllText((Join-Path $work.FullName 'codex-native-events.json'),
                ($report.Probe.NativeEvidence | ConvertTo-Json -Depth 16))
        }
        if ($report.TerminalObserved) {
            Export-CodexResults $report.Probe.NativeEvidence
        }
    }
    if ($report.Probe.Error) { throw $report.Probe.Error }
    if ($Mode -eq 'run' -and (-not $report.Accepted -or -not $report.TerminalObserved -or -not $report.ArchiveComplete)) {
        throw 'The Codex turn could not be verified through the native session log.'
    }
    $report.Stage = 'complete'
    $report.Verdict = 'pass'
} catch {
    $report.Verdict = 'blocked'
    $report.Error = $_.Exception.Message
} finally {
    $attempted = $releaseDelivered -or (Test-Path -LiteralPath (Join-Path $work.FullName 'dispatch-attempted.json'))
    if ($attempted -and -not $report.Accepted) {
        $report.Activity = 'unknown_pending_native_evidence'
        $report.ProductSubmissions = 'unknown after release'
    }
    $canRestore = ($restored -and -not $attempted) -or
        (($restored -or $Mode -eq 'recover') -and $report.TerminalObserved -and $report.ArchiveComplete)
    if ($session) {
        if ($ownedRoot -and -not $canRestore) {
            Invoke-Command -Session $session -ArgumentList $guestRoot,$taskName,(-not $attempted) -ErrorAction SilentlyContinue -ScriptBlock {
                param($root,$name,$cleanupFiles)
                $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
                if ($task) {
                    if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
                    Unregister-ScheduledTask -InputObject $task -Confirm:$false
                }
                if ($cleanupFiles) {
                    foreach ($file in 'plan.json','codex_desktop.ps1','desktop-result.json','desktop-result.json.tmp','window.png') {
                        $path = Join-Path $root $file
                        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
                    }
                    if (-not (Get-ChildItem -LiteralPath $root -Force)) { [IO.Directory]::Delete($root) }
                }
            }
        }
        Remove-PSSession -Session $session
    }
    if ($canRestore) {
        try {
            Restore-CodexVm
            $report.CleanRestore = $true
        } catch {
            $report.Verdict = 'blocked'
            $report.Error = "Final Codex checkpoint restore failed: $($_.Exception.Message)"
        }
    }
    $report.FinishedAt = [DateTimeOffset]::UtcNow.ToString('o')
    Save-HostReport
}
if ($report.Verdict -eq 'blocked') { exit 1 }
