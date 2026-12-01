function Invoke-WorkBuddyDesktop($guestSession, $package, $runId, $settings, [int]$timeoutSeconds = 120, [string]$releaseDirectory) {
    $guestRoot = "C:\Users\@@CFG:workbuddy.user@@\AppData\Local\Temp\$runId"
    $taskName = "Harness-WorkBuddy-$runId"
    $guestRoot = Invoke-Command -Session $guestSession -ArgumentList $guestRoot,$settings -ScriptBlock {
        param($root,$request)
        $ErrorActionPreference = 'Stop'
        if (Test-Path -LiteralPath $root) { throw 'Desktop probe directory already exists.' }
        New-Item -ItemType Directory -Path $root | Out-Null
        $request | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $root 'request.json') -Encoding UTF8
        $root
    }
    try {
        Copy-Item -LiteralPath (Join-Path $package 'workbuddy_desktop_probe.ps1') -Destination $guestRoot -ToSession $guestSession
        if ($settings.Mode -in @('workspace','diagnostic')) {
            Copy-Item -LiteralPath (Join-Path $package 'workbuddy_workspace_ui.ps1') -Destination $guestRoot -ToSession $guestSession
        }
        if ($settings.Mode -eq 'diagnostic') {
            Copy-Item -LiteralPath (Join-Path $package 'workbuddy_copy_line_ui.ps1') -Destination $guestRoot -ToSession $guestSession
            Copy-Item -LiteralPath (Join-Path $package 'workbuddy_workspace_files.ps1') -Destination $guestRoot -ToSession $guestSession
        }
        if ($settings.RequestedModel) {
            Copy-Item -LiteralPath (Join-Path $package 'workbuddy_model_ui.ps1') -Destination $guestRoot -ToSession $guestSession
        }
        Invoke-Command -Session $guestSession -ArgumentList $taskName,$guestRoot,$timeoutSeconds -ScriptBlock {
            param($name,$root,$seconds)
            $ErrorActionPreference = 'Stop'
            if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { throw 'Desktop probe task already exists.' }
            $script = Join-Path $root 'workbuddy_desktop_probe.ps1'
            $command = "Set-Location -LiteralPath '$root'; & ([scriptblock]::Create([IO.File]::ReadAllText('$script')))"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $argument = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -MTA -EncodedCommand $encoded"
            $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $argument -WorkingDirectory $root
            $principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\@@CFG:workbuddy.user@@" -LogonType Interactive -RunLevel Limited
            $taskSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds ([Math]::Max(480,$seconds + 30))) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $taskSettings | Out-Null
            Start-ScheduledTask -TaskName $name
        }
        $deadline = (Get-Date).AddSeconds($timeoutSeconds)
        $releaseDelivered = $false
        do {
            if ($releaseDirectory) {
                foreach ($name in @('dispatch-ready.json','dispatch-attempted.json','dispatch-invoked.json')) {
                    $destination = Join-Path $releaseDirectory $name
                    if (Test-Path -LiteralPath $destination) { continue }
                    $raw = Invoke-Command -Session $guestSession -ArgumentList (Join-Path $guestRoot $name) -ScriptBlock {
                        param($path)
                        if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) }
                    }
                    if ($raw) {
                        $temporary = "$destination.tmp"
                        [IO.File]::WriteAllText($temporary, $raw)
                        [IO.File]::Move($temporary, $destination)
                    }
                }
                $release = Join-Path $releaseDirectory 'dispatch-release.json'
                if (-not $releaseDelivered -and (Test-Path -LiteralPath $release -PathType Leaf)) {
                    $guestRelease = Join-Path $guestRoot 'dispatch-release.json'
                    $guestTemp = "$guestRelease.tmp"
                    Copy-Item -LiteralPath $release -Destination $guestTemp -ToSession $guestSession
                    Invoke-Command -Session $guestSession -ArgumentList $guestTemp,$guestRelease -ScriptBlock {
                        param($source,$destination)
                        [IO.File]::Move($source,$destination)
                    }
                    $releaseDelivered = $true
                }
            }
            $result = Invoke-Command -Session $guestSession -ArgumentList $guestRoot -ScriptBlock {
                param($root)
                $path = Join-Path $root 'desktop-result.json'
                if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw -Encoding UTF8 }
            }
            if ($result) { return ($result | ConvertFrom-Json) }
            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)
        $state = Invoke-Command -Session $guestSession -ArgumentList $taskName -ScriptBlock {
            param($name)
            Get-ScheduledTaskInfo -TaskName $name | Select-Object LastRunTime,LastTaskResult
        }
        throw "WorkBuddy desktop probe returned no report. LastTaskResult=$($state.LastTaskResult)"
    } finally {
        Invoke-Command -Session $guestSession -ArgumentList $taskName,$guestRoot -ScriptBlock {
            param($name,$root)
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($task) {
                if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task }
                Unregister-ScheduledTask -InputObject $task -Confirm:$false
            }
            foreach ($leaf in @('request.json','workbuddy_desktop_probe.ps1','workbuddy_workspace_ui.ps1',
                    'workbuddy_copy_line_ui.ps1','workbuddy_workspace_files.ps1','workbuddy_model_ui.ps1','dispatch-ready.json','dispatch-attempted.json','dispatch-invoked.json',
                    'dispatch-release.json','dispatch-release.json.tmp','desktop-result.tmp','desktop-result.json')) {
                $path = Join-Path $root $leaf
                if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
            }
            if ((Test-Path -LiteralPath $root -PathType Container) -and
                -not (Get-ChildItem -LiteralPath $root -Force)) { [IO.Directory]::Delete($root) }
        }
    }
}
