function Write-DispatchRecord([string]$name, $record) {
    $path = Join-Path $root $name
    [IO.File]::WriteAllText("$path.tmp", ($record | ConvertTo-Json -Depth 8))
    [IO.File]::Move("$path.tmp", $path)
}

function Get-DraftValue($element) {
    $pattern = $null
    if (-not $element.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        throw 'WorkBuddy cannot read back the frozen prompt.'
    }
    ([string]$pattern.Current.Value).Trim([char[]]@([char]0xFEFF,[char]0x200B))
}

function ConvertTo-WorkBuddyText([string]$text) {
    $text.Replace("`r`n", "`n").Replace("`r", "`n")
}

function Test-WorkBuddyPrompt([string]$observed, [string]$expected) {
    $display = ConvertTo-WorkBuddyText $observed
    $frozen = ConvertTo-WorkBuddyText $expected
    $display -ceq $frozen -or $display -ceq ($frozen + "`n")
}

function Get-DraftHash([string]$text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-LiveSendControl {
    Get-VisibleControls $window | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(^|\s)cr-send-button(\s|$)' -and $_.Current.Name -eq '发送'
    }
}

function Get-WorkBuddyTurn($nodes, [string]$prompt) {
    $condition = [Windows.Automation.Condition]::TrueCondition
    $lists = @($nodes | Where-Object {
        $_.Current.ClassName -match '(^|\s)cr-message-list(\s|$)'
    })
    if ($lists.Count -gt 1) { throw 'The WorkBuddy message list is ambiguous.' }
    $messages = @(if ($lists.Count -eq 1) {
        $lists[0].FindAll([Windows.Automation.TreeScope]::Descendants, $condition)
    })
    $users = @($messages | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Group -and
        $_.Current.ClassName -match '(^|\s)_editable_[a-z0-9_]+(\s|$)'
    })
    $matched = @(foreach ($user in $users) {
        $text = @($user.FindAll([Windows.Automation.TreeScope]::Descendants, $condition) |
            Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text } |
            ForEach-Object { $_.Current.Name })
        if (Test-WorkBuddyPrompt ($text -join "`n") $prompt) { $user }
    })
    $ratings = @($messages | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(^|\s)_ratingButton_[a-z0-9_]+(\s|$)'
    })
    $stop = @($nodes | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        ($_.Current.Name -match '^(停止(生成|执行|回答)?|Stop( generating)?)(?:$|[\s(（])' -or
         $_.Current.ClassName -match '(^|\s)cr-stop-button(\s|$)')
    })
    [pscustomobject]@{
        At = (Get-Date).ToString('o'); PromptMessages = $matched.Count; UserMessages = $users.Count
        LikeControls = @($ratings | Where-Object { $_.Current.Name -ceq '点赞' }).Count
        DislikeControls = @($ratings | Where-Object { $_.Current.Name -ceq '点踩' }).Count
        StopControls = $stop.Count
    }
}

function Test-WorkBuddyTurnEnded($observed, [bool]$accepted) {
    $accepted -and $observed.LikeControls -eq 1 -and $observed.DislikeControls -eq 1 -and $observed.StopControls -eq 0
}

. (Join-Path $root 'workbuddy_workspace_files.ps1')
if (-not $result.Workspace.Verified -or -not $result.Composer.Empty -or -not $result.Composer.Focused -or
    $result.WindowAlreadyOpen -or -not $result.AccessibilityArgumentObserved -or
    $result.ProductVersion -ne '5.11.3.0') {
    throw 'The task started outside the verified empty workspace and client version.'
}
$beforeSend = Get-WorkBuddyTurn @(Get-VisibleControls $window) $request.Prompt
if ($beforeSend.UserMessages -or $beforeSend.LikeControls -or $beforeSend.DislikeControls -or $beforeSend.StopControls) {
    throw 'The WorkBuddy conversation already has messages or an active turn.'
}
$draftControl = $composer[0]
$hostWindow = [IntPtr]$window.Current.NativeWindowHandle
if ([HarnessFolderDialog]::GetForegroundWindow() -ne $hostWindow) {
    [void][HarnessFolderDialog]::SetForegroundWindow($hostWindow)
    $draftControl.SetFocus()
}
if ([HarnessFolderDialog]::GetForegroundWindow() -ne $hostWindow -or -not $draftControl.Current.HasKeyboardFocus) {
    throw 'The foreground WorkBuddy composer could not be confirmed.'
}

$clip = [runspacefactory]::CreateRunspace()
$clip.ApartmentState = 'STA'
$clip.ThreadOptions = 'ReuseThread'
$clip.Open()
$writer = [powershell]::Create()
$writer.Runspace = $clip
try {
    $null = $writer.AddScript({
        param($text)
        Add-Type -AssemblyName System.Windows.Forms
        [Windows.Forms.Clipboard]::SetText($text)
    }).AddArgument([string]$request.Prompt).Invoke()
    if ($writer.HadErrors) { throw 'The test VM clipboard could not stage the diagnostic prompt.' }
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.SendKeys]::SendWait('^v')
    $until = (Get-Date).AddSeconds(8)
    do {
        $currentDraft = Get-DraftValue $draftControl
        if (Test-WorkBuddyPrompt $currentDraft $request.Prompt) { break }
        Start-Sleep -Milliseconds 350
    } while ((Get-Date) -lt $until)
} finally {
    $writer.Commands.Clear()
    $null = $writer.AddScript({
        param($text)
        if ([Windows.Forms.Clipboard]::GetText() -ceq $text) { [Windows.Forms.Clipboard]::Clear() }
    }).AddArgument([string]$request.Prompt).Invoke()
    $writer.Dispose()
    $clip.Dispose()
}

$sendButtons = @(Get-LiveSendControl)
$promptHash = Get-DraftHash $request.Prompt
if ($promptHash -cne $request.PromptSha256 -or -not (Test-WorkBuddyPrompt $currentDraft $request.Prompt) -or
    $sendButtons.Count -ne 1 -or -not $sendButtons[0].Current.IsEnabled) {
    throw 'Exact prompt readback or the uniquely enabled send button could not be verified.'
}
$inputs = @(foreach ($file in $request.Inputs) {
    $actual = Get-WorkBuddyWorkspaceFile $request.Workspace $file.path
    if ($actual.Missing -or $actual.Sha256 -cne $file.sha256) {
        throw "Frozen input does not match the workspace file: $($file.path)"
    }
    [pscustomobject]@{ Path = $file.path; Sha256 = $actual.Sha256 }
})
$absentOutputs = @(foreach ($relative in $request.Outputs) {
    $actual = Get-WorkBuddyWorkspaceFile $request.Workspace $relative
    if (-not $actual.Missing) { throw "A declared output already exists: $relative" }
    $relative
})
$result.ModelSelection = @(Get-VisibleControls $window |
    Where-Object { $_.Current.Name -match '^Select model:' } | ForEach-Object { $_.Current.Name })
if ($request.RequestedModel -and ($result.ModelSelection.Count -ne 1 -or
    (Get-WorkBuddyModelKey $result.ModelSelection[0]) -ne (Get-WorkBuddyModelKey $request.RequestedModel))) {
    throw 'The requested model did not remain selected after opening the workspace.'
}
$result.PermissionSelection = @(Get-VisibleControls $window |
    Where-Object { $_.Current.ClassName -match '(^|\s)cr-permission-setting(\s|$)' } |
    ForEach-Object { $_.Current.Name })
Write-DispatchRecord 'dispatch-ready.json' ([ordered]@{
    RunId = $request.RunId; VmId = $request.VmId; CheckpointId = $request.CheckpointId
    Workspace = $request.Workspace; PromptSha256 = $promptHash
    DraftReadbackSha256 = Get-DraftHash $currentDraft
    InputFiles = $inputs; AbsentOutputs = $absentOutputs
    GuestIsolationVerified = [bool]$request.GuestIsolationVerified
    WorkBuddyInboundFirewallVerified = [bool]$request.WorkBuddyInboundFirewallVerified
    SendEnabled = $sendButtons[0].Current.IsEnabled
    Model = $result.ModelSelection; Permission = $result.PermissionSelection
    At = (Get-Date).ToString('o')
})

$releasePath = Join-Path $root 'dispatch-release.json'
$until = (Get-Date).AddSeconds(42)
while (-not (Test-Path -LiteralPath $releasePath) -and (Get-Date) -lt $until) {
    Start-Sleep -Milliseconds 300
}
if (-not (Test-Path -LiteralPath $releasePath -PathType Leaf)) { throw 'No single-use host release was received.' }
$release = Get-Content -LiteralPath $releasePath -Raw -Encoding UTF8 | ConvertFrom-Json
$sendButtons = @(Get-LiveSendControl)
if ($release.RunId -cne $request.RunId -or $release.Workspace -cne $request.Workspace -or
    $release.PermitId -cnotmatch '^[a-f0-9]{32}$' -or $release.PromptSha256 -cne $promptHash -or
    -not (Test-WorkBuddyPrompt (Get-DraftValue $draftControl) $request.Prompt) -or
    $sendButtons.Count -ne 1 -or -not $sendButtons[0].Current.IsEnabled -or
    @(Find-WorkspaceSelector | Where-Object { $_.Current.Name -ceq $request.WorkspaceLabel }).Count -ne 1) {
    throw 'The release or live WorkBuddy scene no longer matches the authorized submission.'
}
if ($request.RequestedModel) {
    $liveModel = Get-WorkBuddyModelSelector
    if (-not $liveModel -or
        (Get-WorkBuddyModelKey $liveModel.Current.Name) -ne (Get-WorkBuddyModelKey $request.RequestedModel)) {
        throw 'The selected model changed before dispatch.'
    }
}
$invokeSend = $null
if (-not $sendButtons[0].TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invokeSend)) {
    throw 'The enabled WorkBuddy send control does not support Invoke.'
}
$dispatch = [ordered]@{ RunId = $request.RunId; PermitId = $release.PermitId; PromptSha256 = $promptHash
    Workspace = $request.Workspace; At = (Get-Date).ToString('o') }
Write-DispatchRecord 'dispatch-attempted.json' $dispatch
$invokeSend.Invoke()
$result.ProductSubmissions = 1
$dispatch.ReturnedAt = (Get-Date).ToString('o')
Write-DispatchRecord 'dispatch-invoked.json' $dispatch

$until = (Get-Date).AddSeconds($request.TurnSeconds)
$stable = 0
$result.TaskObservations = @()
do {
    $observed = Get-WorkBuddyTurn @(Get-VisibleControls $window) $request.Prompt
    $result.TaskObservations += $observed
    if ($observed.UserMessages -gt 1 -or ($observed.UserMessages -eq 1 -and $observed.PromptMessages -ne 1)) {
        throw 'An unexpected user message was observed in the WorkBuddy conversation.'
    }
    if ($observed.PromptMessages -eq 1) { $result.Accepted = $true }
    if (Test-WorkBuddyTurnEnded $observed ([bool]$result.Accepted)) {
        $stable++
    } else { $stable = 0 }
    if ($stable -ge 2) {
        $result.TerminalObserved = $true
        $result.TerminalCriterion = 'same fresh conversation, observed frozen prompt, a single final assistant feedback pair, and no stop control on two observations'
        break
    }
    Start-Sleep -Seconds 3
} while ((Get-Date) -lt $until)
if (-not $result.TerminalObserved) {
    $result.ObservationLimitAt = (Get-Date).ToString('o')
    throw 'WorkBuddy did not expose the expected terminal UI evidence within the observation window.'
}
