# The host starts this script in the automatically signed-in test user's desktop.
Add-Type -AssemblyName System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DoubaoPointer {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
}
'@

function Get-DoubaoWindow {
    $install = Join-Path $env:LOCALAPPDATA 'DoubaoWork\Application'
    $launcher = Join-Path $install 'DoubaoWork.exe'
    if (-not [IO.File]::Exists($launcher)) { throw '豆包工作启动器不存在。' }
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $exe = Join-Path $install 'app\DoubaoWork.exe'
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
    $launchCount = 0
    $lastLaunch = [DateTimeOffset]::MinValue
    do {
        $product = @(Get-Process -Name DoubaoWork -ErrorAction SilentlyContinue | Where-Object {
            $_.Path -ieq $exe -and $_.SessionId -eq $sessionId
        })
        $windows = @([Windows.Automation.AutomationElement]::RootElement.FindAll(
            [Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) | Where-Object {
            $_.Current.ProcessId -in $product.Id -and $_.Current.Name -ceq '豆包工作' -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Window -and -not $_.Current.IsOffscreen
        })
        if ($windows.Count -gt 1) { throw '发现多个豆包工作窗口。' }
        if ($windows.Count -eq 1) {
            $newTask = @(Get-Controls $windows[0] | Where-Object {
                $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
                $_.Current.Name -match '^新工作任务(?: Ctrl N)?$'
            })
            if ($newTask.Count -eq 1) { return $windows[0] }
        } elseif ($launchCount -lt 2 -and ([DateTimeOffset]::UtcNow - $lastLaunch).TotalSeconds -ge 12) {
            Start-Process -FilePath $launcher -WorkingDirectory $install
            $launchCount++
            $lastLaunch = [DateTimeOffset]::UtcNow
        }
        Start-Sleep -Milliseconds 750
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw '豆包工作未进入有「新工作任务」入口的界面，请核对登录状态。'
}

function Get-OneDoubaoControl($controls,[string]$Name,[string]$Type) {
    $found = @($controls | Where-Object {
        $_.Current.IsEnabled -and $_.Current.Name -match $Name -and $_.Current.ControlType.ProgrammaticName -eq "ControlType.$Type"
    })
    if ($found.Count -ne 1) { throw "找不到唯一的豆包界面控件 $Name（找到 $($found.Count) 个）。" }
    $found[0]
}

function Invoke-DoubaoControl($control) {
    $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Get-DoubaoModelState($controls) {
    $pattern = '^(?<Model>豆包 [0-9].+?)\s+(?<Reasoning>自动|低|中|高)$'
    $button = Get-OneDoubaoControl $controls $pattern 'Button'
    $label = [string]$button.Current.Name
    $match = [regex]::Match($label,$pattern)
    [pscustomobject]@{ Button=$button; Label=$label; Model=$match.Groups['Model'].Value;
        Reasoning=$match.Groups['Reasoning'].Value }
}

function Set-DoubaoReasoning($window,[ValidateSet('自动','低','中','高')][string]$target) {
    $before = Get-DoubaoModelState @(Get-Controls $window)
    if ($before.Reasoning -ceq $target) { return $before }

    $handle = Set-DoubaoForeground $window
    Invoke-DoubaoControl $before.Button
    $menuEntries = '^推理强度\s+(?:自动|低|中|高)$'
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
    do {
        $entry = @(Get-Controls $window | Where-Object { $_.Current.IsEnabled -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::MenuItem -and $_.Current.Name -match $menuEntries })
        if ($entry.Count -eq 1) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($entry.Count -ne 1) { throw '模型菜单里未找到唯一的「推理强度」子菜单。' }
    $submenu = $entry[0].GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($submenu.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) {
        $submenu.Expand()
    }

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
    do {
        $menus = @(Get-Controls $window | Where-Object { $_.Current.Name -match $menuEntries -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Menu })
        if ($menus.Count -eq 1) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($menus.Count -ne 1) { throw '未能展开「推理强度」子菜单。' }
    $option = Get-OneDoubaoControl @(Get-Controls $menus[0]) ('^' + [regex]::Escape($target) + '$') 'MenuItem'
    Invoke-DoubaoControl $option

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
    do {
        Start-Sleep -Milliseconds 250
        $controls = @(Get-Controls $window)
        $triggers = @($controls | Where-Object { $_.Current.Name -match $menuEntries -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::MenuItem })
        if ($triggers.Count -eq 1 -and [DoubaoPointer]::GetForegroundWindow() -eq $handle) {
            [Windows.Forms.SendKeys]::SendWait('{ESC}')
            continue
        }
        try { $after = Get-DoubaoModelState $controls } catch { continue }
        if ($after.Model -cne $before.Model) { throw '切换推理强度后，豆包模型发生变化。' }
        if ($after.Reasoning -ceq $target) { return $after }
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw "模型按钮未读回推理强度「$target」。"
}

function Set-DoubaoForeground($window) {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [DoubaoPointer]::SetForegroundWindow($handle) | Out-Null
    if ([DoubaoPointer]::GetForegroundWindow() -ne $handle) { throw '豆包工作窗口未在前台。' }
    $handle
}

function Test-DoubaoEditorFocus($editor) {
    $focus = [Windows.Automation.AutomationElement]::FocusedElement
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    $expected = $editor.Current
    while ($focus) {
        $current = $focus.Current
        if ($focus.Equals($editor) -or ($current.ClassName -match '(?:^|\s)ProseMirror(?:\s|$)' -and
            $current.ProcessId -eq $expected.ProcessId -and $current.BoundingRectangle -eq $expected.BoundingRectangle)) {
            return $true
        }
        $focus = $walker.GetParent($focus)
    }
    return $false
}

function Click-DoubaoControl($window,$control,$points) {
    $null = Set-DoubaoForeground $window
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    $point = $null
    $expected = $control.Current
    foreach ($candidate in $points) {
        $hit = [Windows.Automation.AutomationElement]::FromPoint($candidate)
        while ($hit -and -not $hit.Equals($window)) {
            $target = $hit.Current
            if ($hit.Equals($control) -or ($target.Name -ceq $expected.Name -and
                $target.ProcessId -eq $expected.ProcessId -and $target.ControlType -eq $expected.ControlType -and
                $target.BoundingRectangle -eq $expected.BoundingRectangle -and $target.IsEnabled)) {
                $point = $candidate
                break
            }
            $hit = $walker.GetParent($hit)
        }
        if ($point) { break }
    }
    if (-not $point) { throw "无法确认「$($expected.Name)」在豆包工作窗口中的鼠标位置。" }
    $saved = [Windows.Forms.Cursor]::Position
    try {
        if (-not [DoubaoPointer]::SetCursorPos([int]$point.X,[int]$point.Y)) { throw '无法定位项目入口。' }
        [DoubaoPointer]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
        [DoubaoPointer]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
        Start-Sleep -Milliseconds 320
    } finally { [Windows.Forms.Cursor]::Position = $saved }
}

function Set-DoubaoProject($window,$plan,$result) {
    $result.PreparationStage = 'new_task'
    $newTask = Get-OneDoubaoControl @(Get-Controls $window) '^新工作任务(?: Ctrl N)?$' 'Button'
    Invoke-DoubaoControl $newTask
    Start-Sleep -Milliseconds 800
    $controls = @(Get-Controls $window)
    $null = Get-OneDoubaoControl $controls '^本地电脑$' 'Button'
    $project = Get-OneDoubaoControl $controls '^项目$' 'Button'
    $bounds = $project.Current.BoundingRectangle
    $point = [Windows.Point]::new($bounds.X + $bounds.Width / 2, $bounds.Y + $bounds.Height / 2)
    $result.PreparationStage = 'open_project_menu'
    Click-DoubaoControl $window $project @($point)
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(8)
    $action = $null
    $expected = '^通过本地文件夹创建项目$'
    do {
        $action = @(Get-Controls $window | Where-Object {
            $_.Current.Name -match $expected -and $_.Current.IsEnabled -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem
        })
        if ($action.Count -eq 1) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($action.Count -ne 1) { throw '项目菜单未出现唯一的本地文件夹入口。' }
    $result.PreparationStage = 'select_local_folder_action'
    $itemBounds = $action[0].Current.BoundingRectangle
    $candidates = @(
        [Windows.Point]::new($bounds.X - 90,$bounds.Y - 80),
        [Windows.Point]::new($itemBounds.X + 70,$itemBounds.Y + $itemBounds.Height / 2),
        [Windows.Point]::new($itemBounds.X + 35,$itemBounds.Y + $itemBounds.Height / 2)
    ) | Where-Object { $itemBounds.Contains($_) }
    Click-DoubaoControl $window $action[0] @($candidates)

    $result.PreparationStage = 'folder_picker'
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(12)
    do {
        $native = @(Get-Controls $window | Where-Object { $_.Current.ClassName -ceq '#32770' -and
            $_.Current.Name -in '选择文件夹','Select Folder' -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Window })
        if ($native.Count -eq 1) { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($native.Count -ne 1) { throw '未找到豆包工作窗口下唯一的系统文件夹选择器。' }
    $picker = @(Get-Controls $native[0])
    $field = @($picker | Where-Object { $_.Current.IsEnabled -and $_.Current.ClassName -ceq 'Edit' -and
        $_.Current.AutomationId -ceq '1152' -and $_.Current.Name -match '^(?:文件夹|Folder)\s*[:：]?$' })
    $select = @($picker | Where-Object { $_.Current.IsEnabled -and $_.Current.AutomationId -ceq '1' -and
        $_.Current.Name -in '选择文件夹','Select Folder' -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button })
    if ($field.Count -ne 1 -or $select.Count -ne 1) { throw '系统选择器的文件夹路径框或确认按钮无法核对。' }
    $value = $field[0].GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $value.SetValue($plan.Workspace)
    if ($value.Current.Value -cne $plan.Workspace) { throw '系统路径框读回不一致。' }
    $result.FolderReadback = $value.Current.Value
    Invoke-DoubaoControl $select[0]

    $result.PreparationStage = 'create_project'
    $label = Split-Path -Leaf $plan.Workspace
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(10)
    do {
        $modal = @(Get-Controls $window | Where-Object { $_.Current.Name -ceq '创建项目' -and
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Window })
        if ($modal.Count -eq 1) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($modal.Count -ne 1) { throw '豆包未显示唯一的创建项目对话框。' }
    $projectControls = @(Get-Controls $modal[0])
    $null = Get-OneDoubaoControl $projectControls ('^' + [regex]::Escape($label) + '$') 'Text'
    $name = Get-OneDoubaoControl $projectControls '^项目名称$' 'Edit'
    if ($name.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value -cne $label) {
        throw '项目名称和已核对的本地目录不一致。'
    }
    Invoke-DoubaoControl (Get-OneDoubaoControl $projectControls '^创建$' 'Button')
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(12)
    do {
        $controls = @(Get-Controls $window)
        $projectChip = @(Get-DoubaoProjectChip $controls $label)
        $editor = @(Get-DoubaoComposer $controls)
        if ($projectChip.Count -eq 1 -and $editor.Count -eq 1) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($projectChip.Count -ne 1 -or $editor.Count -ne 1) { throw '创建项目后未看到唯一的工作区及编辑框。' }
    $null = Get-OneDoubaoControl $controls '^本地电脑$' 'Button'
    $result.ProjectVerified = $true

    $result.PreparationStage = 'draft'
    $handle = Set-DoubaoForeground $window
    $editor[0].SetFocus()
    Start-Sleep -Milliseconds 350
    if (-not (Test-DoubaoEditorFocus $editor[0])) {
        $editorBounds = $editor[0].Current.BoundingRectangle
        $editorPoint = [Windows.Point]::new($editorBounds.X + 16,$editorBounds.Top + $editorBounds.Height / 2)
        Click-DoubaoControl $window $editor[0] @($editorPoint)
    }
    if (-not (Test-DoubaoEditorFocus $editor[0])) {
        throw '豆包的空白编辑框未取得焦点。'
    }
    $text = $editor[0].GetCurrentPattern([Windows.Automation.TextPattern]::Pattern)
    $initial = [string]$text.DocumentRange.GetText(-1)
    if (-not [string]::IsNullOrWhiteSpace($initial) -and $initial -notmatch '^发消息或创建任务') {
        throw '豆包的任务编辑框不是空白。'
    }
    $saved = [Windows.Forms.Clipboard]::GetDataObject()
    try {
        [Windows.Forms.Clipboard]::SetText([string]$plan.Prompt)
        if ([DoubaoPointer]::GetForegroundWindow() -ne $handle -or -not (Test-DoubaoEditorFocus $editor[0])) {
            throw '豆包的任务编辑框在粘贴前失去焦点。'
        }
        [Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 650
    } finally {
        if ($saved) { [Windows.Forms.Clipboard]::SetDataObject($saved,$true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
}
