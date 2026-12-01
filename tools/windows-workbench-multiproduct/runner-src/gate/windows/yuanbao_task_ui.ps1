function Open-YuanbaoDesk {
    $exe = Join-Path $env:ProgramFiles 'Tencent\Yuanbao\yuanbao.exe'
    if (-not [IO.File]::Exists($exe)) { throw '虚拟机没有安装已登记的元宝客户端。' }
    $desktopId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $until = [DateTimeOffset]::UtcNow.AddSeconds(45)
    $launched = $false
    do {
        $processes = @(Get-Process -Name Yuanbao -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq $exe -and $_.SessionId -eq $desktopId })
        $main = @([Windows.Automation.AutomationElement]::RootElement.FindAll(
            [Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) | Where-Object {
            $_.Current.ClassName -ceq 'Tauri Window' -and $_.Current.ProcessId -in $processes.Id -and
            -not $_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Width -ge 650
        })
        if ($main.Count -gt 1) { throw '出现多个元宝主窗口。' }
        if ($main.Count -eq 1) { return $main[0] }
        if (-not $launched) {
            Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe)
            $launched = $true
        }
        Start-Sleep -Milliseconds 750
    } while ([DateTimeOffset]::UtcNow -lt $until)
    throw '元宝主窗口未出现。'
}

function Get-YuanbaoComposerBar($window) {
    Get-YuanbaoSettingsControl $window 'Group' { $_.Current.ClassName -match '(?:^|\s)app-search-bar(?:\s|$)' }
}

function Get-YuanbaoEditor($window) {
    Get-YuanbaoSettingsControl (Get-YuanbaoComposerBar $window) 'Group' {
        $_.Current.IsEnabled -and $_.Current.ClassName -match '(?:^|\s)ql-editor(?:\s|$)' -and
        [Windows.Automation.TextPattern]::Pattern -in $_.GetSupportedPatterns()
    }
}

function Set-YuanbaoForeground($window) {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [YuanbaoSettingsPointer]::SetForegroundWindow($handle) | Out-Null
    if ([YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle) { throw '元宝窗口不在前台。' }
    $handle
}

function Invoke-YuanbaoControl($element) {
    $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Click-YuanbaoControl($window,$control) {
    $handle = Set-YuanbaoForeground $window
    $bounds = $control.Current.BoundingRectangle
    $point = [Windows.Point]::new($bounds.X + $bounds.Width / 2,$bounds.Y + $bounds.Height / 2)
    if ($bounds.IsEmpty -or -not $window.Current.BoundingRectangle.Contains($point)) {
        throw '元宝控件不在已核对的窗口内。'
    }
    $hit = [Windows.Automation.AutomationElement]::FromPoint($point)
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    while ($hit -and -not [Windows.Automation.Automation]::Compare($hit,$control)) { $hit = $walker.GetParent($hit) }
    if (-not $hit -or [YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle -or
        -not [YuanbaoSettingsPointer]::SetCursorPos([int]$point.X,[int]$point.Y)) {
        throw '无法核对当前元宝控件的点击位置。'
    }
    [YuanbaoSettingsPointer]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [YuanbaoSettingsPointer]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
}

function Get-YuanbaoHy4Notice($window) {
    $acknowledgment = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::NameProperty,'我知道了')
    $buttons = @($window.FindAll([Windows.Automation.TreeScope]::Descendants,$acknowledgment) | Where-Object {
        -not $_.Current.IsOffscreen -and $_.Current.ControlType.ProgrammaticName -in 'ControlType.Button','ControlType.Group'
    })
    $bounds = $window.Current.BoundingRectangle
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    $matches = @(foreach ($button in $buttons) {
        $container = $walker.GetParent($button)
        for ($depth=0; $container -and $depth -lt 7; $depth++) {
            $rect = $container.Current.BoundingRectangle
            if (-not $rect.IsEmpty -and $bounds.Contains($rect) -and
                $rect.Width -lt $bounds.Width * 0.85 -and $rect.Height -lt $bounds.Height * 0.95) {
                $labels = @(Get-YuanbaoVisibleControls $container | Where-Object {
                    $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text
                } | ForEach-Object { $_.Current.Name -replace '\s','' })
                if ('Hy4现已支持快速回答与深度思考' -cin $labels -and
                    '从日常问答到复杂任务，提供全面的智能支持。' -cin $labels) {
                    $button
                    break
                }
            }
            $container = $walker.GetParent($container)
        }
    })
    if ($matches.Count -gt 1) { throw '无法唯一核对元宝的 Hy4 功能介绍弹窗。' }
    if ($matches.Count -eq 1) { $matches[0] }
}

function Clear-YuanbaoHy4Notice($window,$record) {
    $notice = Get-YuanbaoHy4Notice $window
    if (-not $notice) { return }
    if ($record.Hy4Announcement -or -not $notice.Current.IsEnabled) {
        throw '元宝的 Hy4 功能介绍弹窗仍挡住界面，等待人工关闭。'
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $record.Hy4Announcement = [ordered]@{
        Title='Hy4现已支持快速回答与深度思考'; Button='我知道了'
        DetectedAt=[DateTimeOffset]::Now.ToString('o'); Dismissed=$false
    }
    Click-YuanbaoControl $window $notice
    do {
        if (-not (Get-YuanbaoHy4Notice $window)) {
            $record.Hy4Announcement.Dismissed=$true
            $record.Hy4Announcement.ElapsedMs=$clock.ElapsedMilliseconds
            return
        }
        Start-Sleep -Milliseconds 200
    } while ($clock.Elapsed.TotalSeconds -lt 3)
    throw '点击「我知道了」后未确认元宝的 Hy4 功能介绍弹窗已关闭。'
}

function Assert-YuanbaoNoBlockingPrompt($nodes,$record) {
    $dialogs = @($nodes | Where-Object {
        $current = $_.Current
        $current.LocalizedControlType -in '对话框','dialog' -or
        ($current.ControlType -eq [Windows.Automation.ControlType]::Window -and $current.ClassName -ceq '#32770') -or
        $current.ClassName -match '(?:^|\s)(?:t-dialog|ant-modal)(?:\s|$)'
    } | Select-Object -First 4)
    if (-not $dialogs.Count) { return }
    $record.BlockingPrompts = @(foreach ($dialog in $dialogs) {
        [pscustomobject]@{
            Name=$dialog.Current.Name; Class=$dialog.Current.ClassName
            Buttons=@(Get-YuanbaoVisibleControls $dialog | Where-Object {
                $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and $_.Current.Name
            } | ForEach-Object { $_.Current.Name } | Select-Object -Unique -First 12)
        }
    })
    throw '元宝有待人工处理的弹窗，已记录弹窗控件并暂停。'
}

function Normalize-YuanbaoText([string]$text) {
    $text.Replace([string][char]13 + [char]10,[string][char]10)
}

function Get-YuanbaoTextHash([string]$text) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function Read-YuanbaoDraft($window,[string]$expected) {
    $editor = Get-YuanbaoEditor $window
    $raw = [string]$editor.GetCurrentPattern([Windows.Automation.TextPattern]::Pattern).DocumentRange.GetText(-1)
    $normalized = Normalize-YuanbaoText $raw
    $target = Normalize-YuanbaoText $expected
    if ($normalized -ceq ($target + [char]10)) { return $target }
    $normalized
}

function Set-YuanbaoDraft($window,[string]$prompt) {
    $editor = Get-YuanbaoEditor $window
    $before = Read-YuanbaoDraft $window ''
    if (-not [string]::IsNullOrWhiteSpace($before) -and $before.Trim() -cne '输入问题或任务') { throw '新对话的编辑框不是空白。' }
    $handle = Set-YuanbaoForeground $window
    $editor.SetFocus()
    Start-Sleep -Milliseconds 300
    $focus = [Windows.Automation.AutomationElement]::FocusedElement
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    while ($focus -and -not $focus.Equals($editor)) {
        if ($focus.Current.ClassName -match '(?:^|\s)ql-editor(?:\s|$)' -and
            $focus.Current.BoundingRectangle -eq $editor.Current.BoundingRectangle -and $focus.Current.ProcessId -eq $editor.Current.ProcessId) { break }
        $focus = $walker.GetParent($focus)
    }
    if (-not $focus -or [YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle) { throw '元宝编辑框未取得焦点。' }
    $saved = [Windows.Forms.Clipboard]::GetDataObject()
    try {
        [Windows.Forms.Clipboard]::SetText($prompt)
        [Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 550
    } finally {
        if ($saved) { [Windows.Forms.Clipboard]::SetDataObject($saved,$true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
    if ((Read-YuanbaoDraft $window $prompt) -cne (Normalize-YuanbaoText $prompt)) { throw '元宝题面读回不一致。' }
}

function Get-YuanbaoFilePicker($window,[string]$title = '^(打开|Open|选择文件)$') {
    $inside = @(Get-YuanbaoVisibleControls $window | Where-Object {
        $_.Current.ClassName -ceq '#32770' -and $_.Current.Name -match $title -and
        $_.Current.ProcessId -eq $window.Current.ProcessId
    })
    if ($inside.Count -eq 1) { return $inside[0] }
    $foreground = [YuanbaoSettingsPointer]::GetForegroundWindow()
    if ($foreground -eq [IntPtr]::Zero -or $foreground -eq [IntPtr]$window.Current.NativeWindowHandle) { return }
    $element = [Windows.Automation.AutomationElement]::FromHandle($foreground)
    if ($element.Current.ClassName -ceq '#32770' -and $element.Current.Name -match $title -and
        $element.Current.ProcessId -eq $window.Current.ProcessId) { $element }
}

function Save-YuanbaoFileDialog($dialog,[string]$name,[string]$destination,[switch]$UseDefaultButton) {
    $dialogHandle = [IntPtr]$dialog.Current.NativeWindowHandle
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(15)
    do {
        $dialog = [Windows.Automation.AutomationElement]::FromHandle($dialogHandle)
        $controls = @(Get-YuanbaoVisibleControls $dialog)
        $fields = @($controls | Where-Object {
            $_.Current.IsEnabled -and $_.Current.ClassName -ceq 'Edit' -and (
                ($_.Current.AutomationId -ceq '1001' -and
                    [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($_).Current.AutomationId -ceq 'FileNameControlHost') -or
                ($_.Current.AutomationId -in '1148','1152' -and $_.Current.Name -match '^(文件名|File name)'))
        })
        $buttons = @($controls | Where-Object {
            $_.Current.IsEnabled -and $_.Current.AutomationId -ceq '1' -and $_.Current.ClassName -ceq 'Button' -and
            $_.Current.Name -match '^(保存|Save)(?:\(|$)'
        })
        if ($fields.Count -eq 1 -and $buttons.Count -eq 1) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($fields.Count -ne 1 -or $buttons.Count -ne 1) {
        throw "另存为窗口未出现可唯一核对的文件名输入框或保存按钮。输入框 $($fields.Count)，按钮 $($buttons.Count)。"
    }
    $edit = $fields[0]
    $save = $buttons[0]
    $value = $null
    $hasValue = $edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$value)
    $initial = if ($hasValue) { $value.Current.Value } else { $edit.Current.Name }
    if ($initial -cnotin @($name,[IO.Path]::GetFileNameWithoutExtension($name),$destination)) {
        throw "另存为窗口的默认文件名和本场产物不一致：$initial。"
    }
    $handle = Set-YuanbaoForeground $dialog
    if (-not [Windows.Automation.Automation]::Compare([Windows.Automation.AutomationElement]::FocusedElement,$edit)) {
        Click-YuanbaoControl $dialog $edit
    }
    if ([YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle -or
        -not [Windows.Automation.Automation]::Compare([Windows.Automation.AutomationElement]::FocusedElement,$edit)) {
        throw '另存为窗口的文件名输入框没有取得焦点。'
    }
    $saved = [Windows.Forms.Clipboard]::GetDataObject()
    try {
        [Windows.Forms.Clipboard]::SetText($destination)
        [Windows.Forms.SendKeys]::SendWait('^a')
        [Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 350
        $liveName = if ($hasValue) { $value.Current.Value } else {
            [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$edit.Current.NativeWindowHandle).Current.Name
        }
        if ($liveName -cne $destination -or [YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle) {
            throw '另存为窗口未读回本场产物的完整路径。'
        }
    } finally {
        if ($saved) { [Windows.Forms.Clipboard]::SetDataObject($saved,$true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
    if ($UseDefaultButton) {
        if ([YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle -or
            -not [Windows.Automation.Automation]::Compare([Windows.Automation.AutomationElement]::FocusedElement,$edit)) {
            throw '保存路径已读回，但文件名输入框不在前台焦点。'
        }
        [Windows.Forms.SendKeys]::SendWait('{ENTER}')
    } else {
        Click-YuanbaoControl $dialog $save
    }
}

function Add-YuanbaoAttachment($window,[string]$filePath) {
    $null = Set-YuanbaoForeground $window
    $plus = Get-YuanbaoSettingsControl (Get-YuanbaoComposerBar $window) 'Button' {
        $_.Current.IsEnabled -and $_.Current.Name -ceq '添加'
    }
    $expand = $plus.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) { $expand.Expand() }
    $local = Get-YuanbaoSettingsControl $window 'MenuItem' { $_.Current.IsEnabled -and $_.Current.Name -ceq '本地文件' }
    Invoke-YuanbaoControl $local
    $until = [DateTimeOffset]::UtcNow.AddSeconds(10)
    do {
        $dialog = Get-YuanbaoFilePicker $window
        if ($dialog) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $until)
    if (-not $dialog) { throw '元宝未打开可以核对归属的本地文件选择器。' }
    $field = Get-YuanbaoSettingsControl $dialog 'Edit' {
        $_.Current.ClassName -ceq 'Edit' -and $_.Current.Name -match '^(?:文件名|File name)' -and
        $_.Current.AutomationId -in '1148','1152'
    }
    $open = Get-YuanbaoSettingsControl $dialog 'Button' {
        $_.Current.IsEnabled -and $_.Current.AutomationId -ceq '1' -and $_.Current.Name -match '^(打开|Open)(?:\(|$)'
    }
    $value = $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $value.SetValue($filePath)
    if ($value.Current.Value -cne $filePath) { throw '本地文件选择器没有读回确切的附件路径。' }
    Invoke-YuanbaoControl $open
    $until = [DateTimeOffset]::UtcNow.AddSeconds(8)
    do {
        Start-Sleep -Milliseconds 350
        if (-not (Get-YuanbaoFilePicker $window)) { return }
    } while ([DateTimeOffset]::UtcNow -lt $until)
    throw '选择附件后本地文件选择器仍未关闭。'
}

function Get-YuanbaoAttachmentState($window,$inputs) {
    $bar = Get-YuanbaoComposerBar $window
    $rect = $bar.Current.BoundingRectangle
    $cards = @(Get-YuanbaoVisibleControls $window | Where-Object {
        $bounds = $_.Current.BoundingRectangle
        -not $bounds.IsEmpty -and $bounds.Top -ge ($rect.Top-105) -and $bounds.Bottom -le $rect.Bottom -and
        $bounds.Left -ge $rect.Left -and $bounds.Right -le $rect.Right -and
        $_.Current.ClassName -match '__inputFileListItem(?:\s|$)'
    })
    if ($cards.Count -ne $inputs.Count) {
        throw "元宝附件卡片数量不符，应有 $($inputs.Count) 张，实际 $($cards.Count) 张。"
    }
    foreach ($item in $inputs) {
        $filename = [string]$item.name
        $stem = [IO.Path]::GetFileNameWithoutExtension($filename)
        $file = @(foreach ($card in $cards) {
            $labels = @(Get-YuanbaoVisibleControls $card | Where-Object {
                $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and
                ($_.Current.Name -ceq $filename -or $_.Current.Name -ceq $stem)
            })
            if ($labels.Count) { $card }
        })
        if ($file.Count -ne 1) {
            throw "无法在元宝编辑区确认唯一附件「$filename」。"
        }
        [ordered]@{ path=$item.path; name=$filename; sha256=$item.sha256 }
    }
}
