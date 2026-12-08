param([Parameter(Mandatory)][string]$Frame,[string]$ExpectedMachine=$env:ROO_TEST_COMPUTER)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Harness.Common.ps1')
function Restore-FrameFile([string]$Folder,[string]$Created,[string]$Path,[byte[]]$Bytes){
 if([IO.Directory]::Exists((Get-HarnessLongPath $Folder)) -and (Get-HarnessFolderIdentity $Folder).creationTimeFileTimeUtc -ceq $Created -and -not(Test-HarnessPath $Path)){
  $stream=[IO.FileStream]::new((Get-HarnessLongPath $Path),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
  try{$stream.Write($Bytes,0,$Bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
 }
}
if(-not$ExpectedMachine -or $env:COMPUTERNAME -cne $ExpectedMachine){throw 'ExpectedMachine is required and must match.'}
$root=(Get-HarnessPlainPath $Frame).TrimEnd('\')
if($root -cnotmatch '^C:\\RooBuild\\roo-industries-[A-Za-z0-9_-]+-[a-f0-9]{32}$'){throw 'Update frame scope differs'}
if(-not[IO.Directory]::Exists((Get-HarnessLongPath $root))){throw 'Frame is missing; no ledger identity can be verified.'}
for($ancestor=$root;$ancestor;$ancestor=[IO.Path]::GetDirectoryName($ancestor)){
 if((Get-HarnessItem $ancestor).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked update frame ancestry retained'}
 if($ancestor -ieq 'C:\RooBuild'){break}
}
$receipt=[IO.File]::ReadAllText((Get-HarnessLongPath (Join-Path $root 'source\source-verification.json')))|ConvertFrom-Json
$manifestHash=(Get-HarnessFileSha256 (Join-Path $root 'source\source-verification.json')).ToLowerInvariant()
Open-HarnessRun $root $receipt.frameId $manifestHash ''
$teardown=Invoke-HarnessLedger {param($ledger)
Assert-HarnessFrameIdle $root
$entries=@(Get-HarnessEntries|Where-Object {$_.state -in 'active','error'})
if(@($entries|Where-Object {$_.lifetime -eq 'retained' -or $_.kind -eq 'rehearsal-state'}).Count){throw 'Frame has retained recovery evidence; kept.'}
$rootEntry=@($entries|Where-Object {$_.kind -eq 'folder' -and $_.identity.path -ieq $root})
if($rootEntry.Count -ne 1){throw 'Frame root has no unique creation identity; retained.'}
$source=Join-Path $root 'source'
$sourceEntry=@($entries|Where-Object {$_.kind -eq 'folder' -and $_.identity.path -ieq $source})
$sourceRetry=@($entries|Where-Object {$_.state -eq 'error' -and $_.identity.path -and ($_.identity.path -ieq $source -or $_.identity.path.StartsWith($source+'\',[StringComparison]::OrdinalIgnoreCase))}).Count
foreach($expected in $receipt.files.PSObject.Properties){
 $path=Join-Path $source $expected.Name
 if($sourceRetry -and -not[IO.File]::Exists((Get-HarnessLongPath $path))){continue}
 if(-not[IO.File]::Exists((Get-HarnessLongPath $path)) -or (Get-HarnessFileSha256 $path) -ine $expected.Value){throw ('Source file changed; retained: '+$expected.Name)}
}
foreach($item in @(Get-HarnessTree $root)){
 if($item.IsDirectory){
  $known=@($entries|Where-Object {$_.kind -eq 'folder' -and $_.identity.path -ieq $item.FullName}).Count
  $container=@($entries|Where-Object {$_.kind -eq 'folder' -and $_.purpose -ne 'source-frame' -and $item.FullName.StartsWith($_.identity.path+'\',[StringComparison]::OrdinalIgnoreCase)}).Count
  $manifestDirectory=$item.FullName.StartsWith($source+'\',[StringComparison]::OrdinalIgnoreCase) -and @($receipt.files.PSObject.Properties|Where-Object {$_.Name.StartsWith($item.FullName.Substring($source.Length+1).Replace('\','/')+'/',[StringComparison]::OrdinalIgnoreCase)}).Count
  if(-not$known -and -not$container -and -not$manifestDirectory){throw ('Unrecorded frame directory retained; ledger kept: '+$item.FullName)}
  continue
 }
 $path=$item.FullName;$relative=$path.Substring($source.Length+1).Replace('\','/')
 $manifestFile=$path.StartsWith($source+'\',[StringComparison]::OrdinalIgnoreCase) -and ($relative -eq 'source-verification.json' -or $receipt.files.PSObject.Properties[$relative])
 $tracked=@($entries|Where-Object {$_.kind -eq 'file' -and $_.identity.path -ieq $path}).Count
 $container=@($entries|Where-Object {$_.kind -eq 'folder' -and $_.purpose -ne 'source-frame' -and $path.StartsWith($_.identity.path+'\',[StringComparison]::OrdinalIgnoreCase)}).Count
 $journalFile=$path -ieq $script:Harness.LedgerPath -or $path -ieq ($script:Harness.LedgerPath+'.lock')
 if($path -ieq ($script:Harness.LedgerPath+'.previous')){Read-HarnessLedger $path|Out-Null;$journalFile=$true}
 if(-not$manifestFile -and -not$tracked -and -not$container -and -not$journalFile){throw ('Unrecorded frame file retained: '+$path)}
}
[array]::Reverse($entries)
$manifestPath=Join-Path $source 'source-verification.json';$manifestBytes=[IO.File]::ReadAllBytes((Get-HarnessLongPath $manifestPath))
$lease=@($entries|Where-Object {$_.purpose -eq 'host-lease' -or $_.identity.path -ieq 'C:\RooBuild\host-lease.json'})
$held=@($entries|Where-Object {$_.id -cne $rootEntry[0].id -and $_.id -cnotin $lease.id -and ($_.purpose -eq 'source-frame' -or ($_.identity.path -and ($_.identity.path -ieq $source -or $_.identity.path.StartsWith($source+'\',[StringComparison]::OrdinalIgnoreCase))))})
$queue=[Collections.Generic.Queue[object]]::new(@($entries|Where-Object {$_.id -cne $rootEntry[0].id -and $_.id -cnotin $lease.id -and $_.id -cnotin $held.id -and $_.lifetime -ne 'retained'}))
Invoke-HarnessFinish $null @($queue|ForEach-Object {{Remove-HarnessEntry $queue.Dequeue()}})
foreach($entry in $lease){Remove-HarnessEntry $entry}
try{foreach($entry in $held){Remove-HarnessEntry $entry}}catch{Invoke-HarnessFinish $_ @({Restore-FrameFile $source $sourceEntry[0].identity.creationTimeFileTimeUtc $manifestPath $manifestBytes})}
$actual=Get-HarnessFolderIdentity $root
if($actual.creationTimeFileTimeUtc -cne $rootEntry[0].identity.creationTimeFileTimeUtc){throw 'Frame identity changed; retained.'}
$saved=[IO.File]::ReadAllBytes((Get-HarnessLongPath (Get-HarnessLedgerGeneration)))
$final=[Text.Encoding]::UTF8.GetString($saved)|ConvertFrom-Json
$remaining=@(Get-HarnessTree $root)
if(@($remaining|Where-Object {$_.FullName -ine $script:Harness.LedgerPath -and $_.FullName -ine ($script:Harness.LedgerPath+'.previous') -and $_.FullName -ine ($script:Harness.LedgerPath+'.lock')}).Count){throw 'Frame is not empty after cleanup; ledger kept.'}
$final.entries|Where-Object id -CEQ $rootEntry[0].id|ForEach-Object {$_.state='removed'}
if(Test-HarnessPath ($script:Harness.LedgerPath+'.previous')){Read-HarnessLedger ($script:Harness.LedgerPath+'.previous')|Out-Null;[IO.File]::Delete((Get-HarnessLongPath ($script:Harness.LedgerPath+'.previous')))}
[RooIndustriesValidationOwnership.Native]::FileId($script:Harness.LedgerLock.SafeFileHandle)|Out-Null
[RooIndustriesValidationOwnership.Native]::Delete($script:Harness.LedgerLock.SafeFileHandle)
[IO.File]::Delete((Get-HarnessLongPath $script:Harness.LedgerPath))
return @{saved=$saved;final=$final;rootCreated=$rootEntry[0].identity.creationTimeFileTimeUtc}
} -NoWrite
$saved=$teardown.saved;$final=$teardown.final;$script:Harness.ReadOnly=$true
try{[IO.Directory]::Delete((Get-HarnessLongPath $root),$false)}catch{Invoke-HarnessFinish $_ @({Restore-FrameFile $root $teardown.rootCreated $script:Harness.LedgerPath $saved})}
$final|ConvertTo-Json -Depth 60 -Compress
