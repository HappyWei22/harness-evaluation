function Get-CodexTextHash([string]$text) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function Find-CodexNativeTurn($plan, [DateTimeOffset]$attemptedAt) {
    $sessionRoot = Join-Path $env:USERPROFILE '.codex\sessions'
    if (-not (Test-Path -LiteralPath $sessionRoot -PathType Container)) { return }
    $day = $attemptedAt.UtcDateTime.Date
    $directories = @($day.AddDays(-1),$day,$day.AddDays(1) | ForEach-Object {
        Join-Path $sessionRoot $_.ToString('yyyy-MM-dd').Replace('-','\')
    })
    $logs = @(Get-ChildItem -LiteralPath $directories -Filter 'rollout-*.jsonl' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -ge $attemptedAt.UtcDateTime -and $_.Length -le 16MB -and
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
    $matches = @(foreach ($log in $logs) {
        $record = Read-CodexNativeTurn $log $plan $attemptedAt
        if ($record) { $record }
    })
    if ($matches.Count -gt 1) { throw 'More than one Codex session recorded the frozen prompt in this workspace.' }
    if ($matches.Count -eq 1) { $matches[0] }
}

function Read-CodexNativeTurn($log, $plan, [DateTimeOffset]$attemptedAt) {
    $stream = [IO.File]::Open($log.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $reader = [IO.StreamReader]::new($stream)
    $sessionId = $null
    $contexts = @{}
    $turns = @{}
    $tools = [Collections.Generic.List[string]]::new()
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line -notmatch '"type"\s*:\s*"(session_meta|event_msg|turn_context|response_item)"') { continue }
            try { $row = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            $payload = $row.payload
            if (-not $sessionId) {
                if ($row.type -ne 'session_meta' -or
                    ([string]$payload.cwd).Replace('/','\').TrimEnd('\') -ine $plan.Workspace -or -not $payload.id) { return }
                $sessionId = $payload.id
                continue
            }
            if ($row.timestamp -and ([DateTimeOffset]$row.timestamp) -lt $attemptedAt.AddSeconds(-2)) { continue }
            if ($row.type -eq 'turn_context' -and $payload.turn_id) {
                $contexts[$payload.turn_id] = $payload
                continue
            }
            if ($row.type -eq 'response_item' -and $payload.type -in @('function_call','custom_tool_call') -and $payload.name) {
                $tools.Add([string]$payload.name)
            }
            if ($row.type -ne 'event_msg' -or -not $payload.turn_id) { continue }
            if (-not $turns.ContainsKey($payload.turn_id)) {
                $turns[$payload.turn_id] = @{ Dispatched = $false; StartedAt = $null; AcceptedAt = $null
                    TerminalAt = $null; TerminalStatus = $null; FinalReply = $null
                    NativePromptSha256 = $null; PromptComparison = $null }
            }
            $turn = $turns[$payload.turn_id]
            if ($payload.type -eq 'task_started') { $turn.StartedAt = $row.timestamp }
            if ($payload.type -eq 'item_completed' -and $payload.item.type -eq 'UserMessage') {
                if ($payload.thread_id -and $payload.thread_id -ne $sessionId) {
                    throw 'Codex logged a different session ID for the user message.'
                }
                $text = @($payload.item.content | Where-Object type -eq 'text' | ForEach-Object text) -join ''
                $nativeHash = Get-CodexTextHash $text
                $comparison = if ($nativeHash -ceq $plan.PromptSha256) {
                    'exact'
                } elseif ($text.EndsWith([string][char]10) -and
                    (Get-CodexTextHash $text.Substring(0,$text.Length - 1)) -ceq $plan.PromptSha256) {
                    'codex_added_one_terminal_lf'
                }
                if ($comparison) {
                    if ($turn.Dispatched) { throw 'The same Codex turn recorded the frozen prompt twice.' }
                    $turn.Dispatched = $true
                    $turn.AcceptedAt = $row.timestamp
                    $turn.NativePromptSha256 = $nativeHash
                    $turn.PromptComparison = $comparison
                }
            } elseif ($payload.type -eq 'task_complete' -and $turn.Dispatched) {
                $turn.TerminalAt = $row.timestamp
                $turn.TerminalStatus = 'completed'
                $turn.FinalReply = $payload.last_agent_message
            } elseif ($payload.type -eq 'turn_aborted' -and $turn.Dispatched) {
                $turn.TerminalAt = $row.timestamp
                $turn.TerminalStatus = 'aborted'
            }
        }
        $accepted = @($turns.GetEnumerator() | Where-Object { $_.Value.Dispatched })
        if ($accepted.Count -gt 1) { throw 'Codex logged the frozen prompt in more than one turn.' }
        if ($accepted.Count -eq 1) {
            $id = $accepted[0].Key
            $turn = $accepted[0].Value
            $context = $contexts[$id]
            [pscustomobject]@{
                Source = $log.Name; SessionId = $sessionId; TurnId = $id; Workspace = $plan.Workspace
                ComposerPromptSha256 = $plan.PromptSha256; NativePromptSha256 = $turn.NativePromptSha256
                PromptComparison = $turn.PromptComparison; AcceptedAt = $turn.AcceptedAt; StartedAt = $turn.StartedAt
                TerminalAt = $turn.TerminalAt; TerminalStatus = $turn.TerminalStatus; FinalReply = $turn.FinalReply
                Model = $context.model; ApprovalPolicy = $context.approval_policy; SandboxPolicy = $context.sandbox_policy
                ToolsObserved = @($tools | Sort-Object -Unique)
            }
        }
    } finally { $reader.Dispose() }
}
