function Invoke-ShippedPresetRoundTrip([string]$Scripts,[string]$State,[string]$Preset,[scriptblock]$WhileApplied){
 $generation=[Guid]::NewGuid().ToString('N')
 $journal=Join-Path $State ($Preset+'\process-profile-apply.json')
 $backup=Join-Path $State ($Preset+'\process-profile-backups\'+$generation+'\backup.json')
 Write-RooIndustriesOperationJson @{path=$backup;generation=$generation} $journal
 $result=[ordered]@{apply=$null;restore=$null;mismatches=@()}
 try{
  $result.apply=(& (Join-Path $Scripts 'Apply-ProcessProfile.ps1') -ConfirmApply -Preset $Preset -RecoveryJournal $journal -RecoveryGeneration $generation)|ConvertFrom-Json
  if(@($result.apply.errors).Count){throw ('Apply-ProcessProfile: '+($result.apply.errors|ConvertTo-Json -Depth 10 -Compress))}
  if(-not$result.apply.backup.location){throw 'Background fixture Apply saved no originals.'}
  & $WhileApplied $result.apply
 }finally{
  if(Test-Path -LiteralPath $backup){
   $result.restore=(& (Join-Path $Scripts 'Restore-ProcessProfileBackup.ps1') -BackupPath $backup -ConfirmApply)|ConvertFrom-Json
   foreach($snapshot in @(([IO.File]::ReadAllText($backup)|ConvertFrom-Json).snapshots)){
    $live=Get-RooIndustriesProcessControlState ([int]$snapshot.processId) $null
    if(-not$live.exists -or -not(Test-RooIndustriesProcessStartTime $snapshot.processStartTimeUtc $live.startTimeUtc)){continue}
    foreach($field in 'PriorityClass','AffinityMask','IoPriority','MemoryPriority'){
     $original=$snapshot.('original'+$field)
     if($null -ne $original -and [string]$live.$field -cne [string]$original){$result.mismatches+=@(@{processId=$snapshot.processId;processName=$snapshot.processName;field=$field;expected=$original;observed=$live.$field})}
    }
   }
   if(@($result.restore.errors).Count -or $result.mismatches.Count){throw ('Restore left live process settings changed: '+(@{errors=@($result.restore.errors);mismatches=$result.mismatches}|ConvertTo-Json -Depth 10 -Compress))}
  }
 }
 return [pscustomobject]$result
}
