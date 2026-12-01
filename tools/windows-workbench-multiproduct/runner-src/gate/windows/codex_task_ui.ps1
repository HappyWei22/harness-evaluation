Add-Type -AssemblyName System.Windows.Forms

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class CodexForeground {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr window, int id);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(
        IntPtr window, uint message, UIntPtr wParam, IntPtr lParam, uint flags, uint timeout, out UIntPtr result);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr window);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

    public static void Activate(IntPtr window) {
        if (IsIconic(window)) ShowWindow(window, 9);
        if (SetForegroundWindow(window)) return;
        uint ignored;
        uint current = GetCurrentThreadId();
        uint foreground = GetWindowThreadProcessId(GetForegroundWindow(), out ignored);
        bool attached = foreground != 0 && current != foreground && AttachThreadInput(current, foreground, true);
        try {
            BringWindowToTop(window);
            SetForegroundWindow(window);
        } finally {
            if (attached) AttachThreadInput(current, foreground, false);
        }
    }
}
'@

function Set-CodexForeground($element) {
    $handle = [IntPtr]$element.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'The selected Codex window has no native handle.' }
    for ($i = 0; $i -lt 8; $i++) {
        if ([CodexForeground]::GetForegroundWindow() -eq $handle) { return $handle }
        [CodexForeground]::Activate($handle)
        Start-Sleep -Milliseconds 250
    }
    throw 'The verified Codex window could not be brought to the foreground.'
}

function Find-CodexControl($controls, [string]$names, $types) {
    @($controls | Where-Object {
        $_.Current.IsEnabled -and $_.Current.ControlType -in $types -and $_.Current.Name -match $names
    })
}

function Invoke-CodexControl($control) {
    $pattern = $null
    if (-not $control.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        throw 'The selected Codex control does not expose a single Invoke action.'
    }
    $pattern.Invoke()
}

function Set-CodexControlText($control, [string]$text) {
    $pattern = $null
    if ($control.Current.ClassName -notmatch 'ProseMirror|tiptap' -and
        $control.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern) -and
        -not $pattern.Current.IsReadOnly) {
        $pattern.SetValue($text)
        if ($pattern.Current.Value -ceq $text) { return }
    }
    $control.SetFocus()
    if (-not $control.Current.HasKeyboardFocus) { throw 'Could not focus the selected Codex text field.' }
    $saved = [Windows.Forms.Clipboard]::GetDataObject()
    try {
        [Windows.Forms.Clipboard]::SetText($text)
        [Windows.Forms.SendKeys]::SendWait('^a')
        [Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 350
        [Windows.Forms.Clipboard]::Clear()
        [Windows.Forms.SendKeys]::SendWait('^a')
        [Windows.Forms.SendKeys]::SendWait('^c')
        Start-Sleep -Milliseconds 200
        $actual = [Windows.Forms.Clipboard]::GetText()
        [Windows.Forms.SendKeys]::SendWait('{RIGHT}')
        if ($actual -cne $text) { throw 'The Codex field contents did not match the supplied text.' }
    } finally {
        if ($saved) { [Windows.Forms.Clipboard]::SetDataObject($saved, $true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
}

function Set-CodexWorkspace($window, $plan) {
    $label = Split-Path -Leaf $plan.Workspace
    $controls = @(Get-CodexControls $window)
    $fileMenu = @($controls | Where-Object { $_.Current.AutomationId -eq 'application-menu-trigger-file-menu' })
    if ($fileMenu.Count -ne 1) { throw 'The Codex desktop file menu could not be verified.' }
    $null = Set-CodexForeground $window
    [Windows.Forms.SendKeys]::SendWait('^o')
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(15)
    do {
        $dialogs = @([Windows.Automation.AutomationElement]::RootElement.FindAll(
            [Windows.Automation.TreeScope]::Children, [Windows.Automation.Condition]::TrueCondition) | Where-Object {
            -not $_.Current.IsOffscreen -and $_.Current.ClassName -eq '#32770' -and
            $_.Current.ProcessId -eq $window.Current.ProcessId
        })
        if (-not $dialogs.Count) {
            $dialogs = @(Get-CodexControls $window | Where-Object { $_.Current.ClassName -eq '#32770' })
        }
        if ($dialogs.Count -eq 1) { break }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if ($dialogs.Count -ne 1) { throw 'The Codex folder picker did not open uniquely after Ctrl+O.' }
    $dialog = $dialogs[0]
    $dialogHandle = Set-CodexForeground $dialog
    $documents = [Environment]::GetFolderPath('MyDocuments')
    if ((Split-Path -Parent $plan.Workspace) -ine $documents) { throw 'The workspace is not under the Documents directory of the test user.' }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(12)
    do {
        $picker = @(Get-CodexControls $dialog)
        $address = @($picker | Where-Object { $_.Current.ClassName -eq 'ToolbarWindow32' -and $_.Current.AutomationId -eq '1001' })
        $items = @($picker | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem -and
            $_.Current.Name -ceq $label })
        if ($items.Count -eq 1) { break }
        $nav = @($picker | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::TreeItem -and
            $_.Current.Name -in @('Documents','文档') })
        if ($nav.Count -and -not $navigated) {
            $navigate = $null
            if ($nav[0].TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$navigate)) {
                $navigate.Invoke()
                $navigated = $true
            } elseif ($nav[0].TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern,[ref]$navigate)) {
                $navigate.Select()
                $navigated = $true
            }
        }
        Start-Sleep -Milliseconds 400
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $result.PickerAddress = @($address | ForEach-Object { $_.Current.Name })
    $result.PickerFoundWorkspaces = $items.Count
    $documentsLabels = @('地址: 文档',('地址: ' + $documents),'Address: Documents',('Address: ' + $documents))
    if ($items.Count -ne 1 -or $address.Count -ne 1 -or $address[0].Current.Name -notin $documentsLabels) {
        throw 'The Codex folder picker did not show the exact staged folder under Documents.'
    }
    $selection = $null
    if (-not $items[0].TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern,[ref]$selection)) {
        throw 'The staged Codex workspace cannot be selected through Windows UI Automation.'
    }
    $selection.Select()
    $result.PickerRoute = 'documents_list'

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
    do {
        if (-not [CodexForeground]::IsWindow($dialogHandle)) {
            throw 'The verified Codex folder picker closed before confirmation.'
        }
        if ([CodexForeground]::GetForegroundWindow() -ne $dialogHandle) {
            [CodexForeground]::Activate($dialogHandle)
        }
        $confirm = [CodexForeground]::GetDlgItem($dialogHandle, 1)
        $result.PickerConfirmation = @{
            IsForeground = [CodexForeground]::GetForegroundWindow() -eq $dialogHandle
            ControlFound = $confirm -ne [IntPtr]::Zero
            ExpectedFolderSelected = $selection.Current.IsSelected
        }
        if ($result.PickerConfirmation.IsForeground -and $result.PickerConfirmation.ControlFound -and
            $result.PickerConfirmation.ExpectedFolderSelected) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $result.PickerConfirmation.IsForeground) {
        throw 'The verified Codex folder picker was not in the foreground for confirmation.'
    }
    if (-not $result.PickerConfirmation.ControlFound) {
        throw 'Windows did not expose the Select Folder button in the verified Codex dialog.'
    }
    if (-not $result.PickerConfirmation.ExpectedFolderSelected) {
        throw 'Windows did not select the exact staged Codex folder.'
    }
    [UIntPtr]$messageResult = [UIntPtr]::Zero
    if ([CodexForeground]::SendMessageTimeout($confirm, 0x00F5, [UIntPtr]::Zero, [IntPtr]::Zero, 2, 3000, [ref]$messageResult) -eq [IntPtr]::Zero) {
        throw 'Windows did not accept the Select Folder action.'
    }
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(20)
    do {
        if (-not [CodexForeground]::IsWindow($dialogHandle)) {
            $result.PickerClosed = $true
            $documents = @(Get-CodexControls $window | Where-Object { $_.Current.AutomationId -eq 'RootWebArea' })
            if ($documents.Count -eq 1) {
                $selected = @(Get-CodexControls $documents[0] | Where-Object {
                    $_.Current.Name -ceq $label -or $_.Current.Name -ieq $plan.Workspace
                })
                if ($selected.Count) { return }
            }
        }
        Start-Sleep -Milliseconds 400
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $result.PickerClosed) { throw 'Windows kept the Codex folder picker open after confirmation.' }
    throw 'The staged workspace did not appear in the Codex desktop after the picker closed.'
}

function Get-CodexComposer($window) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(12)
    do {
        $controls = @(Get-CodexControls $window)
        $edit = @($controls | Where-Object {
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::Edit -and $_.Current.IsEnabled -and
            $_.Current.IsKeyboardFocusable -and ($_.Current.AutomationId -eq 'prompt-textarea' -or
                $_.Current.ClassName -match 'ProseMirror|tiptap' -or
                $_.Current.Name -match '^(Message|Ask Codex|输入消息|向 Codex 提问)(\b|$)')
        })
        if ($edit.Count -eq 1) { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $result.ComposerCandidates = $edit.Count
    if ($edit.Count -ne 1) { throw 'A unique Codex message composer could not be identified.' }
    return $edit[0]
}

function Get-CodexSend($window) {
    $controls = @(Get-CodexControls $window)
    $button = @(Find-CodexControl $controls '^(Send|Send message|Submit prompt|发送|发送消息|提交提示词)$' @([Windows.Automation.ControlType]::Button))
    if ($button.Count -ne 1) { throw 'A unique enabled Codex send button could not be identified.' }
    return $button[0]
}

function Read-CodexDraft($control) {
    $pattern = $null
    if ($control.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        return [string]$pattern.Current.Value
    }
    $control.SetFocus()
    if (-not $control.Current.HasKeyboardFocus) { throw 'Could not refocus the verified Codex composer.' }
    $saved = [Windows.Forms.Clipboard]::GetDataObject()
    try {
        [Windows.Forms.Clipboard]::Clear()
        [Windows.Forms.SendKeys]::SendWait('^a')
        [Windows.Forms.SendKeys]::SendWait('^c')
        Start-Sleep -Milliseconds 200
        $actual = [Windows.Forms.Clipboard]::GetText()
        [Windows.Forms.SendKeys]::SendWait('{RIGHT}')
        return $actual
    } finally {
        if ($saved) { [Windows.Forms.Clipboard]::SetDataObject($saved, $true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
}

function Assert-CodexWorkspace($window, $plan) {
    $label = Split-Path -Leaf $plan.Workspace
    $selector = '^(切换项目[:：]|(Switch|Change) project:)\s*' + [regex]::Escape($label) + '$'
    $until = [DateTimeOffset]::UtcNow.AddSeconds(12)
    do {
        $visible = @(Find-CodexControl (Get-CodexControls $window) $selector @([Windows.Automation.ControlType]::Button))
        if ($visible.Count -eq 1) { return }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $until)
    throw 'The Codex composer project selector does not name the staged workspace for this run.'
}

function Assert-CodexStagedInputs($plan) {
    foreach ($input in $plan.Inputs) {
        $file = Get-WorkBuddyWorkspaceFile $plan.Workspace $input.path
        if ($file.Missing -or $file.Sha256 -cne $input.sha256 -or $file.Size -ne $input.size) {
            throw 'The Codex workspace input differs from its frozen fingerprint.'
        }
    }
    foreach ($output in $plan.Outputs) {
        if (-not (Get-WorkBuddyWorkspaceFile $plan.Workspace $output).Missing) {
            throw 'A Codex workspace output already exists before submission.'
        }
    }
}

function Confirm-CodexWorkspaceTrust($window, $plan) {
    $documents = [Environment]::GetFolderPath('MyDocuments')
    if ($plan.RunId -cnotmatch '^(codex|wb)-[a-f0-9]{24}$' -or $plan.Workspace -ine (Join-Path $documents $plan.RunId)) {
        throw 'Trust is restricted to the fresh directory staged for this Codex run.'
    }
    Assert-CodexStagedInputs $plan
    $files = @{}
    $directories = @{ '' = $true }
    foreach ($inputFile in $plan.Inputs) {
        if ([IO.Path]::GetExtension($inputFile.path) -notin @('.txt','.csv','.tsv','.xlsx','.docx','.pptx','.pdf')) {
            throw 'A workspace input is outside the approved data-only types.'
        }
        $files[$inputFile.path] = $true
    }
    foreach ($path in (@($plan.Inputs | ForEach-Object path) + @($plan.Outputs))) {
        $parent = ([string][IO.Path]::GetDirectoryName($path)).Replace('\','/')
        while ($parent) {
            $directories[$parent] = $true
            $parent = ([string][IO.Path]::GetDirectoryName($parent)).Replace('\','/')
        }
    }
    foreach ($relative in $directories.Keys) {
        $location = if ($relative) { Join-Path $plan.Workspace $relative } else { $plan.Workspace }
        $folder = Get-Item -LiteralPath $location -Force
        if (-not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The trust target contains a non-regular directory.'
        }
        foreach ($entry in Get-ChildItem -LiteralPath $location -Force) {
            $relativeEntry = $entry.FullName.Substring($plan.Workspace.Length + 1).Replace('\','/')
            if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                ($entry.PSIsContainer -and -not $directories.ContainsKey($relativeEntry)) -or
                (-not $entry.PSIsContainer -and -not $files.ContainsKey($relativeEntry))) {
                throw 'The trust target contains a file or directory outside the staged task.'
            }
        }
    }
    $title = '^(信任此文件夹吗[？?]|Do you trust this folder\?|Trust this folder\?)$'
    $dialogs = @(Get-CodexControls $window | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Window -and $_.Current.Name -match $title
    })
    if ($dialogs.Count -ne 1) { throw 'No unique Codex workspace trust prompt was found.' }
    $controls = @(Get-CodexControls $dialogs[0])
    $paths = @($controls | ForEach-Object { $_.Current.Name } | Where-Object { $_ -match '(?i)^(?:[a-z]:[\\/]|\\\\)' } | Sort-Object -Unique)
    $result.TrustDialogPaths = $paths
    if ($paths.Count -ne 1 -or $paths[0] -ine $plan.Workspace) { throw 'The trust prompt names a different or multiple folders.' }
    $trust = @(Find-CodexControl $controls '^(信任文件夹|Trust Folder)$' @([Windows.Automation.ControlType]::Button))
    if ($trust.Count -ne 1) { throw 'The verified prompt has no unique trust button.' }
    Invoke-CodexControl $trust[0]
    $until = [DateTimeOffset]::UtcNow.AddSeconds(10)
    do {
        if (-not @(Get-CodexControls $window | Where-Object { $_.Current.Name -match $title }).Count) {
            $result.TrustConfirmed = $true
            return
        }
        Start-Sleep -Milliseconds 350
    } while ([DateTimeOffset]::UtcNow -lt $until)
    throw 'Codex did not close the verified workspace trust prompt.'
}
