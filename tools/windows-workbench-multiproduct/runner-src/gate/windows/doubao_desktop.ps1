param([switch]$Resume)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$plan = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'plan.json')) | ConvertFrom-Json
$result = [ordered]@{
    RunId=$plan.RunId; StartedAt=[DateTimeOffset]::Now.ToString('o')
    ProductSubmissions=0; Accepted=$false; TerminalObserved=$false; Observations=@()
}
function Save-Record([string]$name,$record) {
    $file = Join-Path $PSScriptRoot $name
    $temporary = "$file.tmp"
    [IO.File]::WriteAllText($temporary,($record | ConvertTo-Json -Depth 12))
    [IO.File]::Move($temporary,$file)
}
function Get-Controls($area) {
    $area.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition) |
        Where-Object { -not $_.Current.IsOffscreen }
}
function Get-DoubaoProjectChip($controls,[string]$label) {
    $controls | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.Name -ceq $label -and $_.Current.ClassName -match 'liteButton-' }
}
function Get-DoubaoComposer($controls) {
    $controls | Where-Object { $_.Current.IsEnabled -and
        $_.Current.ClassName -match '(?:^|\s)ProseMirror(?:\s|$)' -and
        [Windows.Automation.TextPattern]::Pattern -in $_.GetSupportedPatterns() }
}
function Normalize-Newlines([string]$text) {
    $text.Replace([string][char]13 + [char]10,[string][char]10)
}
function Get-TextHash([string]$text) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}
function Get-DoubaoDeliveryPattern([string]$workspace,$outputs) {
    $paths = @(foreach ($relative in $outputs) {
        foreach ($path in $relative,(Join-Path $workspace $relative)) {
            [regex]::Escape($path.Replace('\','/')).Replace('/','[/\\]')
        }
    })
    if ($paths.Count) { '(?:[.][/\\])?(?:' + ($paths -join '|') + ')' }
}

function Test-DoubaoCompletionText([string]$text,[string]$deliveryPattern) {
    $label = $text.Trim().Trim([char]96)
    if ($label -match '^[“「"]?已完成[。.!！]?[”」"]?$') { return $true }
    if (-not $deliveryPattern) { return $false }
    if ($label -match "^$deliveryPattern[。.!！]?$") { return $true }
    $receiptLabel = '产物路径|交付路径|文件路径|已完成|已写入|已保存|已生成'
    $boundary = '(?<![\w./\\-])' + $deliveryPattern + '(?=$|[\s。!！？，、；：:”」"）)\x60]|\.(?=$|\s))'
    ($label -match $receiptLabel) -and ($label -match $boundary)
}

function Get-TurnState($controls) {
    $minX = $window.Current.BoundingRectangle.X + 280
    $texts = @($controls | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and
        $_.Current.BoundingRectangle.X -ge $minX })
    $sentPrompt = Normalize-Newlines $plan.Prompt
    $sent = @(foreach ($node in $texts) {
        if ((Normalize-Newlines $node.Current.Name) -cne $sentPrompt) { continue }
        $parent = [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($node)
        $isDraft = $false
        while ($parent -and -not $parent.Equals($window)) {
            if ($parent.Current.ClassName -match '(?:^|\s)ProseMirror(?:\s|$)') { $isDraft = $true; break }
            $parent = [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($parent)
        }
        if (-not $isDraft) { $node }
    })
    $buttons = @($controls | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button })
    $signals = @()
    if ($sent.Count -eq 1) {
        $messageBottom = $sent[0].Current.BoundingRectangle.Bottom
        $editors = @(Get-DoubaoComposer $controls)
        $composerTop = if ($editors.Count -eq 1) { $editors[0].Current.BoundingRectangle.Top }
                       else { $window.Current.BoundingRectangle.Bottom - 60 }
        $deliveryPattern = Get-DoubaoDeliveryPattern $plan.Workspace $plan.Outputs
        $signals = @($texts | Where-Object {
            $node = $_.Current
            $node.BoundingRectangle.Top -ge ($messageBottom - 2) -and
            $node.BoundingRectangle.Bottom -le $composerTop -and
            (Test-DoubaoCompletionText ([string]$node.Name) $deliveryPattern)
        } | ForEach-Object { $_.Current.Name } | Select-Object -Unique)
    }
    $feedback = @($buttons | Where-Object {
        $_.Current.Name -match '^(点赞|点踩|喜欢|不喜欢|有帮助|没有帮助|赞同|不赞同)(?:$|[\s（(])' -or
        $_.Current.ClassName -match '(?:message|feedback)[^ ]*(?:like|dislike)|(?:like|dislike)[^ ]*feedback'
    })
    $stop = @($buttons | Where-Object { $_.Current.Name -match '^(停止|取消生成|中止)(?:$|生成|运行|执行|回答|任务|[\s（(])' -or
        $_.Current.ClassName -match 'flow-end-msg-stop' })
    $confirm = @($buttons | Where-Object {
        $_.Current.Name -match '^(?:始终允许|仅本次允许|允许本次|本次允许|此次允许|仅此一次|允许一次|拒绝|确认执行)(?:$|[\s（(])'
    })
    $presentOutputs = @($plan.Outputs | Where-Object { [IO.File]::Exists((Join-Path $plan.Workspace $_)) })
    [ordered]@{
        At=[DateTimeOffset]::Now.ToString('o'); ExactConversationPrompt=$sent.Count
        PromptInMessageClass=@($sent | ForEach-Object { $_.Current.ClassName } | Select-Object -Unique)
        CompletionText=$signals; FeedbackControls=@($feedback | ForEach-Object {$_.Current.Name})
        StopControls=$stop.Count; PresentOutputs=$presentOutputs
        ConfirmationControls=@($confirm | ForEach-Object {$_.Current.Name})
    }
}
function Get-ReadyState {
    $controls = @(Get-Controls $window)
    $label = Split-Path -Leaf $plan.Workspace
    $buttons = @($controls | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button })
    $project = @(Get-DoubaoProjectChip $controls $label)
    $local = @($buttons | Where-Object { $_.Current.Name -ceq '本地电脑' })
    $editor = @(Get-DoubaoComposer $controls)
    $send = @($buttons | Where-Object { $_.Current.IsEnabled -and $_.Current.Name -ceq '发送' -and
        $_.Current.AutomationId -ceq 'flow-end-msg-send' })
    $model = Get-DoubaoModelState $controls
    $permission = @($buttons | Where-Object { $_.Current.Name -ceq '按需确认' })
    if ($project.Count -ne 1 -or $local.Count -ne 1 -or $editor.Count -ne 1 -or $send.Count -ne 1 -or
        $permission.Count -ne 1) {
        throw "Expected one verified local project, editor, send and permission. Counts: $($project.Count),$($local.Count),$($editor.Count),$($send.Count),$($permission.Count)."
    }
    if ($model.Reasoning -cne $plan.Reasoning) { throw "推理强度未读回「$($plan.Reasoning)」。" }
    $text = [string]$editor[0].GetCurrentPattern([Windows.Automation.TextPattern]::Pattern).DocumentRange.GetText(-1)
    $turn = Get-TurnState $controls
    $actualText = Normalize-Newlines $text
    if ($actualText -cne (Normalize-Newlines $plan.Prompt) -or $turn.ExactConversationPrompt -ne 0 -or
        $turn.CompletionText.Count -or $turn.StopControls -or $turn.PresentOutputs.Count) {
        throw '当前豆包界面无法核对为题面一致、尚未发送的空白新任务。'
    }
    $inputs = @(foreach ($item in $plan.Inputs) {
        $sample = Get-WorkBuddyWorkspaceFile $plan.Workspace $item.path 512MB
        if ($sample.Missing -or $sample.Sha256 -cne $item.sha256) { throw "题包输入指纹不一致 $($item.path)" }
        [ordered]@{ path=$item.path; sha256=$sample.Sha256; size=$sample.Size }
    })
    foreach ($relative in $plan.Outputs) {
        if (-not (Get-WorkBuddyWorkspaceFile $plan.Workspace $relative 512MB).Missing) {
            throw "发送前已有同名产物 $relative"
        }
    }
    [pscustomobject]@{ Send=$send[0]; Model=$model.Label; Reasoning=$model.Reasoning; Permission=$permission[0].Current.Name;
        DraftHash=(Get-TextHash $actualText); RawDraftHash=(Get-TextHash $text); Inputs=$inputs }
}
. (Join-Path $PSScriptRoot 'doubao_desktop_setup.ps1')
. (Join-Path $PSScriptRoot 'workbuddy_workspace_files.ps1')
try {
    if ($Resume) {
        $result.PreparationStage = 'resume_observation'
        $window = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$plan.WindowHandle)
        $process = Get-Process -Id $plan.ProcessId -ErrorAction Stop
        $expectedExe = Join-Path $env:LOCALAPPDATA 'DoubaoWork\Application\app\DoubaoWork.exe'
        if ($window.Current.ProcessId -ne $process.Id -or $process.Path -ine $expectedExe -or
            $process.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) {
            throw '原豆包工作窗口已不可核对。'
        }
        $result.ProductSubmissions = 1
    } else {
        $result.PreparationStage = 'launch'
        $window = Get-DoubaoWindow
        $result.WindowHandle = $window.Current.NativeWindowHandle
        $result.ProcessId = $window.Current.ProcessId
        Set-DoubaoProject $window $plan $result
        $result.PreparationStage = 'reasoning'
        $before = Get-DoubaoModelState @(Get-Controls $window)
        $result.ReasoningBefore = $before.Reasoning
        $selected = Set-DoubaoReasoning $window $plan.Reasoning
        $result.Reasoning = $selected.Reasoning
        $result.PreparationStage = 'verify_draft'
        $ready = Get-ReadyState
        $binding = [ordered]@{
            RunId=$plan.RunId; VmId=$plan.VmId; CheckpointId=$plan.CheckpointId
            Workspace=$plan.Workspace; PromptSha256=$plan.PromptSha256; DraftSha256=$ready.DraftHash
            RawDraftSha256=$ready.RawDraftHash; Inputs=$ready.Inputs
            Outputs=$plan.Outputs; VerifiedDraft=$true; SendEnabled=$true
            Model=$ready.Model; Reasoning=$ready.Reasoning; Permission=$ready.Permission
            WindowHandle=$result.WindowHandle; ProcessId=$result.ProcessId
        }
        Save-Record 'dispatch-ready.json' $binding
        $result.Model = $ready.Model
        $result.Permission = $ready.Permission
        $result.PreparationStage = 'ready'
        if ($plan.Probe) { return }
        $releaseFile = Join-Path $PSScriptRoot 'dispatch-release.json'
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
        while (-not [IO.File]::Exists($releaseFile) -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
        if (-not [IO.File]::Exists($releaseFile)) { throw 'No host release arrived.' }
        $release = [IO.File]::ReadAllText($releaseFile) | ConvertFrom-Json
        foreach ($key in $binding.Keys) {
            $expectedValue = ConvertTo-Json -InputObject $binding[$key] -Compress -Depth 5
            $receivedValue = ConvertTo-Json -InputObject $release.$key -Compress -Depth 5
            if ($receivedValue -cne $expectedValue) { throw "宿主机提交许可与现场配置不一致 $key。" }
        }
        if ($release.PermitId -cnotmatch '^[a-f0-9]{32}$' -or
            [DateTimeOffset]::Parse($release.ExpiresAt) -le [DateTimeOffset]::UtcNow) {
            throw 'Invalid or expired release.'
        }
        $live = Get-ReadyState
        if ($live.Model -cne $ready.Model -or $live.Reasoning -cne $ready.Reasoning -or $live.Permission -cne $ready.Permission -or
            $live.DraftHash -cne $ready.DraftHash -or $live.RawDraftHash -cne $ready.RawDraftHash) {
            throw '发送前题面、模型或权限发生变化。'
        }
        $invoke = $live.Send.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
        $receipt = [ordered]@{ RunId=$plan.RunId; PermitId=$release.PermitId; At=[DateTimeOffset]::Now.ToString('o')
            Workspace=$plan.Workspace; PromptSha256=$plan.PromptSha256 }
        Save-Record 'dispatch-attempted.json' $receipt
        $invoke.Invoke()
        $result.ProductSubmissions = 1
        $receipt.InvokedAt = [DateTimeOffset]::Now.ToString('o')
        Save-Record 'dispatch-invoked.json' $receipt
    }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds([int]$plan.TurnSeconds)
    $stable = 0
    $buttonHints = @()
    do {
        $controls = @(Get-Controls $window)
        if ($Resume -and @(Get-DoubaoProjectChip $controls (Split-Path -Leaf $plan.Workspace)).Count -ne 1) {
            throw '当前豆包窗口未显示原场工作区。请切回原任务后继续核对。'
        }
        $turn = Get-TurnState $controls
        $result.Observations += [pscustomobject]$turn
        if ($turn.ExactConversationPrompt -gt 1) { throw 'Multiple matching conversation prompts were observed.' }
        if ($turn.ExactConversationPrompt -eq 1 -and -not $result.Accepted) {
            $result.Accepted = $true
            $turn.RunId = $plan.RunId
            Save-Record 'first-accepted.json' $turn
        }
        $buttonHints = @($controls | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
            $_.Current.BoundingRectangle.X -ge ($window.Current.BoundingRectangle.X + 285) -and
            ($_.Current.Name -match '点赞|点踩|喜欢|复制|重新生成|评估|发送|停止|允许|同意|继续|拒绝' -or
             $_.Current.ClassName -match 'flow-end-msg-|message-action|feedback') } |
            ForEach-Object { [pscustomobject]@{ Name=$_.Current.Name; Id=$_.Current.AutomationId; Class=$_.Current.ClassName } })
        $explicitDone = @($turn.CompletionText | Where-Object {
            ([string]$_).Trim() -match '^[“「"]?已完成[。.!！]?[”」"]?$'
        }).Count -gt 0
        $declaredDelivery = $turn.CompletionText.Count -gt 0 -and $turn.PresentOutputs.Count -eq $plan.Outputs.Count
        if ($turn.ExactConversationPrompt -eq 1 -and $turn.StopControls -eq 0 -and
            -not $turn.ConfirmationControls.Count -and ($explicitDone -or $declaredDelivery -or $turn.FeedbackControls.Count -ge 2)) {
            if (++$stable -ge 3) {
                $result.TerminalObserved = $true
                $result.TerminalCriterion = '同一题面下，连续三次看到完成回复、声明产物回执或任务反馈，且没有停止控件或等待确认。'
                break
            }
        } else { $stable = 0 }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $result.ButtonHints = $buttonHints
    if (-not $result.TerminalObserved) {
        $result.ObservationLimitAt = [DateTimeOffset]::Now.ToString('o')
        throw '在观察期限内未核实豆包任务结束，已保留本场。'
    }
} catch {
    $result.Error = $_.Exception.Message
    $result.ErrorId = $_.FullyQualifiedErrorId
    $result.ErrorLine = $_.InvocationInfo.ScriptLineNumber
}
finally {
    $result.FinishedAt = [DateTimeOffset]::Now.ToString('o')
    Save-Record 'desktop-result.json' $result
}
