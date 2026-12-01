param(
    [Parameter(Mandatory)][string]$WorkDirectory,
    [Parameter(Mandatory)][string]$ProvisionDirectory,
    [Parameter(Mandatory)][guid]$TargetId,
    [Parameter(Mandatory)][guid]$CheckpointId,
    [string]$RequestedModel,
    [ValidateRange(10,1800)][int]$TurnSeconds = 1800
)

$ErrorActionPreference = 'Stop'
$request = Get-Content -LiteralPath (Join-Path $WorkDirectory 'request.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$runId = $request.request_id
$label = 'WB-UI-' + $runId.Substring($runId.Length - 8)
$workspace = "C:\Users\@@CFG:workbuddy.user@@\Documents\$label"
$reportPath = Join-Path $WorkDirectory 'host-report.json'
$report = [ordered]@{
    RunId = $runId; Activity = 'interface_preflight'; Purpose = 'single-task WorkBuddy diagnostic'
    CaseVersion = "$($request.task_id) $($request.task_version)"; ProductVersion = 'unknown until the product window is verified'
    Model = 'unknown'; RequestedModel = $RequestedModel
    Tools = 'Hyper-V, PowerShell Direct, Windows UI Automation and the shared SQLite ledger'
    Permissions = 'host administrator and dedicated Windows test credential'
    Skills = 'none selected by the operator; product-internal calls unknown'
    StartedAt = (Get-Date).ToString('o'); FinishedAt = $null; EvidenceLevel = 'E2'
    Verdict = 'running'; Stage = 'identity'; Error = $null
    VmId = $TargetId; CheckpointId = $CheckpointId; Workspace = $workspace
    ProductSubmissions = 0; Accepted = $false; TerminalObserved = $false
    OutputCollected = $false; Outputs = @(); ArchiveComplete = $false; CleanRestore = $false
}

function Save-Diagnostic {
    $temporary = "$reportPath.tmp"
    $report | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $reportPath -Force
}

function Stop-WorkBuddyGuest($guest) {
    if ($guest.State -eq 'Off') { return }
    if ($guest.State -ne 'Running') { throw "The WorkBuddy VM is $($guest.State), expected Running or Off." }
    Stop-VM -VM $guest -Confirm:$false
    if ((Get-VM -Id $guest.Id).State -ne 'Off') { throw 'The WorkBuddy VM did not shut down normally.' }
}

try {
    Save-Diagnostic
    if ($runId -cnotmatch '^(DIAG-WORKBUDDY-COPY-LINE-\d{8}T\d{6}-[a-f0-9]{8}|wb-[a-f0-9]{24})$' -or
        -not $request.task_id -or -not $request.task_version -or -not $request.outputs.Count) {
        throw 'The WorkBuddy request is missing its task ID, version or declared outputs.'
    }
    $runtime = Get-Content -LiteralPath (Join-Path $ProvisionDirectory 'workbuddy-runtime.json') -Raw -Encoding UTF8 |
        ConvertFrom-Json
    $vm = Get-VM -Id $TargetId
    $checkpoint = @(Get-VMSnapshot -VM $vm | Where-Object Id -eq $CheckpointId)
    if ($vm.Name -ne '@@CFG:workbuddy.vm_name@@' -or $vm.Path -ne '@@CFG:workbuddy.vm_path@@' -or
        $runtime.Product -ne 'WorkBuddy' -or [guid]$runtime.VmId -ne $TargetId -or
        [guid]$runtime.CheckpointId -ne $CheckpointId -or $checkpoint.Count -ne 1 -or
        $checkpoint[0].Name -ne '@@CFG:workbuddy.checkpoint_1_name@@') {
        throw 'The configured WorkBuddy VM or checkpoint does not match Hyper-V.'
    }
    . (Join-Path $PSScriptRoot 'harness_guest_credential.ps1')
    . (Join-Path $PSScriptRoot 'workbuddy_interactive.ps1')
    . (Join-Path $PSScriptRoot 'workbuddy_workspace_files.ps1')
    . (Join-Path $PSScriptRoot 'workbuddy_inbound_firewall.ps1')
    $credential = Get-HarnessGuestCredential -VmName '@@CFG:workbuddy.vm_name@@' -RequireSaved
    $report.Stage = 'restore'
    Save-Diagnostic
    Stop-WorkBuddyGuest $vm
    Restore-VMSnapshot -VMSnapshot $checkpoint[0] -Confirm:$false
    $restoredAt = (Get-Date).ToUniversalTime()
    $report.RestoredAt = $restoredAt.ToString('o')
    Start-VM -VM (Get-VM -Id $TargetId) | Out-Null

    $deadline = (Get-Date).AddMinutes(3)
    do {
        $desktop = $null
        try {
            if (-not $session) { $session = New-PSSession -VMId $TargetId -Credential $credential }
            $desktop = Invoke-Command -Session $session -ScriptBlock {
                [pscustomobject]@{
                    Computer = $env:COMPUTERNAME; Profile = $env:USERPROFILE
                    ConsoleUser = (Get-CimInstance Win32_ComputerSystem).UserName
                    BootUtc = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
                    DesktopSessions = @((Get-Process explorer -ErrorAction SilentlyContinue).SessionId |
                        Where-Object { $_ -gt 0 })
                }
            }
            if ($desktop.ConsoleUser -eq '@@CFG:workbuddy.computer@@\@@CFG:workbuddy.user@@' -and $desktop.DesktopSessions.Count -eq 1) { break }
        } catch {
            if ($session) { Remove-PSSession -Session $session; $session = $null }
        }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    if (-not $desktop -or $desktop.Profile -ne 'C:\Users\@@CFG:workbuddy.user@@' -or
        $desktop.Computer -ne '@@CFG:workbuddy.computer@@' -or $desktop.ConsoleUser -ne '@@CFG:workbuddy.computer@@\@@CFG:workbuddy.user@@' -or
        $desktop.DesktopSessions.Count -ne 1 -or ([datetimeoffset]$desktop.BootUtc).UtcDateTime -lt $restoredAt.AddSeconds(-3)) {
        throw 'The restored Windows desktop did not verify.'
    }
    $report.RestoredDesktop = $desktop
    $report.Stage = 'workbuddy_inbound_firewall'
    Save-Diagnostic
    $report.WorkBuddyInboundFirewall = Invoke-Command -Session $session -ArgumentList $runtime.Executable -ScriptBlock ${function:Set-WorkBuddyInboundFirewall}
    $report.Stage = 'isolated_input_preparation'
    Save-Diagnostic

    $adapters = @(Get-VMNetworkAdapter -VM (Get-VM -Id $TargetId))
    if ($adapters.Count -ne 1 -or $adapters[0].SwitchName -ne 'Default Switch') {
        throw 'The WorkBuddy VM is outside its registered network switch.'
    }
    $hostAddresses = @(Get-NetIPAddress -AddressState Preferred | Where-Object {
        $_.IPAddress -notin @('127.0.0.1','::1') -and $_.IPAddress -notmatch '^169\.254\.|^fe80:'
    } | Select-Object -ExpandProperty IPAddress -Unique)
    if (-not $hostAddresses.Count) { throw 'The host interface addresses could not be established.' }
    $prepare = [pscustomobject]@{ Workspace = $workspace; HostAddresses = $hostAddresses; Rule = $runId
        Files = @($request.inputs | ForEach-Object path) + @($request.outputs) }
    $report.Isolation = Invoke-Command -Session $session -ArgumentList $prepare -ScriptBlock {
        param($plan)
        $ErrorActionPreference = 'Stop'
        if (Test-Path -LiteralPath $plan.Workspace) { throw 'The one-off diagnostic workspace already exists.' }
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
        if (-not $profiles.Count -or @($profiles | Where-Object Enabled -ne 'True').Count) {
            throw 'Guest firewall profiles are not enabled.'
        }
        $arguments = @{
            Name = $plan.Rule; DisplayName = $plan.Rule; Direction = 'Outbound'; Action = 'Block'
            Protocol = 'TCP'; RemotePort = @('139','445'); RemoteAddress = [string[]]$plan.HostAddresses; Profile = 'Any'
        }
        New-NetFirewallRule @arguments | Out-Null
        $rule = Get-NetFirewallRule -PolicyStore ActiveStore -Name $plan.Rule
        $addressFilter = $rule | Get-NetFirewallAddressFilter
        $portFilter = $rule | Get-NetFirewallPortFilter
        $networkDrives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4')
        $mappings = @(Get-SmbMapping -ErrorAction SilentlyContinue)
        $tsClient = Test-Path -LiteralPath '\\tsclient\C' -ErrorAction SilentlyContinue
        if ($rule.Enabled -ne 'True' -or $rule.Action -ne 'Block' -or $rule.Direction -ne 'Outbound' -or
            (Compare-Object @($plan.HostAddresses) @($addressFilter.RemoteAddress)) -or
            (Compare-Object @('139','445') @($portFilter.RemotePort)) -or
            $networkDrives.Count -or $mappings.Count -or $tsClient) {
            throw 'The guest could not establish the planned SMB file-sharing boundary.'
        }
        $parent = Get-Item -LiteralPath (Split-Path -Parent $plan.Workspace) -Force -ErrorAction Stop
        if (-not $parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The WorkBuddy workspace parent is not a regular directory.'
        }
        $null = [IO.Directory]::CreateDirectory($plan.Workspace)
        foreach ($relative in $plan.Files) {
            $target = [IO.Path]::GetFullPath((Join-Path $plan.Workspace ($relative.Replace('/','\'))))
            if (-not $target.StartsWith("$($plan.Workspace)\", [StringComparison]::OrdinalIgnoreCase)) {
                throw 'The declared file is outside the WorkBuddy workspace.'
            }
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        }
        [pscustomobject]@{ Verified = $true; Rule = $rule.Name; HostAddresses = $addressFilter.RemoteAddress
            RemotePorts = $portFilter.RemotePort; NetworkDrives = $networkDrives.Count; SmbMappings = $mappings.Count
            RedirectedSystemDrive = [bool]$tsClient }
    }
    $taskRoot = Split-Path -Parent $request.task_file
    foreach ($inputFile in $request.inputs) {
        $relative = $inputFile.path.Replace('/','\')
        $source = Get-WorkBuddyWorkspaceFile $taskRoot $relative
        if ($source.Missing -or $source.Sha256 -ne $inputFile.sha256) {
            throw "The host input changed after the task was frozen: $relative"
        }
        Copy-Item -LiteralPath $source.File -Destination (Join-Path $workspace $relative) -ToSession $session
    }
    $report.Stage = 'prepare_one_submission'
    Save-Diagnostic
    $report.Desktop = Invoke-WorkBuddyDesktop $session $PSScriptRoot $runId @{
        Mode = 'diagnostic'; Executable = $runtime.Executable; AccessibilityArgument = $runtime.AccessibilityArgument
        RequestedModel = $RequestedModel
        RunId = $runId; VmId = [string]$TargetId; CheckpointId = [string]$CheckpointId
        Workspace = $workspace; WorkspaceLabel = $label; GuestIsolationVerified = $report.Isolation.Verified
        WorkBuddyInboundFirewallVerified = $report.WorkBuddyInboundFirewall.Verified
        Prompt = $request.prompt; PromptSha256 = $request.prompt_sha256
        Inputs = @($request.inputs); Outputs = @($request.outputs); TurnSeconds = $TurnSeconds
    } ($TurnSeconds + 200) $WorkDirectory
    $report.ProductVersion = $report.Desktop.ProductVersion
    $report.Model = $report.Desktop.ModelSelection
    $report.WorkBuddyPermissions = $report.Desktop.PermissionSelection
    $report.ProductSubmissions = $report.Desktop.ProductSubmissions
    $report.Accepted = [bool]$report.Desktop.Accepted
    $report.TerminalObserved = [bool]$report.Desktop.TerminalObserved
    $report.Stage = 'collect_diagnostic_evidence'
    Save-Diagnostic

    if ($report.ProductSubmissions -eq 1) { $report.Activity = 'product_run' }
    if ($report.Desktop.Outcome -ne 'pass' -or -not $report.Accepted -or -not $report.TerminalObserved) {
        throw $report.Desktop.Error
    }
    foreach ($relative in $request.outputs) {
        $entry = Invoke-Command -Session $session -ArgumentList $workspace,$relative,512MB -ScriptBlock ${function:Get-WorkBuddyWorkspaceFile}
        if (-not $entry.Missing) {
            $hostOutput = Join-Path (Join-Path $WorkDirectory 'results') ($relative.Replace('/','\'))
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($hostOutput))
            Copy-Item -LiteralPath $entry.File -Destination $hostOutput -FromSession $session
            if ((Get-FileHash -LiteralPath $hostOutput).Hash -ne $entry.Sha256) {
                throw "The returned file does not match its guest fingerprint: $relative"
            }
            $entry.HostMatches = $true
            $report.OutputCollected = $true
            $report.EvidenceLevel = 'E1 and E2'
        }
        $report.Outputs += $entry
        Save-Diagnostic
    }
    if ($report.ProductSubmissions -eq 1) {
        $report.NativeEvidence = Invoke-Command -Session $session -ArgumentList $label,$request.prompt,$restoredAt -ScriptBlock {
            param($label,$prompt,$since)
            $roots = @((Join-Path $env:APPDATA 'WorkBuddy'),(Join-Path $env:LOCALAPPDATA 'WorkBuddy'),
                (Join-Path $env:USERPROFILE '.workbuddy'))
            $logs = @(Get-ChildItem -LiteralPath $roots -File -Recurse -Depth 5 -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in @('.log','.jsonl') -and $_.LastWriteTimeUtc -ge $since -and
                    $_.Length -le 25MB } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 25)
            $candidates = @(foreach ($log in $logs) {
                foreach ($line in (Get-Content -LiteralPath $log.FullName -Tail 500 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                    if (-not ($line.Contains($label) -or $line.Contains($prompt))) { continue }
                    foreach ($match in ([regex]::Matches($line,
                        '(?i)\b((?:conversation|task|session)[_-]?id)["'']?\s*[:=]\s*["'']?([a-z0-9][a-z0-9_-]{7,95})'))) {
                        [pscustomobject]@{ Field = $match.Groups[1].Value; Value = $match.Groups[2].Value
                            Source = $log.FullName; WorkspaceMentioned = $line.Contains($label)
                            FrozenPromptMentioned = $line.Contains($prompt) }
                    }
                }
            })
            [pscustomobject]@{ LogsInspected = @($logs.FullName); Candidates = @($candidates | Sort-Object Field,Value,Source -Unique)
                Limit = 'changed .log/.jsonl files under three product roots, at most 25 files, last 500 lines per file' }
        }
    }
    Save-Diagnostic
    $report.ArchiveComplete = $true
    $report.Stage = 'restore_after_archiving'
    Save-Diagnostic
    Remove-PSSession -Session $session
    $session = $null
    Stop-WorkBuddyGuest (Get-VM -Id $TargetId)
    Restore-VMSnapshot -VMSnapshot $checkpoint[0] -Confirm:$false
    $report.CleanRestore = (Get-VM -Id $TargetId).State -eq 'Off'
    if (-not $report.CleanRestore) { throw 'Final checkpoint restore did not leave the expected powered-off baseline.' }
    $report.Stage = 'diagnostic_complete'
    $report.Verdict = 'completed_pending_host_file_check'
} catch {
    $report.Error = $_ | Out-String
    $report.Verdict = 'blocked'
    if (Test-Path -LiteralPath (Join-Path $WorkDirectory 'dispatch-invoked.json')) {
        $report.Activity = 'product_run'
        $report.ProductSubmissions = 1
    } elseif (Test-Path -LiteralPath (Join-Path $WorkDirectory 'dispatch-attempted.json')) {
        $report.Activity = 'product_run'
        $report.ProductSubmissions = 'unknown after one delivery attempt'
    }
} finally {
    if ($session) { Remove-PSSession -Session $session }
    $report.FinishedAt = (Get-Date).ToString('o')
    Save-Diagnostic
}
if ($report.Verdict -eq 'blocked') { exit 1 }
