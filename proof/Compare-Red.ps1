param([Parameter(Mandatory)][string]$Arm,[Parameter(Mandatory)][string]$Out)
$ErrorActionPreference='Stop'
$owned='behind a parent a standard user owns'
$junction='behind a junction'
$modes=@(@('silent',$owned),@('updater',$junction),@('wizard',$owned))
function PerMode([scriptblock]$Line){foreach($m in $modes){& $Line $m[0] $m[1]}}
function Cut([string]$What){"When $What during a move, the move stays unfinished and names why";"After $What during a move, the next run replaces what was left and finishes the move"}
$listing='Task Scheduler cannot list the tasks after replacing them'
$register='Task Scheduler cannot register one task again'
$replace='Windows cannot replace one task'
$receipt='the timer startup receipt cannot be written'
$expected=@{
    'head'=@()
    'before'=@(
        'An upgrade move replaces every task family uninstall removes'
        'The cutover cases finish'
        PerMode {param($m,$l)"The $m upgrade of an install $l ends installed under the protected default"}
        'A wizard upgrade whose move did not finish offers no way to open the app'
    )
    'move-skipped'=@(PerMode {param($m,$l)"The $m upgrade of an install $l ends installed under the protected default"})
    'protectable-ignored'=@('The upgrade of a clean earlier custom install succeeds')
    'records-carried'=@(PerMode {param($m,$l)"The $m upgrade drops the old session records of the install $l"})
    'close-skipped'=@('The silent upgrade closes the old app','The updater upgrade closes the old app')
    'task-left'=@(PerMode {param($m,$l)"The $m upgrade from $l replaces task Performance Vertex Utility Saved Launch Settings"})
    'timer-one-profile'=@(PerMode {param($m,$l)"The $m upgrade from $l points the timer startup of another Windows user at the new folder";"The $m upgrade from $l rewrites the timer startup of a Windows user with an earlier and a current data folder once";"After the $m upgrade from $l a stale timer receipt next to the new script is rewritten"})
    'moved-kept'=@('Uninstalling an install whose move did not finish forgets the folder it moved from')
    'scheduler-family-skipped'=@("The clm upgrade from $owned replaces task Roo Industries Protected Session","The clm upgrade from $owned points the protected session request at the new folder")
    'retry-clean'=@('A cancelled retry of an unfinished move removes the recovery task')
    'parity-dropped'=@('An upgrade move replaces every task family uninstall removes')
    'second-root'=@(PerMode {param($m,$l)"The $m upgrade from $l points the timer startup of another Windows user at the new folder";"The $m upgrade from $l rewrites the timer startup of a Windows user with an earlier and a current data folder once";"After the $m upgrade from $l a timer startup script that matches neither its receipt nor the new script is refused and kept";"After the $m upgrade from $l a stale timer receipt next to the new script is rewritten"})
    'listing-ignored'=@(Cut $listing)
    'gate-open'=@(Cut $listing)
    'enable-separate'=@(foreach($what in $register,$replace){"When $what during a move, that task stays disabled at the old folder and every task already replaced is enabled at the new folder";"After $what during a move, the next run replaces what was left and finishes the move"})
    'failure-uncounted'=@()
    'receipt-stale'=@("After $receipt during a move, the next run replaces what was left and finishes the move")
    'receipt-any'=@(PerMode {param($m,$l)"After the $m upgrade from $l a timer startup script that matches neither its receipt nor the new script is refused and kept";"After the $m upgrade from $l a stale timer receipt next to the new script is rewritten"})
    'account-unresolved'=@("The clm upgrade suspends the governors of both Windows users in the old folder $owned","The clm upgrade from $owned replaces task RooIndustriesOptimizationSuite.ProcessRules.")
    'wizard-unchecked'=@('A wizard upgrade whose move did not finish offers no way to open the app')
    'no-worker'=@('Uninstalling the moved install stops the governor it started from the new folder')
}
if(-not $expected.ContainsKey($Arm)){throw ('Unknown arm '+$Arm)}
$lines=@(Get-Content -LiteralPath $Out|ForEach-Object {[string]$_}|Where-Object {$_ -like 'PASS *' -or $_ -like 'FAIL *'})
Write-Output $lines
$red=[Collections.Generic.List[string]]@($lines|Where-Object {$_ -like 'FAIL *'})
$missing=@()
foreach($want in @($expected[$Arm]|Sort-Object Length -Descending)){
    $hit=@($red|Where-Object {$_.StartsWith('FAIL '+$want)})|Select-Object -First 1
    if($null -eq $hit){$missing+=$want}else{[void]$red.Remove($hit)}
}
Write-Output ('Red list of '+$Arm+': '+@($lines|Where-Object {$_ -like 'FAIL *'}).Count+' lines, '+@($expected[$Arm]).Count+' expected')
foreach($want in $missing){Write-Output ('NOT RED: '+$want)}
foreach($extra in $red){Write-Output ('UNEXPECTED: '+$extra)}
if($missing.Count -or $red.Count -or -not $lines.Count){throw ('The red list of '+$Arm+' does not match its expected list')}
