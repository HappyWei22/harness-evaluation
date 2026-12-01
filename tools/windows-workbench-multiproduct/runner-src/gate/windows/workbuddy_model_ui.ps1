function Get-WorkBuddyModelKey([string]$name) {
    (($name -replace '^Select model:\s*','') -replace '[\s\p{Pd}]','').ToLowerInvariant()
}

function Get-WorkBuddyMenuModelName([string]$name) {
    $withoutPrice = $name -replace '\s+[0-9]+(?:\.[0-9]+)?x$',''
    $withoutPrice -replace '\s+(?:\u591c\u95f4\u6298\u6263|\u9650\u65f6\u514d\u8d39|\u8ba2\u9605\u4f18\u5148)$',''
}

function Get-WorkBuddyModelSelector {
    $items = @(Get-VisibleControls $window | Where-Object {
        $_.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        $_.Current.ClassName -match '(^|\s)cr-model-selector__trigger(\s|$)' -and
        $_.Current.Name -match '^Select model:\s*\S'
    })
    if ($items.Count -eq 1) { return $items[0] }
}

function Set-WorkBuddyModel([string]$target) {
    $targetKey = Get-WorkBuddyModelKey $target
    $result.RequestedModel = $target
    $until = (Get-Date).AddSeconds(25)
    do {
        $selector = Get-WorkBuddyModelSelector
        if ($selector) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $until)
    if (-not $selector) { throw 'One initialized WorkBuddy model selector was not found.' }
    $result.ModelBefore = $selector.Current.Name
    if ((Get-WorkBuddyModelKey $result.ModelBefore) -eq $targetKey) {
        $result.ModelAfter = $result.ModelBefore
        $result.ModelVerified = $true
        return
    }

    $expand = $null
    if (-not $selector.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern,[ref]$expand)) {
        throw 'The model selector does not expose the menu expansion action.'
    }
    if ($expand.Current.ExpandCollapseState -ne [Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }

    $until = (Get-Date).AddSeconds(12)
    do {
        $nodes = @(Get-VisibleControls $window)
        $options = @($nodes | Where-Object {
            $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem -and
            $_.Current.ClassName -match '(^|\s)cr-model-selector__item(\s|$)'
        })
        $result.ModelMenu = @($options | ForEach-Object { Describe-Control $_ })
        $candidates = @($options | Where-Object {
            $name = Get-WorkBuddyMenuModelName $_.Current.Name
            $_.Current.IsEnabled -and (Get-WorkBuddyModelKey $name) -eq $targetKey
        })
        if ($candidates.Count -eq 1) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $until)
    if ($candidates.Count -ne 1) {
        throw "Expected one enabled menu entry for '$target'. Found $($candidates.Count)."
    }
    $choice = $candidates[0]
    $result.SelectedModelMenuItem = Describe-Control $choice
    $select = $null
    if (-not $choice.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern,[ref]$select)) {
        throw 'The exact model option does not expose a selection action.'
    }
    $select.Select()

    $until = (Get-Date).AddSeconds(12)
    do {
        $selector = Get-WorkBuddyModelSelector
        if ($selector) {
            $result.ModelAfter = $selector.Current.Name
            if ((Get-WorkBuddyModelKey $result.ModelAfter) -eq $targetKey) {
                $result.ModelVerified = $true
                return
            }
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $until)
    throw 'The selector readback did not match the requested model.'
}
