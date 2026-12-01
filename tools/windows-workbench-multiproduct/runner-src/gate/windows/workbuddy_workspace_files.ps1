function Get-WorkBuddyWorkspaceFile([string]$workspace, [string]$relative, [long]$maxBytes = [long]::MaxValue) {
    $root = [IO.Path]::GetFullPath($workspace)
    $target = [IO.Path]::GetFullPath((Join-Path $root ($relative.Replace('/','\'))))
    if (-not $target.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The declared file is outside the WorkBuddy workspace.'
    }
    $path = $root
    $parts = $target.Substring($root.Length + 1).Split('\')
    for ($i = -1; $i -lt $parts.Count; $i++) {
        if ($i -ge 0) { $path = Join-Path $path $parts[$i] }
        try {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        } catch [System.Management.Automation.ItemNotFoundException] {
            if ($i -lt 0) { throw 'The WorkBuddy workspace disappeared.' }
            return [pscustomobject]@{ Path = $relative; Missing = $true; HostMatches = $false }
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "The declared file crosses a reparse point: $relative"
        }
        if (($i -lt $parts.Count - 1) -ne $item.PSIsContainer) {
            throw "The declared path is not a regular file path: $relative"
        }
    }
    if ($item.Length -gt $maxBytes) { throw "The declared file exceeds the collection limit: $relative" }
    [pscustomobject]@{
        Path = $relative; Missing = $false; HostMatches = $false; File = $target
        Size = [long]$item.Length; Sha256 = (Get-FileHash -LiteralPath $target).Hash.ToLowerInvariant()
    }
}
