# Read the independently selected model and thinking mode before a Yuanbao send.
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class YuanbaoSettingsPointer {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr handle);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int x, int y, uint data, UIntPtr extra);
}
'@

function Get-YuanbaoVisibleControls($element) {
    $element.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition) |
        Where-Object { -not $_.Current.IsOffscreen }
}

function Get-YuanbaoSettingsControl($area,[string]$type,[scriptblock]$predicate) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(6)
    do {
        $nodes = @(Get-YuanbaoVisibleControls $area | Where-Object {
            $_.Current.ControlType.ProgrammaticName -ceq "ControlType.$type"
        } | Where-Object $predicate)
        if ($nodes.Count -eq 1) { return $nodes[0] }
        if ($nodes.Count -gt 1) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw "元宝设置控件无法唯一确认，类型 $type，数量 $($nodes.Count)。"
}

function Get-YuanbaoCheckedLabel($menu,[string]$names) {
    $choices = @(Get-YuanbaoVisibleControls $menu | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::RadioButton -and $_.Current.Name -match $names
    })
    $checked = @(foreach ($choice in $choices) {
        $selection = $choice.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
        if ($selection.Current.IsSelected) { [string]$choice.Current.Name }
    })
    if ($checked.Count -ne 1) { throw '元宝菜单未报告唯一的选中选项。' }
    $checked[0]
}

function Assert-YuanbaoRunSettings($window) {
    $mainProcess = Get-Process -Id $window.Current.ProcessId -ErrorAction Stop
    $expectedPath = Join-Path $env:ProgramFiles 'Tencent\Yuanbao\yuanbao.exe'
    if ($window.Current.ClassName -cne 'Tauri Window' -or $mainProcess.Path -ine $expectedPath) {
        throw '无法核对元宝主窗口。'
    }
    $composer = Get-YuanbaoSettingsControl $window 'Group' { $_.Current.ClassName -match '(?:^|\s)app-search-bar(?:\s|$)' }
    $button = Get-YuanbaoSettingsControl $composer 'Button' { $_.Current.IsEnabled -and $_.Current.Name -ceq '切换模型' }
    $menu = $button.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [YuanbaoSettingsPointer]::SetForegroundWindow($handle) | Out-Null
    if ([YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle) { throw '元宝主窗口未取得前台。' }
    $pointer = [Windows.Forms.Cursor]::Position
    try {
        if ($menu.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) { $menu.Expand() }
        $modeMenu = Get-YuanbaoSettingsControl $window 'Menu' { $_.Current.ClassName -match '__modePanelHeight(?:\s|$)' }
        $modeLabel = Get-YuanbaoCheckedLabel $modeMenu '^(快速回答|深度思考|专家模式)(?:\s|$)'
        $entry = Get-YuanbaoSettingsControl $modeMenu 'MenuItem' { $_.Current.IsEnabled -and $_.Current.Name -ceq '选择模型' }
        $bounds = $entry.Current.BoundingRectangle
        $point = [Windows.Point]::new($bounds.X+$bounds.Width/2,$bounds.Y+$bounds.Height/2)
        if ($bounds.IsEmpty -or -not $window.Current.BoundingRectangle.Contains($point) -or
            [YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle -or
            -not [YuanbaoSettingsPointer]::SetCursorPos([int]$point.X,[int]$point.Y)) {
            throw '未能悬停元宝的「选择模型」入口。'
        }
        $modelMenu = Get-YuanbaoSettingsControl $window 'Menu' { $_.Current.Name -ceq '模型列表' }
        $modelLabel = Get-YuanbaoCheckedLabel $modelMenu '.+'
        if ($modelLabel -cnotmatch '^Hy4(?:$|\s+(?:新升级|兼顾日常与复杂任务)(?:\s|$))' -or
            $modeLabel -cnotmatch '^专家模式(?:\s|$)') {
            throw "元宝发送前必须核对到 Hy4、专家模式。实际选中项为「$modelLabel」「$modeLabel」。"
        }
    } finally {
        [Windows.Forms.Cursor]::Position = $pointer
        if ($menu.Current.ExpandCollapseState -eq [Windows.Automation.ExpandCollapseState]::Expanded) {
            $menu.Collapse()
        }
    }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(4)
    do {
        $overlays = @(Get-YuanbaoVisibleControls $window | Where-Object {
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Menu -and
            ($_.Current.ClassName -match '__modePanelHeight(?:\s|$)' -or $_.Current.Name -ceq '模型列表')
        })
        if (-not $overlays.Count) { break }
        if ([YuanbaoSettingsPointer]::GetForegroundWindow() -ne $handle) { throw '元宝关闭菜单前失去前台。' }
        [Windows.Forms.SendKeys]::SendWait('{ESC}')
        Start-Sleep -Milliseconds 300
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($overlays.Count) { throw '元宝设置菜单关闭状态未核实。' }
    [pscustomobject]@{
        Model='Hy4'; ThinkingMode='专家模式'; SelectedModelLabel=$modelLabel; SelectedModeLabel=$modeLabel
        VerifiedAt=[DateTimeOffset]::Now.ToString('o')
    }
}
