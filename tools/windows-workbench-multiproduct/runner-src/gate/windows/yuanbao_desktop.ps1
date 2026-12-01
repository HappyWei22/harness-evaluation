param([switch]$Resume)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'yuanbao_run_settings.ps1')
. (Join-Path $PSScriptRoot 'yuanbao_task_ui.ps1')
. (Join-Path $PSScriptRoot 'workbuddy_workspace_files.ps1')
$plan = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'plan.json')) | ConvertFrom-Json
$result = [ordered]@{ RunId=$plan.RunId; ProductSubmissions=0; Accepted=$false; TerminalObserved=$false
    DeliveryChecked=$false; Observations=@(); StartedAt=[DateTimeOffset]::Now.ToString('o') }

function Save-YuanbaoRecord([string]$name,$record) {
    $path = Join-Path $PSScriptRoot $name
    [IO.File]::WriteAllText("$path.tmp",($record | ConvertTo-Json -Depth 12))
    [IO.File]::Move("$path.tmp",$path)
}

function Get-YuanbaoConversationView($window) {
    $nodes = @(Get-YuanbaoVisibleControls $window)
    $content = @($nodes | Where-Object { $_.Current.ClassName -match '(?:^|\s)agent-chat__list__content(?:\s|$)' })
    if ($content.Count -gt 1) { throw '元宝同时显示多个对话区。' }
    $turns = @(if ($content.Count -eq 1) {
        $content[0].FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) | Where-Object {
            $_.Current.ClassName -match '(?:^|\s)agent-chat__list__item--human(?:\s|$)|__dialogWrapAi(?:\s|$)'
        }
    })
    $stop = @($nodes | Where-Object {
        $_.Current.ControlType.ProgrammaticName -in 'ControlType.Button','ControlType.Group','ControlType.Hyperlink' -and
        ($_.Current.Name -match '^(停止(生成|回答|运行)?|停止任务|中止任务)(?:$|\s)' -or
        $_.Current.AutomationId -match 'yuanbao-(?:stop|abort)')
    })
    [pscustomobject]@{ Nodes=$nodes; Turns=$turns; ConversationAreas=$content.Count; Content=$content[0]; StopControls=$stop.Count }
}

function Get-YuanbaoTurn($window,$state) {
    $view = Get-YuanbaoConversationView $window
    $condition = [Windows.Automation.Condition]::TrueCondition
    $turns = $view.Turns
    $expected = Normalize-YuanbaoText $state.RenderedPrompt
    $humanCount = 0
    $matched = @(for ($i=0; $i -lt $turns.Count; $i++) {
        if ($turns[$i].Current.ClassName -notmatch '(?:^|\s)agent-chat__list__item--human(?:\s|$)') { continue }
        $humanCount++
        $turns[$i].FindAll([Windows.Automation.TreeScope]::Descendants,$condition) | Where-Object {
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and
            (Normalize-YuanbaoText ([string]$_.Current.Name)) -ceq $expected
        } | ForEach-Object { $i }
    })
    $reply = if ($matched.Count -eq 1 -and $matched[0]+1 -lt $turns.Count) {
        $next = $turns[$matched[0]+1]
        if ($next.Current.ClassName -match '__dialogWrapAi(?:\s|$)') {
            @($next.FindAll([Windows.Automation.TreeScope]::Descendants,$condition))
        }
    }
    $outputNames = @($state.Outputs | ForEach-Object { [string]$_.name })
    $replyTexts = @($reply | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text })
    $outputPattern = ($outputNames | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $clauses = @($replyTexts | Where-Object { $_.Current.Name -match '已完成|已写入|已生成|处理完成|无法|未能' -or
        ($outputPattern -and $_.Current.Name -match $outputPattern) } | ForEach-Object { $_.Current.Name } | Select-Object -First 14 -Unique)
    $feedback = @($reply | Where-Object { $_.Current.Name -match '^(点赞|点踩|赞同|不赞同|喜欢|不喜欢|重新生成|重新回答|复制回答)(?:$|\s)' })
    $hints = @(foreach ($item in $reply) {
        $c = $item.Current
        if ($c.Name -match '^(下载|保存|已完成|已写入|已生成|处理完成|无法|未能)' -or
            ($outputPattern -and $c.Name -match $outputPattern) -or $c.ClassName -match 'feedback|download|artifact|like-button|replace-fileLink-card') {
            [pscustomobject]@{ Name=$c.Name; Type=$c.ControlType.ProgrammaticName; Class=$c.ClassName; Id=$c.AutomationId
                Bounds=$c.BoundingRectangle.ToString(); Offscreen=$c.IsOffscreen }
        }
    })
    [pscustomobject]@{ At=[DateTimeOffset]::Now.ToString('o'); ExactConversationPrompt=$matched.Count
        CompletionText=$clauses; Feedback=@($feedback | ForEach-Object {$_.Current.Name} | Select-Object -Unique)
        StopControls=$view.StopControls; HumanTurns=$humanCount; AssistantTurns=($turns.Count-$humanCount); ReplyElements=$reply; Hints=$hints }
}

function Get-YuanbaoDownloadControl($reply,[string]$name) {
    $escaped = [regex]::Escape($name)
    $named = @($reply | Where-Object {
        $_.Current.IsEnabled -and $_.Current.Name -match ('^(?:下载|保存)\s*[\u300c\u201c]?' + $escaped + '(?:[\u300d\u201d]|\s|$)') -and
        [Windows.Automation.InvokePattern]::Pattern -in $_.GetSupportedPatterns()
    })
    if ($named.Count -eq 1) { return $named[0] }
    if ($named.Count -gt 1) { throw "元宝产物 $name 的下载操作不唯一。" }
    $labels = @($reply | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and $_.Current.Name -ceq $name })
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    foreach ($label in $labels) {
        $parent = $walker.GetParent($label)
        for ($i=0; $parent -and $i -lt 4; $i++) {
            $children = @(Get-YuanbaoVisibleControls $parent)
            $download = @($children | Where-Object { $_.Current.IsEnabled -and $_.Current.Name -match '^(下载|下载文件|另存为)$' -and
                [Windows.Automation.InvokePattern]::Pattern -in $_.GetSupportedPatterns() })
            if ($download.Count -eq 1) { return $download[0] }
            if ($download.Count -gt 1) { break }
            $parent = $walker.GetParent($parent)
        }
    }
}

function Get-YuanbaoActiveFileTab($window,[string]$name) {
    Get-YuanbaoSettingsControl $window 'Button' {
        $_.Current.ClassName -match '__workspaceTabActive(?:\s|$)' -and $_.Current.Name -ceq "$name 关闭 $name"
    }
}

function Open-YuanbaoFilePreview($window,$reply,[string]$name) {
    # The accessibility name inserts whitespace at the filename's ellipsis split.
    $filename = ($name.ToCharArray() | ForEach-Object { [regex]::Escape([string]$_) }) -join '\s*'
    $cards = @($reply | Where-Object {
        $_.Current.IsEnabled -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(?:^|\s)hyc-common-markdown__replace-fileLink-card(?:\s|$)' -and
        $_.Current.Name -cmatch ('^' + $filename + '(?:\s|$)')
    })
    if ($cards.Count -ne 1) { throw "元宝回复中未找到唯一匹配的「$name」文件卡片。" }
    if ($cards[0].Current.ClassName -notmatch '__active(?:\s|$)') {
        if ($cards[0].Current.IsOffscreen) {
            $cards[0].GetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView()
        }
        Invoke-YuanbaoControl $cards[0]
    }
    $tab = Get-YuanbaoActiveFileTab $window $name
    $toolbar = Get-YuanbaoSettingsControl $window 'Group' {
        $_.Current.IsEnabled -and $_.Current.ClassName -cmatch '(?:^|\s)toolbar-export-format(?:\s|$)' -and
        $_.Current.BoundingRectangle.Left -ge $tab.Current.BoundingRectangle.Left -and
        @(Get-YuanbaoVisibleControls $_ | Where-Object { $_.Current.Name -ceq '下载' }).Count -eq 1
    }
    if ($toolbar.Current.ClassName -notmatch '(?:^|\s)t-popup-open(?:\s|$)') {
        $trigger = Get-YuanbaoSettingsControl $toolbar 'Group' {
            $_.Current.IsEnabled -and $_.Current.Name -ceq '下载' -and $_.Current.ClassName -match '__download(?:\s|$)'
        }
        Click-YuanbaoControl $window $trigger
    }
    $format = [IO.Path]::GetExtension($name).TrimStart('.').ToUpperInvariant()
    Get-YuanbaoSettingsControl $window 'ListItem' {
        $_.Current.IsEnabled -and $_.Current.Name -ceq $format -and
        $_.Current.ClassName -match '(?:^|\s)t-dropdown__item(?:\s|$)' -and
        $_.Current.BoundingRectangle.Top -ge $toolbar.Current.BoundingRectangle.Bottom
    }
}

function Get-FreshYuanbaoDownload([string]$name,[DateTimeOffset]$after) {
    $folder = Join-Path $env:USERPROFILE 'Downloads'
    if (-not [IO.Directory]::Exists($folder)) { return }
    $path = @(Get-ChildItem -LiteralPath $folder -File -ErrorAction Stop | Where-Object {
        $_.Name -ceq $name -and $_.LastWriteTimeUtc -ge $after.UtcDateTime
    })
    if ($path.Count -eq 1) {
        $check = Get-WorkBuddyWorkspaceFile $folder $name 512MB
        if (-not $check.Missing) { $check }
    }
}

function Save-YuanbaoDelivery($window,$plan,[DateTimeOffset]$sentAt,$probeReply) {
    $saveTitle = '^(另存为|Save As)$'
    foreach ($item in $plan.Outputs) {
        $target = Get-WorkBuddyWorkspaceFile $plan.Workspace $item.path 512MB
        if (-not $target.Missing) { continue }
        $destination = Join-Path $plan.Workspace $item.path
        $file = Get-FreshYuanbaoDownload $item.name $sentAt
        if (-not $file) {
            $reply = if ($plan.SaveFailureProbe -and $probeReply) { $probeReply } else {
                $turn = Get-YuanbaoTurn $window $plan
                if ($turn.ExactConversationPrompt -ne 1) { throw '下载前无法再次确认原场对话。' }
                $turn.ReplyElements
            }
            if (-not (Get-YuanbaoFilePicker $window $saveTitle)) {
                $button = Get-YuanbaoDownloadControl $reply $item.name
                if ($button) {
                    Invoke-YuanbaoControl $button
                } else {
                    $format = Open-YuanbaoFilePreview $window $reply $item.name
                    Click-YuanbaoControl $window $format
                }
            }
            $until = [DateTimeOffset]::UtcNow.AddSeconds(18)
            do {
                Start-Sleep -Milliseconds 650
                $target = Get-WorkBuddyWorkspaceFile $plan.Workspace $item.path 512MB
                if (-not $target.Missing) { break }
                $dialog = Get-YuanbaoFilePicker $window $saveTitle
                if ($dialog) {
                    $null = Get-YuanbaoActiveFileTab $window $item.name
                    if ($plan.SaveFailureRunId -ceq $plan.RunId) {
                        Invoke-YuanbaoSaveFailure $window $dialog $plan $item $destination
                    }
                    Save-YuanbaoFileDialog $dialog $item.name $destination
                    $until = [DateTimeOffset]::UtcNow.AddSeconds(18)
                    do {
                        Start-Sleep -Milliseconds 650
                        $target = Get-WorkBuddyWorkspaceFile $plan.Workspace $item.path 512MB
                        if (-not $target.Missing) { break }
                    } while ([DateTimeOffset]::UtcNow -lt $until)
                    break
                }
                $file = Get-FreshYuanbaoDownload $item.name $sentAt
                if ($file) { break }
            } while ([DateTimeOffset]::UtcNow -lt $until)
            if (-not $target.Missing) { continue }
            if (-not $file) { throw "调用了「$($item.name)」的下载操作，但未找到新文件。" }
        }
        Copy-Item -LiteralPath $file.File -Destination "$destination.incoming"
        if ((Get-FileHash -LiteralPath "$destination.incoming").Hash.ToLowerInvariant() -cne $file.Sha256) {
            throw '下载文件在复制期间发生变化。'
        }
        [IO.File]::Move("$destination.incoming",$destination)
    }
}

function Invoke-YuanbaoSaveFailure($window,$dialog,$plan,$item,[string]$normalDestination) {
    if ($plan.Outputs.Count -ne 1 -or (-not $plan.SaveFailureProbe -and $item.name -cne 'result.txt') -or
        [IO.File]::Exists((Join-Path $PSScriptRoot 'save-failure.json'))) {
        throw '本场首次保存故障的条件不符。'
    }
    # A regular-file parent stayed open without an error receipt in this dialog.
    # Submit a filename containing a character disallowed by Windows instead.
    $invalid = "$PSScriptRoot\result|.txt"
    $started = [DateTimeOffset]::Now.ToString('o')
    $handle = $dialog.Current.NativeWindowHandle
    Save-YuanbaoFileDialog $dialog $item.name $invalid -UseDefaultButton
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(10)
    $messages = @()
    $dialogObservations = @()
    do {
        Start-Sleep -Milliseconds 300
        $front = [YuanbaoSettingsPointer]::GetForegroundWindow()
        $condition = [Windows.Automation.Condition]::TrueCondition
        $dialogs = @(if ($front -ne [IntPtr]::Zero) { [Windows.Automation.AutomationElement]::FromHandle($front) }
            [Windows.Automation.AutomationElement]::RootElement.FindAll(
                [Windows.Automation.TreeScope]::Children,$condition) | Where-Object {
                -not $_.Current.IsOffscreen -and $_.Current.ClassName -eq '#32770' -and
                $_.Current.ProcessId -eq $window.Current.ProcessId
            })
        foreach ($alert in $dialogs) {
            $nodes = @($alert.FindAll([Windows.Automation.TreeScope]::Descendants,$condition))
            $texts = @($nodes | Where-Object { $_.Current.ControlType -in
                [Windows.Automation.ControlType]::Text,[Windows.Automation.ControlType]::Pane } |
                ForEach-Object { $_.Current.Name } | Where-Object { $_ } | Select-Object -First 16)
            $dialogObservations += [pscustomobject]@{ Foreground=([IntPtr]$alert.Current.NativeWindowHandle -eq $front)
                SameSaveWindow=($alert.Current.NativeWindowHandle -eq $handle); Title=$alert.Current.Name
                Class=$alert.Current.ClassName; Texts=$texts }
            $messages = @($texts | Where-Object {
                $_ -match 'result\|\.txt|找不到|不存在|无效|不正确|cannot find|not found|invalid' })
            if ($messages.Count) { break }
        }
        if ($messages.Count) { break }
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $messages.Count) {
        Add-Type -AssemblyName System.Drawing
        $screen = [Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bitmap = [Drawing.Bitmap]::new($screen.Width,$screen.Height)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.CopyFromScreen($screen.Location,[Drawing.Point]::Empty,$screen.Size)
            $bitmap.Save((Join-Path $PSScriptRoot 'save-failure-window.png'),[Drawing.Imaging.ImageFormat]::Png)
        } finally {
            $graphics.Dispose()
            $bitmap.Dispose()
        }
    }
    $receipt = [ordered]@{ RunId=$plan.RunId; At=$started; SaveClicked=$true; SaveAction='default_button_enter'
        FaultMethod='invalid_windows_filename'; RequestedPath=$invalid
        NormalFileMissing=(-not [IO.File]::Exists($normalDestination))
        ErrorTexts=@($messages); NativeErrorObserved=($messages.Count -gt 0)
        DialogObservations=@($dialogObservations | Select-Object -Last 8)
        Dismissed=$false; SaveDialogClosed=$false }
    try {
        if (-not $receipt.NativeErrorObserved -or -not $receipt.NormalFileMissing) {
            throw '首次保存已点击，但未取得本地路径错误和目标文件缺失的证据。'
        }
        $ok = @($nodes | Where-Object {
            $_.Current.IsEnabled -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
            $_.Current.Name -match '^(确定|OK)(?:\(|$)'
        })
        if ($ok.Count -ne 1) { throw '无法确认保存错误提示框的唯一确定按钮。' }
        Invoke-YuanbaoControl $ok[0]
        $receipt.Dismissed=$true
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
        do {
            Start-Sleep -Milliseconds 250
            $open = Get-YuanbaoFilePicker $window '^(另存为|Save As)$'
        } until ($open -or [DateTimeOffset]::UtcNow -ge $deadline)
        if (-not $open -or $open.Current.NativeWindowHandle -ne $handle) { throw '未回到同一次另存为窗口。' }
        $cancel = Get-YuanbaoSettingsControl $open 'Button' {
            $_.Current.IsEnabled -and $_.Current.AutomationId -ceq '2' -and $_.Current.Name -match '^(取消|Cancel)(?:\(|$)'
        }
        Invoke-YuanbaoControl $cancel
        Start-Sleep -Milliseconds 500
        $receipt.SaveDialogClosed = -not (Get-YuanbaoFilePicker $window '^(另存为|Save As)$')
        if (-not $receipt.SaveDialogClosed) { throw '另存为窗口没有关闭。' }
    } finally {
        $result.SaveFailure=$receipt
        Save-YuanbaoRecord 'save-failure.json' $receipt
    }
    throw '首次另存为已触发人为设置的本地保存失败，等待从原对话恢复。'
}

function Test-YuanbaoSaveFailure($window,$plan) {
    Clear-YuanbaoHy4Notice $window $result
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(15)
    $expected = $plan.Expected.PSObject.Properties[$plan.Outputs[0].path].Value
    do {
        $view = Get-YuanbaoConversationView $window
        $reply = @($view.Turns | Where-Object { $_.Current.ClassName -match '__dialogWrapAi(?:\s|$)' })
        if ($reply.Count -eq 1 -and $view.StopControls -eq 0) {
            $nodes = @($reply[0].FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition))
            $matches = @($nodes | Where-Object { $_.Current.ClassName -match 'hyc-common-markdown__replace-fileLink-card' -and
                ($_.Current.Name -replace '\s','') -ceq "pending.txt$expected" })
            if ($matches.Count -eq 1) { break }
        }
        Start-Sleep -Milliseconds 450
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($matches.Count -ne 1 -or $reply.Count -ne 1 -or $view.StopControls -ne 0) {
        throw '零发题预检未在已完成的历史回复中发现唯一的合成订单样例文件卡片。'
    }
    $result.ProbeMatchedCard = 'pending.txt'
    $plan.Outputs = @($plan.Outputs[0])
    $started = [DateTimeOffset]::Now
    try { Save-YuanbaoDelivery $window $plan $started $nodes }
    catch {
        if (-not ($result.SaveFailure.NativeErrorObserved -and $result.SaveFailure.SaveDialogClosed)) { throw }
    }
    if (-not $result.SaveFailure) { throw '预检未触发真实另存为失败。' }
    $plan.SaveFailureRunId = ''
    $nodes = @($reply[0].FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition))
    Save-YuanbaoDelivery $window $plan $started $nodes
    $file = Get-WorkBuddyWorkspaceFile $plan.Workspace $plan.Outputs[0].path 512MB
    if ($file.Missing) { throw '恢复正常路径后未发现文件。' }
    if (-not $expected -or ([IO.File]::ReadAllText($file.File) -replace '[\r\n]+$','') -cne $expected) {
        throw '恢复正常路径后的文件内容与冻结题目预期不符。'
    }
    $result.SaveProbePassed=$true
    $result.SaveProbeResultSha256=$file.Sha256
}

function Read-YuanbaoReady($window,$plan,$fresh) {
    Clear-YuanbaoHy4Notice $window $result
    Assert-YuanbaoNoBlockingPrompt @(Get-YuanbaoVisibleControls $window) $result
    $settings = Assert-YuanbaoRunSettings $window
    $draft = Read-YuanbaoDraft $window $plan.RenderedPrompt
    $hash = Get-YuanbaoTextHash $draft
    if ($hash -cne $plan.RenderedPromptSha256) { throw '设置菜单关闭后，实际题面未通过哈希核对。' }
    $files = @(Get-YuanbaoAttachmentState $window $plan.Inputs)
    $before = Get-YuanbaoConversationState $window -AllowDraft
    if (-not (Test-YuanbaoBlankConversation $before) -or
        ($before.HistoryHash -and $before.HistoryHash -cne $fresh.HistoryHash)) {
        throw '发题前无法再次确认元宝仍在空白新对话，已暂停。'
    }
    $button = Get-YuanbaoSettingsControl (Get-YuanbaoComposerBar $window) 'Group' {
        $_.Current.AutomationId -ceq 'yuanbao-send-btn' -and $_.Current.IsEnabled -and
        $_.Current.ClassName -notmatch '__disabled(?:\s|$)' -and
        [Windows.Automation.InvokePattern]::Pattern -in $_.GetSupportedPatterns()
    }
    [pscustomobject]@{ Settings=$settings; Files=$files; Hash=$hash; Button=$button }
}

function Resolve-YuanbaoConversationState($observation,[switch]$AllowDraft) {
    if (-not $observation.RouteHash -or $observation.ConversationAreas -ne 1 -or
        $observation.Editors -ne 1 -or $observation.StopControls) { return 'unknown' }
    if ($observation.HumanTurns -or $observation.AssistantTurns) {
        if ($observation.HistoryHash) { return 'history' }
        return 'unknown'
    }
    if (-not $AllowDraft -and -not $observation.EmptyEditor) { return 'unknown' }
    if (-not $observation.HistoryHash) { return 'blank' }
    # A welcome page can carry a conversation ID.
    if ($observation.WelcomeCount -eq 1 -and -not $observation.Loading) { return 'blank_welcome' }
    'unknown'
}

function Test-YuanbaoBlankConversation($conversation) {
    $conversation.State -in 'blank','blank_welcome'
}

function Test-YuanbaoWelcomeTitle($area) {
    # Read the raw tree so UI Automation keeps the heading containers above the character nodes.
    $cache = [Windows.Automation.CacheRequest]::new()
    $cache.TreeScope = [Windows.Automation.TreeScope]::Subtree
    $cache.TreeFilter = [Windows.Automation.Condition]::TrueCondition
    foreach ($property in @(
        [Windows.Automation.AutomationElement]::NameProperty,
        [Windows.Automation.AutomationElement]::ClassNameProperty,
        [Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.AutomationElement]::IsOffscreenProperty
    )) { $cache.Add($property) }
    $tree = $area.GetUpdatedCache($cache)
    $headers = @($tree.CachedChildren | Where-Object {
        -not $_.Cached.IsOffscreen -and $_.Cached.ControlType.ProgrammaticName -ceq 'ControlType.Group' -and
        $_.Cached.ClassName -cmatch '(?:^|\s)index-module-scss-module__[\w-]+__header(?:\s|$)'
    })
    if ($headers.Count -ne 1) { return $false }
    $titles = @($headers[0].CachedChildren | Where-Object {
        -not $_.Cached.IsOffscreen -and $_.Cached.ControlType.ProgrammaticName -ceq 'ControlType.Group' -and
        $_.Cached.ClassName -cmatch '(?:^|\s)index-module-scss-module__[\w-]+__title(?:\s|$)'
    })
    if ($titles.Count -ne 1) { return $false }
    # The welcome heading may expose each character as a separate UI Automation text node.
    $characters = $titles[0].CachedChildren | Where-Object {
        -not $_.Cached.IsOffscreen -and $_.Cached.ControlType.ProgrammaticName -ceq 'ControlType.Text'
    } | ForEach-Object { ([string]$_.Cached.Name).Trim() }
    ($characters -join '') -cmatch '^今天能帮你做什么[？?]$'
}

function Get-YuanbaoConversationState($window,[switch]$AllowDraft) {
    $view = Get-YuanbaoConversationView $window
    Assert-YuanbaoNoBlockingPrompt $view.Nodes $result
    $human = @($view.Turns | Where-Object { $_.Current.ClassName -match 'agent-chat__list__item--human' })
    $assistantCount = $view.Turns.Count - $human.Count
    $documents = @($view.Nodes | Where-Object {
        $_.Current.ControlType.ProgrammaticName -ceq 'ControlType.Document' -and $_.Current.AutomationId -ceq 'RootWebArea'
    })
    $routeHash = $null
    $historyHash = $null
    $value = $null
    if ($documents.Count -eq 1 -and $documents[0].TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$value)) {
        $uri = $null
        if ([Uri]::TryCreate([string]$value.Current.Value,[UriKind]::Absolute,[ref]$uri) -and
            $uri.Scheme -ceq 'https' -and $uri.Host -ceq 'tencent.yuanbao' -and $uri.AbsolutePath -ceq '/chat') {
            $keys = [regex]::Matches($uri.Query.TrimStart('?'),'(^|&)conversation=([^&]*)')
            if ($keys.Count -le 1) {
                $routeHash = Get-YuanbaoTextHash ($uri.PathAndQuery + $uri.Fragment)
                if ($keys.Count -eq 1 -and $keys[0].Groups[2].Value) {
                    $historyHash = Get-YuanbaoTextHash ([Uri]::UnescapeDataString($keys[0].Groups[2].Value))
                }
            }
        }
    }
    $editors = @($view.Nodes | Where-Object {
        $_.Current.IsEnabled -and $_.Current.ControlType.ProgrammaticName -ceq 'ControlType.Group' -and
        $_.Current.ClassName -match '(?:^|\s)ql-editor(?:\s|$)' -and
        [Windows.Automation.TextPattern]::Pattern -in $_.GetSupportedPatterns()
    })
    $new = @($view.Nodes | Where-Object {
        $_.Current.IsEnabled -and $_.Current.ControlType.ProgrammaticName -ceq 'ControlType.Button' -and
        $_.Current.Name -ceq '新建对话'
    })
    $emptyEditor = $editors.Count -eq 1 -and $editors[0].Current.ClassName -match '(?:^|\s)ql-blank(?:\s|$)'
    $emptyArea = @(if ($view.Content -and -not $view.Turns.Count) { Get-YuanbaoVisibleControls $view.Content })
    $welcome = [bool]($view.Content -and -not $view.Turns.Count -and (Test-YuanbaoWelcomeTitle $view.Content))
    $areaMarkers = @($emptyArea | ForEach-Object { $_.Current.ClassName -split '\s+' } |
        Where-Object { $_ -match 'guide|welcome|empty|suggest|recommend|loading|skeleton|header|conversation' } |
        Select-Object -Unique -First 24)
    $observation = [pscustomobject]@{ State='unknown'; RouteHash=$routeHash; HistoryHash=$historyHash; ConversationAreas=$view.ConversationAreas
        HumanTurns=$human.Count; AssistantTurns=$assistantCount; StopControls=$view.StopControls
        Editors=$editors.Count; EmptyEditor=$emptyEditor; NewButtonCount=$new.Count
        WelcomeCount=[int]$welcome; AreaMarkers=$areaMarkers
        Loading=[bool]($areaMarkers -match '(?:^|__)(?:loading|skeleton)')
        NewButton=$(if ($new.Count -eq 1) { $new[0] }) }
    $observation.State = Resolve-YuanbaoConversationState $observation -AllowDraft:$AllowDraft
    $observation
}

function Wait-YuanbaoConversationState($window,[int]$Milliseconds,$prior) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $phase = if ($prior) { 'after_click' } else { 'initial' }
    $stable = 0
    $lastKey = $null
    do {
        Clear-YuanbaoHy4Notice $window $result
        $current = Get-YuanbaoConversationState $window
        $result.FreshConversationChecks += $current | Select-Object @{n='Phase';e={$phase}},
            @{n='Click';e={$result.NewConversationClicks}},
            @{n='ElapsedMs';e={$clock.ElapsedMilliseconds}},State,ConversationAreas,HumanTurns,AssistantTurns,
            StopControls,Editors,EmptyEditor,NewButtonCount,RouteHash,HistoryHash,WelcomeCount,Loading,AreaMarkers
        if ($clock.ElapsedMilliseconds -ge $Milliseconds) { break }
        $navigated = -not $prior -or $current.HistoryHash -cne $prior.HistoryHash
        $isBlank = Test-YuanbaoBlankConversation $current
        $isNavigableHistory = $current.State -eq 'history' -and $current.NewButton
        if ($navigated -and ($isBlank -or $isNavigableHistory)) {
            $key = "$($current.State):$($current.RouteHash)"
            if ($lastKey -cne $key) { $stable = 0 }
            $lastKey = $key
            $required = if (-not $prior -and $isNavigableHistory) { 2 } else { 3 }
            if (++$stable -ge $required) { return $current }
        } else {
            $stable = 0
        }
        $remaining = $Milliseconds - $clock.ElapsedMilliseconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(350,$remaining)) }
    } while ($clock.ElapsedMilliseconds -lt $Milliseconds)
    throw $(if ($prior) { '点击「新建对话」后未确认已切换到空白页或可继续导航的历史会话，未发送题面。' }
        else { '3 秒内未能确认空白对话，或未找到可新建对话的历史页面，未发送题面。' })
}

function Open-YuanbaoFreshConversation($window) {
    Clear-YuanbaoHy4Notice $window $result
    Assert-YuanbaoNoBlockingPrompt @(Get-YuanbaoVisibleControls $window) $result
    $null = Get-YuanbaoComposerBar $window
    $result.FreshConversationChecks = @()
    $result.NewConversationClicks = 0
    $navigation = [Diagnostics.Stopwatch]::StartNew()
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $current = Wait-YuanbaoConversationState $window 3000
    while ($true) {
        if ($current.HistoryHash -and -not $visited.Add($current.HistoryHash)) {
            throw '点击「新建对话」后回到了本场已访问的会话，未发送题面。'
        }
        if (Test-YuanbaoBlankConversation $current) { return $current }
        if ($navigation.ElapsedMilliseconds -ge 90000) {
            throw '寻找元宝空白新对话达到 90 秒，未发送题面。'
        }
        Click-YuanbaoControl $window $current.NewButton
        $result.NewConversationClicks++
        $remaining = [Math]::Min(9000,(90000 - $navigation.ElapsedMilliseconds))
        $current = Wait-YuanbaoConversationState $window $remaining $current
    }
}

function Complete-YuanbaoTurn($window,$plan,[DateTimeOffset]$sentAt) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds([int]$plan.TurnSeconds)
    $stable = 0
    do {
        $turn = Get-YuanbaoTurn $window $plan
        $record = $turn | Select-Object At,ExactConversationPrompt,HumanTurns,AssistantTurns,CompletionText,Feedback,StopControls
        $result.Observations += $record
        $result.LastReplyHints = $turn.Hints
        if ($turn.ExactConversationPrompt -gt 1) { throw '元宝对话出现了多条匹配本场题面的消息。' }
        if ($turn.ExactConversationPrompt -eq 1 -and -not $result.Accepted) {
            $result.Accepted = $true
            $record | Add-Member NoteProperty RunId $plan.RunId
            Save-YuanbaoRecord 'first-accepted.json' $record
        }
        if ($turn.ExactConversationPrompt -eq 1 -and $turn.StopControls -eq 0 -and
            ($turn.CompletionText.Count -gt 0 -or $turn.Feedback.Count -ge 2)) {
            if (++$stable -ge 3) {
                $result.TerminalObserved=$true
                $result.TerminalCriterion='同一对话中的精确题面与结束回复或反馈连续三次可见，且无停止控件。'
                break
            }
        } else { $stable = 0 }
        Start-Sleep -Seconds 2
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $result.TerminalObserved) {
        $result.ObservationLimitAt=[DateTimeOffset]::Now.ToString('o')
        throw '元宝本轮未取得可核对的界面终态。'
    }
    Save-YuanbaoDelivery $window $plan $sentAt
    $result.DeliveryChecked=$true
}

try {
    if ($Resume) {
        $result.PreparationStage='resume_original'
        $window = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$plan.WindowHandle)
        $exe = Join-Path $env:ProgramFiles 'Tencent\Yuanbao\yuanbao.exe'
        if ($window.Current.ClassName -cne 'Tauri Window' -or $window.Current.ProcessId -ne $plan.ProcessId -or
            (Get-Process -Id $plan.ProcessId -ErrorAction Stop).Path -ine $exe) {
            throw '原场元宝窗口已变化。'
        }
        Clear-YuanbaoHy4Notice $window $result
        Complete-YuanbaoTurn $window $plan ([DateTimeOffset]::Parse($plan.SubmittedAt))
        return
    }
    $result.PreparationStage = 'launch'
    $window = Open-YuanbaoDesk
    $result.WindowHandle = $window.Current.NativeWindowHandle
    $result.ProcessId = $window.Current.ProcessId
    if ($plan.SaveFailureProbe) {
        $result.PreparationStage = 'save_failure_probe'
        Test-YuanbaoSaveFailure $window $plan
        return
    }
    $result.PreparationStage = 'fresh_conversation'
    $fresh = Open-YuanbaoFreshConversation $window
    $result.PreparationStage = 'settings'
    Clear-YuanbaoHy4Notice $window $result
    $settings = Assert-YuanbaoRunSettings $window
    $result.Model = $settings.Model
    $result.ThinkingMode = $settings.ThinkingMode
    $result.PreparationStage = 'attach'
    foreach ($sample in $plan.Inputs) {
        $source = Get-WorkBuddyWorkspaceFile $plan.Workspace $sample.path 512MB
        if ($source.Missing -or $source.Sha256 -cne $sample.sha256) { throw '元宝附件未通过冻结文件核对。' }
        Add-YuanbaoAttachment $window $source.File
    }
    $result.PreparationStage = 'draft'
    Set-YuanbaoDraft $window $plan.RenderedPrompt
    $state = Read-YuanbaoReady $window $plan $fresh
    foreach ($output in $plan.Outputs) {
        if ([IO.File]::Exists((Join-Path (Join-Path $env:USERPROFILE 'Downloads') $output.name)) -or
            -not (Get-WorkBuddyWorkspaceFile $plan.Workspace $output.path 512MB).Missing) {
            throw '发送前已存在题包声明的交付文件。'
        }
    }
    $binding = [ordered]@{
        RunId=$plan.RunId; VmId=$plan.VmId; CheckpointId=$plan.CheckpointId; Workspace=$plan.Workspace
        OriginalPromptSha256=$plan.OriginalPromptSha256; RenderedPromptSha256=$state.Hash
        Inputs=$state.Files; Outputs=$plan.Outputs; Model=$state.Settings.Model; ThinkingMode=$state.Settings.ThinkingMode
        SettingsVerifiedAt=$state.Settings.VerifiedAt; SingleFreshConversation=$true; SendEnabled=$true
        WindowHandle=$result.WindowHandle; ProcessId=$result.ProcessId
    }
    Save-YuanbaoRecord 'dispatch-ready.json' $binding
    $result.PreparationStage = 'ready'
    if ($plan.Probe) { return }

    $releaseFile = Join-Path $PSScriptRoot 'dispatch-release.json'
    $until = [DateTimeOffset]::UtcNow.AddSeconds(52)
    while (-not [IO.File]::Exists($releaseFile) -and [DateTimeOffset]::UtcNow -lt $until) { Start-Sleep -Milliseconds 400 }
    if (-not [IO.File]::Exists($releaseFile)) { throw '没有收到本场一次性发送许可。' }
    $release = [IO.File]::ReadAllText($releaseFile) | ConvertFrom-Json
    foreach ($key in $binding.Keys) {
        if ((ConvertTo-Json -InputObject $release.$key -Compress -Depth 7) -cne
            (ConvertTo-Json -InputObject $binding[$key] -Compress -Depth 7)) { throw "发送许可与原现场不一致 $key" }
    }
    $live = Read-YuanbaoReady $window $plan $fresh
    if ($release.PermitId -cnotmatch '^[a-f0-9]{32}$' -or [DateTimeOffset]::Parse($release.ExpiresAt) -le [DateTimeOffset]::UtcNow -or
        $live.Hash -cne $binding.RenderedPromptSha256 -or $live.Settings.Model -cne $binding.Model -or
        $live.Settings.ThinkingMode -cne $binding.ThinkingMode) { throw '发送前模型、模式或题面核对失败。' }
    $sentAt = [DateTimeOffset]::Now
    $dispatch = [ordered]@{ RunId=$plan.RunId; PermitId=$release.PermitId; Workspace=$plan.Workspace
        OriginalPromptSha256=$plan.OriginalPromptSha256; RenderedPromptSha256=$live.Hash; At=$sentAt.ToString('o')
        Model=$live.Settings.Model; ThinkingMode=$live.Settings.ThinkingMode; SettingsVerifiedAt=$live.Settings.VerifiedAt }
    Save-YuanbaoRecord 'dispatch-attempted.json' $dispatch
    Invoke-YuanbaoControl $live.Button
    $result.ProductSubmissions = 1
    $dispatch.InvokedAt = [DateTimeOffset]::Now.ToString('o')
    Save-YuanbaoRecord 'dispatch-invoked.json' $dispatch

    Complete-YuanbaoTurn $window $plan $sentAt
} catch {
    $result.Error=$_.Exception.Message
    $result.ErrorLine=$_.InvocationInfo.ScriptLineNumber
    $result.ErrorScript=Split-Path -Leaf $_.InvocationInfo.ScriptName
} finally {
    $result.FinishedAt=[DateTimeOffset]::Now.ToString('o')
    Save-YuanbaoRecord 'desktop-result.json' $result
}
