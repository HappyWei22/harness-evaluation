function Set-WorkBuddyInboundFirewall([string]$program) {
    $ErrorActionPreference = 'Stop'
    if ($env:COMPUTERNAME -ne '@@CFG:workbuddy.computer@@' -or
        $program -notmatch '^C:\\Users\\@@CFG:workbuddy.user@@\\AppData\\Local\\Programs\\[^\\]+\\WorkBuddy\.exe$') {
        throw 'The inbound policy applies only to the registered WorkBuddy executable in its test VM.'
    }
    $app = Get-Item -LiteralPath $program -Force
    if ($app.PSIsContainer -or ($app.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The registered WorkBuddy executable is not a regular file.'
    }
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    if (-not $profiles.Count -or @($profiles | Where-Object {
        $_.Enabled -ne 'True' -or $_.DefaultInboundAction -ne 'Block' -or $_.DefaultOutboundAction -ne 'Allow'
    }).Count) {
        throw 'The WorkBuddy VM does not have the expected enabled firewall and default traffic policy.'
    }

    $rules = @(foreach ($protocol in 'TCP','UDP') {
        $name = "Harness-Eval-WorkBuddy-Inbound-$protocol"
        $existing = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction SilentlyContinue)
        if (-not $existing.Count) {
            New-NetFirewallRule -PolicyStore PersistentStore -Name $name -DisplayName $name -Program $app.FullName `
                -Direction Inbound -Action Block -Protocol $protocol -Profile Any -Enabled True | Out-Null
        }
        $rule = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $name)
        if ($rule.Count -ne 1) { throw "Expected one active WorkBuddy rule: $name" }
        $application = $rule[0] | Get-NetFirewallApplicationFilter
        $port = $rule[0] | Get-NetFirewallPortFilter
        $address = $rule[0] | Get-NetFirewallAddressFilter
        if ($rule[0].Enabled -ne 'True' -or $rule[0].Direction -ne 'Inbound' -or $rule[0].Action -ne 'Block' -or
            $rule[0].Profile -ne 'Any' -or $application.Program -ine $app.FullName -or $port.Protocol -ne $protocol -or
            $port.LocalPort -ne 'Any' -or $port.RemotePort -ne 'Any' -or
            $address.LocalAddress -ne 'Any' -or $address.RemoteAddress -ne 'Any') {
            throw "The active WorkBuddy inbound rule differs from the requested rule: $name"
        }
        [pscustomobject]@{ Name = $name; Program = $application.Program; Protocol = [string]$port.Protocol
            Direction = [string]$rule[0].Direction; Action = [string]$rule[0].Action; Profile = [string]$rule[0].Profile }
    })
    [pscustomobject]@{
        Verified = $true; Rules = $rules
        Profiles = @($profiles | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; InboundDefault = [string]$_.DefaultInboundAction
                OutboundDefault = [string]$_.DefaultOutboundAction; NotifyOnListen = [string]$_.NotifyOnListen }
        })
    }
}
