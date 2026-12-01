function Get-HarnessGuestCredentialPath {
    param([ValidateSet('@@CFG:dsh.vm_name@@','@@CFG:workbuddy.vm_name@@','@@CFG:codex.vm_name@@','@@CFG:doubao.vm_name@@','@@CFG:yuanbao.vm_name@@')][string]$VmName = '@@CFG:dsh.vm_name@@')
    if ($env:OS -ne 'Windows_NT' -or -not $env:LOCALAPPDATA) {
        throw 'Harness guest credentials require a Windows host user profile.'
    }
    Join-Path $env:LOCALAPPDATA "Harness-Eval\Credentials\$VmName.xml"
}

function Get-HarnessGuestCredential {
    param(
        [switch]$RequireSaved,
        [ValidateSet('@@CFG:dsh.vm_name@@','@@CFG:workbuddy.vm_name@@','@@CFG:codex.vm_name@@','@@CFG:doubao.vm_name@@','@@CFG:yuanbao.vm_name@@')]
        [string]$VmName = '@@CFG:dsh.vm_name@@'
    )

    $path = Get-HarnessGuestCredentialPath -VmName $VmName
    if (Test-Path -LiteralPath $path) {
        try {
            $credential = Import-Clixml -LiteralPath $path -ErrorAction Stop
            if ($credential -isnot [pscredential] -or -not $credential.UserName -or -not $credential.Password.Length) {
                throw 'Invalid cached credential object.'
            }
        } catch {
            throw 'The saved VM credential could not be loaded. Refresh it on this Windows host before continuing.'
        }
        Write-Host 'Using the saved Windows credential for the virtual machine.'
        return $credential
    }
    if ($RequireSaved) { throw 'No saved VM credential was found for this Windows host user.' }
    Write-Host 'Enter the Windows credential for the virtual machine.'
    $credential = Get-Credential
    if ($null -eq $credential) { throw 'Guest credential entry was cancelled.' }
    return $credential
}
