param([Parameter(Mandatory=$true)][string]$TempRoot)
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Utility/Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
$null=Get-Command Get-FileHash -ErrorAction Stop
$gate=Join-Path $PSScriptRoot 'tools/windows-workbench-multiproduct/runner-src/gate/windows'
function Import-TestFunction($file,$name) {
    $tok=$null; $err=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseInput([IO.File]::ReadAllText((Join-Path $gate $file)),[ref]$tok,[ref]$err)
    $nodes=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    if ($err.Count -or $nodes.Count -ne 1) {throw "unexpected source $name"}
    $parameters = @($nodes[0].Parameters | ForEach-Object { if ($_) { $_.Extent.Text } })
    $body = $nodes[0].Body.Extent.Text
    $code = 'param(' + ($parameters -join ',') + ')' + [Environment]::NewLine + $body.Substring(1,$body.Length-2)
    Set-Item -Path "Function:script:$name" -Value ([scriptblock]::Create($code))
}
Import-TestFunction 'workbuddy_workspace_files.ps1' 'Get-WorkBuddyWorkspaceFile'
Import-TestFunction 'yuanbao_desktop.ps1' 'Get-FreshYuanbaoDownload'
Import-TestFunction 'yuanbao_desktop.ps1' 'Save-YuanbaoDelivery'
Import-TestFunction 'yuanbao_host.ps1' 'Confirm-YuanbaoArchive'
function Get-YuanbaoFilePicker { return $null }
function Get-YuanbaoDownloadControl { return 'dummy' }
function Invoke-YuanbaoControl { $script:clicks++ }
$sent=[DateTimeOffset]::UtcNow.AddMinutes(-5)
$env:USERPROFILE=$TempRoot
$folder=Join-Path $TempRoot 'Downloads'
$work=Join-Path $TempRoot 'ws'
$null=New-Item -ItemType Directory -Path $folder,(Join-Path $work 'output')
$items=foreach ($kind in 'no_download','outside_workspace','wrong_filename','stale','fresh','existing_target') {
    $name="$kind.txt"; $rel="output/$name"; $script:clicks=0
    if ($kind -eq 'outside_workspace') { $rel='../wrong.txt' }
    $item=@{name=$name;path=$rel}
    $plan=@{Outputs=@($item);Workspace=$work;SaveFailureProbe=$true}
    $failure=$null
    if ($kind -in 'fresh','stale') {
        $path=Join-Path $folder $name
        [IO.File]::WriteAllText($path,'fixture')
        if($kind -eq 'stale'){[IO.File]::SetLastWriteTimeUtc($path,$sent.UtcDateTime.AddHours(-1))}
    }
    if ($kind -eq 'wrong_filename') { [IO.File]::WriteAllText((Join-Path $folder 'other.txt'),'fixture') }
    if ($kind -eq 'existing_target') { [IO.File]::WriteAllText((Join-Path $work $rel),'prior') }
    $found=$null
    try {
        if ($kind -in 'stale','wrong_filename') {
            $found=[bool](Get-FreshYuanbaoDownload $name $sent)
        } else {
            Save-YuanbaoDelivery $null $plan $sent 'simulated'
            $found=[IO.File]::ReadAllText((Join-Path $work $rel))
        }
    } catch { $failure=$_.Exception.Message }
    $ok=switch($kind){
        'no_download' { $clicks -eq 1 -and $failure -like '*no_download.txt*' -and -not (Test-Path (Join-Path $work $rel)) }
        'outside_workspace' { $failure -like '*outside*' -and $clicks -eq 0 }
        'fresh' { $found -eq 'fixture' -and $clicks -eq 0 }
        'existing_target' { $found -eq 'prior' -and $clicks -eq 0 }
        default { $found -eq $false -and -not $failure }
    }
    [pscustomobject]@{case=$kind;observed=$found;error=$failure;simulated_clicks=$clicks;ok=$ok}
}
$report=@{ArchiveComplete=$false;Outputs=@(@{Path='output/result.txt';Missing=$true;HostMatches=$false})}
$blocked=$false
try { Confirm-YuanbaoArchive } catch { $blocked=$_.Exception.Message -like '*result.txt*' }
$items+=[pscustomobject]@{case='missing_archive';ok=($blocked -and -not $report.ArchiveComplete)}
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
ConvertTo-Json -InputObject $items -Depth 4
if (@($items | Where-Object { -not $_.ok }).Count) {exit 1}
