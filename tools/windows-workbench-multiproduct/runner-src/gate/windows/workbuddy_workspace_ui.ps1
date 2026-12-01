function Invoke-FolderControl($control) {
    $pattern = $null
    if (-not $control.Current.IsEnabled) { throw 'The folder control is disabled.' }
    if ($control.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pattern)) {
        if ($pattern.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) {
            $pattern.Expand()
        }
    } elseif ($control.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern.Invoke()
    } else {
        throw 'The folder control supports neither Expand nor Invoke.'
    }
}

function Find-PickerDialog {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ClassNameProperty, '#32770')
    $owned = @($window.FindAll([Windows.Automation.TreeScope]::Descendants, $condition) |
        Where-Object { $_.Current.Name -eq '选择文件夹' -and -not $_.Current.IsOffscreen })
    if ($owned.Count) { return $owned }
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $condition) |
        Where-Object { $_.Current.Name -eq '选择文件夹' -and $_.Current.ProcessId -eq $window.Current.ProcessId -and
            -not $_.Current.IsOffscreen }
}

function Find-WorkspaceSelector {
    Get-VisibleControls $window | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(^|\s)cr-workspace-picker(\s|$)'
    }
}

function Read-ComposerState($element) {
    $reads = [ordered]@{}
    $pattern = $null
    if ($element.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        $reads.Value = [string]$pattern.Current.Value
    }
    if ($element.TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) {
        $reads.Text = [string]$pattern.DocumentRange.GetText(-1)
    }
    if (-not $reads.Count) { throw 'The composer does not provide readable text.' }
    $summary = [ordered]@{}
    $placeholder = '今天帮你做些什么？@ 添加上下文，/调用技能与指令'
    $placeholderNodes = @($element.FindAll([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.Condition]::TrueCondition) | Where-Object {
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and $_.Current.Name -ceq $placeholder
        })
    foreach ($read in $reads.GetEnumerator()) {
        $text = [string]$read.Value
        $trimmed = $text -replace '^[\s\u200B\u200C\u200D\u2060\uFEFF]+|[\s\u200B\u200C\u200D\u2060\uFEFF]+$',''
        $placeholderOnly = $placeholderNodes.Count -eq 1 -and $trimmed -ceq $placeholder
        $summary[$read.Key] = [ordered]@{
            Length = $text.Length
            PlaceholderOnly = $placeholderOnly
            HasDraftCharacters = [bool]$trimmed.Length -and -not $placeholderOnly
            InvisibleCodePoints = @(if (-not $trimmed.Length) {
                $text.ToCharArray() | ForEach-Object { 'U+{0:X4}' -f [int]$_ }
            })
        }
    }
    [pscustomobject]@{
        Reads = $summary
        PlaceholderNode = $(if ($placeholderNodes.Count -eq 1) { $placeholder })
        Empty = -not @($summary.Values | Where-Object HasDraftCharacters).Count
    }
}

if (-not (Test-Path -LiteralPath $request.Workspace -PathType Container) -or
    (Split-Path $request.Workspace -Leaf) -ne $request.WorkspaceLabel) {
    throw 'The designated test workspace does not exist.'
}
$dialogs = @(Find-PickerDialog)
$result.PickerOpenAttempts = @()
for ($attempt = 1; -not $dialogs.Count -and $attempt -le 2; $attempt++) {
    $ready = (Get-Date).AddSeconds(12)
    do {
        $workspaceButtons = @(Find-WorkspaceSelector)
        if ($workspaceButtons.Count -eq 1 -and $workspaceButtons[0].Current.Name) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $ready)
    if ($workspaceButtons.Count -ne 1 -or -not $workspaceButtons[0].Current.Name) {
        throw 'WorkBuddy did not expose an initialized workspace selector.'
    }
    $result.WorkspaceSelector = Describe-Control $workspaceButtons[0]
    Invoke-FolderControl $workspaceButtons[0]
    Start-Sleep -Milliseconds 750
    $openLocal = @(Get-VisibleControls $window | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::RadioButton -and
        $_.Current.ClassName -eq 'wb-dropdown__item' -and $_.Current.Name -eq '选择本地文件夹'
    })
    if ($openLocal.Count -ne 1) { throw "Expected one open-local-folder control. Found $($openLocal.Count)." }
    $result.OpenFolderControl = Describe-Control $openLocal[0]
    Invoke-FolderControl $openLocal[0]
    $deadline = (Get-Date).AddSeconds(24)
    do {
        $dialogs = @(Find-PickerDialog)
        if ($dialogs.Count) { break }
        Start-Sleep -Milliseconds 400
    } while ((Get-Date) -lt $deadline)
    $result.PickerOpenAttempts += [pscustomobject]@{ Selector = $result.WorkspaceSelector.Name; Dialogs = $dialogs.Count }
}
if ($dialogs.Count -ne 1) { throw "Expected one folder picker from WorkBuddy. Found $($dialogs.Count)." }
$dialog = $dialogs[0]
$result.FolderPicker = Describe-Control $dialog
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HarnessFolderDialog {
    [DllImport("user32.dll")]
    public static extern IntPtr GetDlgItem(IntPtr dialog, int controlId);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr window);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessageTimeout(
        IntPtr window, uint message, UIntPtr wParam, IntPtr lParam, uint flags, uint timeout, out UIntPtr result);
}
'@
$handle = [IntPtr]$dialog.Current.NativeWindowHandle
$documents = [Environment]::GetFolderPath('MyDocuments')
$addressInDocuments = @('地址: 文档', ('地址: ' + $documents))
$originalAddress = @(Get-VisibleControls $dialog | Where-Object {
    $_.Current.ClassName -eq 'ToolbarWindow32' -and $_.Current.AutomationId -eq '1001'
})
if ($originalAddress.Count -eq 1 -and $originalAddress[0].Current.Name -match
    ('^地址: ' + [regex]::Escape($documents) + '\\WB-UI-[a-f0-9]{8}$')) {
    $result.PickerPreviousAddress = $originalAddress[0].Current.Name
    [void][HarnessFolderDialog]::SetForegroundWindow($handle)
    if ($handle -eq [IntPtr]::Zero -or [HarnessFolderDialog]::GetForegroundWindow() -ne $handle) {
        throw 'The folder picker could not be made the foreground dialog.'
    }
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.SendKeys]::SendWait('%{UP}')
}
$deadline = (Get-Date).AddSeconds(10)
do {
    $dialogControls = @(Get-VisibleControls $dialog)
    $items = @($dialogControls | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem -and
        $_.Current.Name -eq $request.WorkspaceLabel
    })
    if ($items.Count -eq 1) { break }
    Start-Sleep -Milliseconds 400
} while ((Get-Date) -lt $deadline)
$result.DialogControls = @($dialogControls | ForEach-Object { Describe-Control $_ })
$address = @($dialogControls | Where-Object {
    $_.Current.ClassName -eq 'ToolbarWindow32' -and $_.Current.Name -in $addressInDocuments
})
$confirm = @($dialogControls | Where-Object {
    $_.Current.ClassName -eq 'Button' -and $_.Current.AutomationId -eq '1' -and $_.Current.Name -eq '选择文件夹'
})
if ($items.Count -ne 1 -or $address.Count -ne 1 -or $confirm.Count -ne 1 -or
    (Split-Path -Parent $request.Workspace) -ne $documents) {
    throw 'The folder picker did not show the unique test folder under the test account Documents.'
}
$selection = $null
if (-not $items[0].TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
    throw 'The test folder list item does not support selection.'
}
$selection.Select()
if (-not $selection.Current.IsSelected) { throw 'The test folder list item was not selected.' }
$result.SelectedFolderInPicker = Describe-Control $items[0]
$result.PickerAddress = $address[0].Current.Name

$invoke = $null
if ($confirm[0].TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
    $invoke.Invoke()
} else {
    $nativeButton = [HarnessFolderDialog]::GetDlgItem($handle, 1)
    if ($handle -eq [IntPtr]::Zero -or $nativeButton -eq [IntPtr]::Zero -or -not $confirm[0].Current.IsEnabled) {
        throw 'The verified folder-picker button has no enabled native control.'
    }
    [UIntPtr]$messageResult = [UIntPtr]::Zero
    $sent = [HarnessFolderDialog]::SendMessageTimeout($nativeButton, 0x00F5, [UIntPtr]::Zero,
        [IntPtr]::Zero, 2, 3000, [ref]$messageResult)
    if ($sent -eq [IntPtr]::Zero) { throw 'The native folder confirmation did not respond.' }
}

$deadline = (Get-Date).AddSeconds(18)
$result.ExtraPickerWindowsClosed = 0
do {
    $controls = @(Get-VisibleControls $window)
    $selected = @($controls | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(^|\s)cr-workspace-picker(\s|$)' -and
        ($_.Current.Name -ceq $request.WorkspaceLabel -or $_.Current.HelpText -ceq $request.Workspace)
    })
    $remainingDialogs = @(Find-PickerDialog)
    if ($selected.Count -eq 1) {
        if (-not $remainingDialogs.Count) { break }
        Start-Sleep -Seconds 1
        foreach ($extra in @(Find-PickerDialog)) {
            $windowPattern = $null
            if ($extra.TryGetCurrentPattern([Windows.Automation.WindowPattern]::Pattern, [ref]$windowPattern)) {
                $windowPattern.Close()
                $result.ExtraPickerWindowsClosed++
            }
        }
    }
    Start-Sleep -Milliseconds 500
} while ((Get-Date) -lt $deadline)
if ($selected.Count -ne 1 -or @(Find-PickerDialog).Count) {
    throw 'WorkBuddy did not settle on the chosen folder with its picker closed.'
}
$result.Workspace = [ordered]@{
    Verified = $true
    PickerPath = $request.Workspace
    VisibleMatches = @($selected | ForEach-Object { Describe-Control $_ })
}

$composer = @($controls | Where-Object {
    $_.Current.IsKeyboardFocusable -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Edit -and
    $_.Current.ClassName -match '(^|\s)_editable_[a-z0-9]+_\d+(\s|$)'
})
$send = @($controls | Where-Object {
    $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
    $_.Current.ClassName -match '(^|\s)cr-send-button(\s|$)' -and $_.Current.Name -eq '发送'
})
if ($composer.Count -ne 1 -or $send.Count -ne 1) {
    throw "Expected one composer and one send control. Found composer=$($composer.Count), send=$($send.Count)."
}
$result.SendControl = Describe-Control $send[0]
$result.ComposerBeforeFocus = Read-ComposerState $composer[0]
if (-not $result.ComposerBeforeFocus.Empty) { throw 'The WorkBuddy composer contains visible characters.' }
if ($result.SendControl.Enabled) { throw 'The send control is enabled while the composer appears empty.' }
$composer[0].SetFocus()
Start-Sleep -Milliseconds 450
$finalRead = Read-ComposerState $composer[0]
$result.Composer = [ordered]@{
    Control = Describe-Control $composer[0]
    Reads = $finalRead.Reads
    PlaceholderNode = $finalRead.PlaceholderNode
    Empty = $finalRead.Empty
    Focused = $composer[0].Current.HasKeyboardFocus
}
if (-not $result.Composer.Empty -or -not $result.Composer.Focused) { throw 'The empty composer did not retain keyboard focus.' }
