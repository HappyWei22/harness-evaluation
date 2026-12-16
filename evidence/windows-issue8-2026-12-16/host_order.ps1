param([Parameter(Mandatory=$true)][string]$Source)
# Only inspect the archive function and the invoked-submission conditions.
$ErrorActionPreference='Stop'
$tokens=$null
$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseInput([IO.File]::ReadAllText($Source),[ref]$tokens,[ref]$errors)
if ($errors.Count) {throw 'Parse failure'}
$confirm=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Confirm-YuanbaoArchive'},$true))
$branches=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.IfStatementAst]},$true))
$archive=@($branches | Where-Object {$_.Clauses[0].Item1.Extent.Text -eq '$report.Accepted -and $report.TerminalObserved -and $ui.DeliveryChecked -eq $true'})
$restore=@($branches | Where-Object {$_.Clauses[0].Item1.Extent.Text -eq '$ownsVm -and ($report.ArchiveComplete -or $safePreSendRestore)'})
if ($confirm.Count -ne 1 -or $archive.Count -ne 1 -or $restore.Count -ne 1) {throw 'Unsupported host source'}
if ($archive[0].Clauses[0].Item2.Extent.Text -notmatch 'Confirm-YuanbaoArchive' -or $restore[0].Clauses[0].Item2.Extent.Text -notmatch 'Restore-YuanbaoCheckpoint') {throw 'Wrong branch'}
$check=$confirm[0].Body.GetScriptBlock()
$allow=[scriptblock]::Create($archive[0].Clauses[0].Item1.Extent.Text)
$eligible=[scriptblock]::Create($restore[0].Clauses[0].Item1.Extent.Text)
$ownsVm=$true
$safePreSendRestore=$false
$cases=foreach($t in $false,$true){
    foreach($f in $false,$true){
        foreach($d in $false,$true){
            $report=@{Accepted=$true;TerminalObserved=$t;ArchiveComplete=$false;Outputs=@(@{Path='output/result.txt';Missing=(-not $f);HostMatches=$f})}
            $ui=@{DeliveryChecked=$d}
            $failed=$false
            if (& $allow) {
                try { & $check } catch { if ($f -or $_.Exception.Message -notmatch 'result.txt') {throw}; $failed=$true }
            }
            $canRestore=[bool](& $eligible)
            if ($canRestore -ne ($t -and $f -and $d) -or $failed -ne ($t -and $d -and -not $f)) {throw 'Unexpected archive or restore gate'}
            [pscustomobject]@{terminal=$t;file=$f;delivery=$d;archive=$report.ArchiveComplete;restore_eligible=$canRestore}
        }
    }
}
ConvertTo-Json -InputObject @($cases) -Compress
