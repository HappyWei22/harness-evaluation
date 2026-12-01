function Invoke-DoubaoRecovery {
    $original = [IO.File]::ReadAllText((Join-Path $Work 'host-report.json')) | ConvertFrom-Json
    $ready = [IO.File]::ReadAllText((Join-Path $Work 'dispatch-ready.json')) | ConvertFrom-Json
    $invoked = [IO.File]::ReadAllText((Join-Path $Work 'dispatch-invoked.json')) | ConvertFrom-Json
    if ($vm.State -notin 'Running','Off' -or $vm.ParentSnapshotId -ne $checkpointId -or
        $original.RunId -cne $run -or $original.VmId -cne [string]$vmId -or
        $original.CheckpointId -cne [string]$checkpointId -or $original.Workspace -cne $workspace -or
        $original.ProductSubmissions -ne 1 -or $original.CleanRestore -or
        $ready.RunId -cne $run -or $invoked.RunId -cne $run -or $invoked.PromptSha256 -cne $request.prompt_sha256) {
        throw '原豆包场次或虚拟机状态无法核对。'
    }
    foreach ($key in 'Desktop','ProductVersion','Model','Reasoning','Permissions','Skills','InvokedAt','Isolation') {
        $report[$key] = $original.$key
    }
    $report.Activity = 'product_run'
    $report.ProductSubmissions = 1
    $report.RecoveryAction = $RecoveryAction
    $report.Stage = 'verify_live_run'
    Save-HostReport
    if ($vm.State -eq 'Off') {
        if ($RecoveryAction -eq 'Retry') { throw '豆包虚拟机已关机，无法接着读取原对话。可确认跳过本场。' }
        $report.CollectionNote = '虚拟机已关机，原场已有的宿主机证据已保留。'
    } else {
        $session = New-PSSession -VMId $vmId -Credential $credential
        try {
            $boot = Invoke-Command -Session $session -ScriptBlock {
                (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
            }
            if ($boot -cne $original.Desktop.BootUtc) { throw '虚拟机已重启，无法继续处理原场。' }
            if ($RecoveryAction -eq 'Retry') {
                $report.Stage = 'observe_original_turn'
                Save-HostReport
                $evidence = Read-DoubaoOriginalTurn $session $ready
                $ui = $evidence.Desktop
                $report.Accepted = $ui.Accepted -eq $true
                $report.TerminalObserved = $ui.TerminalObserved -eq $true
                $report.TerminalCriterion = $ui.TerminalCriterion
                if (-not $report.Accepted -or -not $report.TerminalObserved -or $ui.Error) {
                    throw $(if ($ui.Error) { $ui.Error } else { '原场仍缺少接收或终态证据。' })
                }
            }
            $report.Stage = 'collect_output'
            Save-HostReport
            try {
                Save-DoubaoOutputs $session
                $report.ArchiveComplete = $true
            } catch {
                if ($RecoveryAction -ne 'Skip') { throw }
                $report.CollectionError = $_.Exception.Message
            }
        } finally {
            Remove-PSSession $session -ErrorAction SilentlyContinue
        }
    }
    $report.Stage = 'restore_checkpoint'
    Save-HostReport
    Restore-DoubaoCheckpoint
    $report.RestoredState = 'Off'
    $report.RestoredCheckpointId = [string]$checkpointId
    $report.CleanRestore = $true
    $report.Verdict = if ($RecoveryAction -eq 'Skip') { 'skipped' } else { 'pass' }
    $report.Stage = 'ready_to_close'
}

function Read-DoubaoOriginalTurn($session,$ready) {
    $name = "$run-resume-" + [guid]::NewGuid().ToString('N').Substring(0,12)
    $root = Join-Path $guestRoot $name
    $plan = [ordered]@{ RunId=$run; Workspace=$workspace; Prompt=$request.prompt;
        Outputs=@($request.outputs); TurnSeconds=[Math]::Min($TurnSeconds,45);
        ProcessId=$ready.ProcessId; WindowHandle=$ready.WindowHandle }
    Invoke-Command -Session $session -ArgumentList $root,($plan | ConvertTo-Json -Depth 5) -ScriptBlock {
        param($root,$json)
        [IO.Directory]::CreateDirectory($root) | Out-Null
        [IO.File]::WriteAllText((Join-Path $root 'plan.json'),$json)
    }
    foreach ($script in 'doubao_desktop.ps1','doubao_desktop_setup.ps1','workbuddy_workspace_files.ps1') {
        Copy-Item -LiteralPath (Join-Path $gate $script) -Destination $root -ToSession $session
    }
    try {
        Invoke-Command -Session $session -ArgumentList $root,$name,$user -ScriptBlock {
            param($root,$name,$user)
            $script = Join-Path $root 'doubao_desktop.ps1'
            $args = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "' + $script + '" -Resume'
            $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $args
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
            $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
            Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings | Out-Null
            Start-ScheduledTask -TaskName $name
        }
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(85)
        do {
            $raw = Invoke-Command -Session $session -ArgumentList (Join-Path $root 'desktop-result.json') -ScriptBlock {
                param($path)
                if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) }
            }
            if ($raw) { break }
            Start-Sleep -Milliseconds 750
        } while ([DateTimeOffset]::UtcNow -lt $deadline)
        if (-not $raw) { throw '原场界面观察未生成回执。' }
        $ui = $raw | ConvertFrom-Json
        if ($ui.RunId -cne $run) { throw '原场界面观察回执与请求号不一致。' }
        [IO.File]::WriteAllText((Join-Path $Work "$name.json"),$raw)
        [IO.File]::WriteAllText((Join-Path $Work 'recovery-desktop-result.json'),$raw)
        [pscustomobject]@{ Desktop=$ui }
    } finally {
        Invoke-Command -Session $session -ArgumentList $name -ErrorAction SilentlyContinue -ScriptBlock {
            param($name)
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($task) {
                if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
                Unregister-ScheduledTask -TaskName $name -Confirm:$false
            }
        }
    }
}
