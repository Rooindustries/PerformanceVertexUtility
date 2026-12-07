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
        'An upgrade move replaces every task family uninstall removes, apart from timer startup, which it refreshes in place'
        'Uninstall lists every scheduled task name the app can register, current and earlier'
        'The upgrade moves a custom install folder with a file a standard user added to the protected default and names the reason'
        'Moved install: only administrators can change the install folder'
        "The silent upgrade of an install on an exFAT drive ends installed under the protected default"
        "The silent upgrade closes the old app that was open in on an exFAT drive and starts only the new one"
        "The silent upgrade drops the old session records of the install on an exFAT drive and names them"
        "The silent upgrade from on an exFAT drive replaces task Performance Vertex Utility Saved Launch Settings"
        "The silent upgrade from on an exFAT drive replaces task Roo Industries Protected Session"
        "The silent upgrade from on an exFAT drive replaces task RooIndustriesOptimizationSuite.ProcessRules."
        "The silent upgrade from on an exFAT drive replaces task RooIndustriesOptimizationSuite.ProcessRules."
        "The silent upgrade from on an exFAT drive points the protected session request at the new folder"
        "The silent upgrade from on an exFAT drive points the timer startup of another Windows user at the new folder"
        "The silent upgrade from on an exFAT drive rewrites the timer startup of a Windows user with an earlier and a current data folder once and leaves the earlier folder alone"
        'The exfat cases finish'
        'The move cases finish'
        "The clm upgrade of an install $owned ends installed under the protected default"
        "The clm upgrade closes the old app that was open in $owned and starts only the new one"
        "The clm upgrade drops the old session records of the install $owned and names them"
        "The clm upgrade suspends the governors of both Windows users in the old folder $owned"
        "The clm upgrade from $owned replaces task Performance Vertex Utility Saved Launch Settings"
        "The clm upgrade from $owned replaces task Roo Industries Protected Session"
        "The clm upgrade from $owned replaces task RooIndustriesOptimizationSuite.ProcessRules."
        "The clm upgrade from $owned replaces task RooIndustriesOptimizationSuite.ProcessRules."
        'The clm cases finish'
        foreach($what in $listing,$register,$replace,$receipt){Cut $what}
        "When $register during a move, that task stays disabled at the old folder and every task already replaced is enabled at the new folder"
        "When $replace during a move, that task stays disabled at the old folder and every task already replaced is enabled at the new folder"
        'When the timer startup receipt cannot be written during a move, the new script is in place and the receipt still names the old one'
        'A move refused at a protected default with a file a standard user owns names the reason and keeps the old governor suspended'
        'Retrying the move after the default was cleared ends installed under the protected default'
        'A move whose task replacement fails partway leaves the old task disabled at the old folder and does not finish'
        'A retry after a failed task replacement replaces the old task from the new folder and finishes the move'
        'Uninstalling the moved install stops the governor it started from the new folder'
        'The rollback cases finish'
    )
    'move-skipped'=@("The silent upgrade of an install $owned ends installed under the protected default","The silent upgrade closes the old app that was open in $owned","The silent upgrade drops the old session records of the install $owned","The silent upgrade suspends the governors of both Windows users in the old folder $owned","The silent upgrade from $owned replaces task RooIndustriesOptimizationSuite.ProcessRules.","The silent upgrade from $owned replaces task RooIndustriesOptimizationSuite.ProcessRules.","The silent upgrade from $owned replaces task Performance Vertex Utility Saved Launch Settings","The silent upgrade from $owned replaces task Roo Industries Protected Session","The silent upgrade from $owned points the protected session request at the new folder","The silent upgrade from $owned points the timer startup of another Windows user at the new folder",'The move cases finish')
    'protectable-ignored'=@('The upgrade of a clean earlier custom install succeeds','The upgrade of a folder others could change drops its old session records unread','Upgraded install: only administrators can change the install folder','Upgraded install: a standard user cannot add planted.txt','Upgraded install: a standard user cannot add setup\planted.txt','Upgraded install: a standard user cannot add backend\state\planted.txt')
    'records-carried'=@(PerMode {param($m,$l)"The $m upgrade drops the old session records of the install $l"})
    'close-skipped'=@('The silent upgrade closes the old app','The updater upgrade closes the old app')
    'task-left'=@(PerMode {param($m,$l)"The $m upgrade from $l replaces task Performance Vertex Utility Saved Launch Settings"}; "The silent upgrade drops the old session records of the install $owned","The updater upgrade drops the old session records of the install $junction","The wizard upgrade drops the old session records of the install $owned","The updater upgrade closes the old app that was open in $junction","The wizard upgrade from $owned offers to open the app on its last page")
    'timer-one-profile'=@(PerMode {param($m,$l)"The $m upgrade from $l points the timer startup of another Windows user at the new folder";"The $m upgrade from $l rewrites the timer startup of a Windows user with an earlier and a current data folder once";"After the $m upgrade from $l a stale timer receipt next to the new script is rewritten"})
    'moved-kept'=@('Uninstalling an install whose move did not finish forgets the folder it moved from')
    'scheduler-family-skipped'=@("The clm upgrade from $owned replaces task Roo Industries Protected Session","The clm upgrade from $owned points the protected session request at the new folder","The clm upgrade drops the old session records of the install $owned")
    'retry-clean'=@('A cancelled retry of an unfinished move removes the recovery task','A failed retry of an unfinished move removes the recovery task')
    'parity-dropped'=@('An upgrade move replaces every task family uninstall removes')
    'second-root'=@(PerMode {param($m,$l)"The $m upgrade from $l points the timer startup of another Windows user at the new folder";"The $m upgrade from $l rewrites the timer startup of a Windows user with an earlier and a current data folder once";"After the $m upgrade from $l a timer startup script that matches neither its receipt nor the new script is refused and kept";"After the $m upgrade from $l a stale timer receipt next to the new script is rewritten"}; "The silent upgrade drops the old session records of the install $owned","The updater upgrade drops the old session records of the install $junction","The wizard upgrade drops the old session records of the install $owned","The updater upgrade closes the old app that was open in $junction","The wizard upgrade from $owned offers to open the app on its last page")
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
