param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot,
 [string]$OldUrl,[string]$OldSha256,[string]$OldVersion,[string]$NewInstaller,[string]$NewVersion,
 [string]$HandoffProbe,[string]$PayloadHashes,[string]$SignedManifest,[switch]$PreflightOnly,[switch]$MoveAsideExistingState,[string]$RestoreStateId,[switch]$LiveFeed)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Get-HarnessToolPath (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1'))
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\UpgradeRehearsal.State.ps1'))
. (Get-HarnessToolPath (Join-Path $Source 'tools\validation\Update\Invoke-UpdateScenario.ps1')) -Source (Get-HarnessToolPath $Source) -OutRoot (Get-HarnessToolPath $OutRoot) -Scenario seed -EvidenceName 'upgrade-rehearsal' -HelpersOnly -InitialDataRoot (Join-Path (Get-RooIndustriesLocalAppData) 'RooIndustriesOptimizationSuite')
$programs=Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'
$desktop=Join-Path $env:PUBLIC 'Desktop'
$oldLinks=@{folder=(Join-Path $programs 'Roo Industries');app=(Join-Path $programs 'Roo Industries\Roo Industries Optimization Suite.lnk');desktop=(Join-Path $desktop 'Roo Industries Optimization Suite.lnk')}
$newLinks=@{folder=(Join-Path $programs 'Performance Vertex Utility');app=(Join-Path $programs 'Performance Vertex Utility\Performance Vertex Utility.lnk');guide=(Join-Path $programs 'Performance Vertex Utility\Beta tester guide.lnk');uninstall=(Join-Path $programs 'Performance Vertex Utility\Uninstall Performance Vertex Utility.lnk');desktop=(Join-Path $desktop 'Performance Vertex Utility.lnk')}
$uninstallKey='HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{746C4DD8-B7BA-48CD-9FFA-0C378F19368A}_is1'
$script:checks=[Collections.Generic.List[object]]::new()
$script:recording=$null
$script:preset=$null
function Check([string]$name,$observed,[bool]$passed){$script:checks.Add(@{check=$name;status=$(if($passed){'pass'}else{'fail'});observed=$observed});Save 'checks.json' @($script:checks);if(-not$passed){throw ('Check failed: '+$name)}}
function Links($set){$r=@{};foreach($k in $set.Keys){$r[$k]=Test-HarnessPath $set[$k]};$r}
function Target([string]$link){(New-Object -ComObject WScript.Shell).CreateShortcut($link).TargetPath}
function DataFiles{@(if(Test-HarnessPath $data){Get-HarnessTree $data -FilesOnly|Where-Object {(Test-HarnessVisiblePath $_ $data) -and $_.FullName -notlike ($data+'\logs\*') -and $_.FullName -notlike ($data+'\temp\*') -and $_.FullName -notlike ($updates+'\*')}|ForEach-Object {@{path=$_.FullName;sha256=(Get-HarnessFileSha256 $_.LongPath)}}})}
function Setup([string]$file,[string]$arguments,[string]$label){
 Assert-HarnessInstallStart $exe
 $log=Get-HarnessOutputPath $directory ($label+'.log')
 Invoke-RehearsalMutation $stateEntry ('setup:'+ $label) {
  $owned=Start-OwnedProcess -FilePath $file -ArgumentList ($arguments+' /LOG="'+$log+'"') -Purpose $label
  $failure=$null;try{if(-not$owned.process.WaitForExit(600000)){throw ($label+' timed out.')};$code=$owned.process.ExitCode}catch{$failure=$_}finally{Invoke-HarnessFinish $failure @({Stop-HarnessProcess $owned})}
  Check ($label+' exit code 0') @{exitCode=$code;log=$log} ($code -eq 0)
 }
 return $log
}
function Start-Recording{
 $state=[hashtable]::Synchronized(@{stop=$false;x=0;y=0;w=0;h=0;frames=0;error=$null})
 $path=Get-HarnessOutputPath $directory 'update.mjpeg'
 $ps=[PowerShell]::Create()
 $null=$ps.AddScript({param($state,$path)
  Add-Type -AssemblyName System.Drawing
  $codec=[Drawing.Imaging.ImageCodecInfo]::GetImageEncoders()|Where-Object MimeType -EQ 'image/jpeg'
  $quality=[Drawing.Imaging.EncoderParameters]::new(1);$quality.Param[0]=[Drawing.Imaging.EncoderParameter]::new([Drawing.Imaging.Encoder]::Quality,[long]85)
  $out=[IO.FileStream]::new($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
  try{
   while(-not$state.stop){
    if($state.w -gt 0){$bitmap=[Drawing.Bitmap]::new([int]$state.w,[int]$state.h);$graphics=[Drawing.Graphics]::FromImage($bitmap);try{$graphics.CopyFromScreen([int]$state.x,[int]$state.y,0,0,$bitmap.Size);$bitmap.Save($out,$codec,$quality);$state.frames++}finally{$graphics.Dispose();$bitmap.Dispose()}}
    Start-Sleep -Milliseconds 200
   }
  }catch{$state.error=$_.Exception.Message}finally{$out.Dispose()}
 }).AddArgument($state).AddArgument((Get-HarnessLongPath $path))
 $script:recording=@{ps=$ps;handle=$ps.BeginInvoke();state=$state;path=$path}
}
function Follow{$r=$script:window.Current.BoundingRectangle;$s=$script:recording.state;$s.x=[int]$r.X;$s.y=[int]$r.Y;$s.w=[int]$r.Width -band -2;$s.h=[int]$r.Height -band -2}
function Stop-Recording{
 if(-not$script:recording){return}
 $script:recording.state.stop=$true
 try{$script:recording.ps.EndInvoke($script:recording.handle)|Out-Null}finally{$script:recording.ps.Dispose()}
 $recorded=@{path=$script:recording.path;frames=$script:recording.state.frames;intervalMs=200;error=$script:recording.state.error}
 Save 'recording.json' $recorded
 Register-HarnessFile $recorded.path 'recording' 'run'|Out-Null
 $script:recording=$null
 Check 'app-only recording has at least five seconds' $recorded ($recorded.frames -ge 25 -and -not$recorded.error)
}
function PresetData($value){if($null -eq $value){@{exists=$false;type=$null;data=$null}}else{@{exists=$true;type=[int]$value.type;data=[string]$value.bytes}}}
function PresetChoices($selections){(@(@($selections)|Where-Object {$_}|ForEach-Object {$_.settingId+'='+$_.optionId})|Sort-Object) -join ','}
function PresetSame($a,$b){$a.hive -ceq $b.hive -and $a.view -ceq $b.view -and $a.kind -ceq $b.kind -and $a.keyPath -ieq $b.keyPath -and $a.valueName -ieq $b.valueName}
function PresetAt($items,$address){@(@($items)|Where-Object {$_ -and (PresetSame $_.address $address)})}
function PresetUnread($status,$rows){@(@($rows)|Where-Object {$_}|Where-Object {$row=$_;$setting=@(@($status.settings)|Where-Object {$_ -and $_.id -ceq $row.setting});$setting.Count -ne 1 -or $setting[0].supported -ne $true -or $setting[0].error -or @(PresetAt $setting[0].observations $row.address).Count -ne 1}|ForEach-Object setting|Select-Object -Unique)}
function PresetConfigured($status,$rows){@(@($rows)|Where-Object {$_}|Where-Object {$row=$_;@(@($status.settings)|Where-Object {$_ -and $_.id -ceq $row.setting}|ForEach-Object {@($_.configuredChoices)}) -ccontains $row.option})}
function PresetStale($status,$rows){@(@($rows)|Where-Object {$_}|Where-Object {$row=$_;@(@($status.settings)|Where-Object {$_ -and $_.id -ceq $row.setting}|ForEach-Object {PresetAt $_.observations $row.address}|Where-Object {Test-RehearsalSnapshot (PresetData $_.value) $row.original}).Count -ne 1}|ForEach-Object setting|Select-Object -Unique)}
function PresetOwn($profiles){@(@($profiles)|Where-Object {$_ -and $_.id -ceq $script:preset.profileId})}
function PresetFinal($read){if($read){@{values=$read.values;key=(ConvertTo-RehearsalKeyEvidence $read.key);errors=@($read.errors)}}}
function Finish([string]$status,$cleanup,$endState,$verification){
 try{if((Complete-HarnessInvocation $status -Cleanup) -cne $status){$cleanup.Add('The harness recorded this invocation as failed.');$status='fail'}}catch{$cleanup.Add($_.Exception.Message);$status='fail'}
 $endState.invocation=$status;$endState.cleanupErrors=@($cleanup)
 try{Save 'end-state.json' $endState}catch{$cleanup.Add('end-state.json could not be written: '+$_.Exception.Message);return 'fail'}
 if($status -ne 'pass'){return $status}
 try{Save 'restore-verification.json' $verification;return 'pass'}catch{$cleanup.Add('restore-verification.json could not be written: '+$_.Exception.Message)}
 $endState.invocation='fail';$endState.cleanupErrors=@($cleanup)
 try{Save 'end-state.json' $endState}catch{$cleanup.Add('end-state.json could not be written: '+$_.Exception.Message)}
 'fail'
}
function PresetEvidence{
 if(-not$script:preset){return $null};$p=$script:preset;$saved=$stateEntry.metadata.preset
 @{preset=$p.id;profileId=$p.profileId;selections=$p.selections;rejected=$p.rejected;undone=$p.undone;restoredBy=$p.restoredBy;restored=$(if($saved){$saved.restored});stateAsFound=$(if($saved){ConvertTo-RehearsalKeyEvidence $saved.key});stateFinal=(ConvertTo-RehearsalKeyEvidence $p.keyFinal);settings=@(@($p.rows)|ForEach-Object {@{setting=$_.setting;option=$_.option;address=$_.address;desired=$_.desired;original=$_.original;applied=$_.applied;reported=$_.reported;final=$_.final}})}
}
function Test-PresetUndo($plan){
 $changes=@(@($plan.changes)|Where-Object {$_});$rows=@($script:preset.rows)
 if(@(@($plan.selections)|Where-Object {$_}).Count -or @(@($plan.kept)|Where-Object {$_}).Count -or @(@($plan.controls.changes)|Where-Object {$_}).Count -or @(PresetOwn $plan.profiles).Count -or $changes.Count -ne $rows.Count){return $false}
 -not@($rows|Where-Object {$wanted=$_;@($changes|Where-Object {(PresetSame $_.before.address $wanted.address) -and (Test-RehearsalSnapshot (PresetData $_.after) $wanted.original)}).Count -ne 1}).Count
}
function PresetReviewed([string]$path,$printed){
 $bytes=[IO.File]::ReadAllBytes((Get-HarnessLongPath $path))
 $plan=[Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)|ConvertFrom-Json
 if(-not(Test-RehearsalSnapshot $plan $printed)){throw 'The saved preview differs from the plan the host printed; refused.'}
 $sha=[Security.Cryptography.SHA256]::Create();try{$hash=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')}finally{$sha.Dispose()}
 @{path=$path;plan=$plan;hash=$hash}
}
function PresetUndo([string]$name){
 $path=Join-Path $script:preset.root ($name+'-'+[Guid]::NewGuid().ToString('N')+'.json')
 PresetReviewed $path (Core 'tweak-preview' @{profileId=$script:preset.profileId;selections=@();outputPath=$path})
}
function PresetRestore($undo){Core 'tweak-restore' @{previewPath=$undo.path;reviewHash=$undo.hash}|Out-Null;$script:preset.undone=$true}
function PresetCleanup{
 if($script:preset.undone){return}
 if(-not(Test-HarnessPath $uninstallKey) -or -not(Test-HarnessPath $hostExe)){throw 'No installed version answers.'}
 if(@(PresetOwn (Core 'tweak-status' @{}).state.profiles).Count){
  $undo=PresetUndo 'cleanup-undo'
  if(-not(Test-PresetUndo $undo.plan)){throw 'Its Undo plan is not exactly the preset restore.'}
  Invoke-RehearsalMutation $stateEntry 'preset-cleanup-undo' {PresetRestore $undo}
 }
}
$paths=@(foreach($name in 'RooOptimizationSuite','RooIndustriesOptimizationSuite'){Join-Path (Get-RooIndustriesLocalAppData) $name})
$roots=@($paths)
$paths+=@($oldLinks.folder,$oldLinks.desktop,$newLinks.folder,$newLinks.desktop)
if($RestoreStateId){
 Assert-HarnessHostLease
 $entry=@(Get-HarnessEntries|Where-Object {$_.id -ceq $RestoreStateId -and $_.purpose -eq 'upgrade-state' -and $_.state -in 'active','error','restored'})
 if($entry.Count -ne 1){throw 'A unique rehearsal state entry is required.'}
 $recovered=@{};$cleanup=[Collections.Generic.List[string]]::new();$writes=[int]$script:RehearsalValueWrites
 try{Restore-RehearsalRecovery $entry[0] {Test-HarnessPath $uninstallKey} $recovered}catch{$cleanup.Add($_.Exception.Message)}
 $persisted=$entry[0];try{$persisted=Get-HarnessEntryById $entry[0].id}catch{$cleanup.Add($_.Exception.Message)}
 $saved=$persisted.metadata.preset;$final=$recovered.final
 if($saved -and -not$final){$final=Confirm-RehearsalPreset $saved;foreach($reason in $final.errors){$cleanup.Add($reason)}}
 $installed=$(try{Test-HarnessPath $uninstallKey}catch{$cleanup.Add('The installation could not be checked: '+$_.Exception.Message);'not read: '+$_.Exception.Message})
 $restored=[bool]($persisted.metadata.restored -and $persisted.state -ceq 'restored')
 $status=$(if(-not$cleanup.Count -and $restored){'pass'}else{'fail'})
 $status=Finish $status $cleanup @{installedKey=$installed;restored=$restored;preset=$(if($saved){@{restoredBy=$(if([int]$script:RehearsalValueWrites-$writes){'harness'}else{'unchanged'});targets=@($saved.targets);stateAsFound=(ConvertTo-RehearsalKeyEvidence $saved.key);stateFinal=(ConvertTo-RehearsalKeyEvidence $final.key);final=(PresetFinal $final)}})} @{restored=$persisted.metadata.restored;stateId=$persisted.id;preset=(PresetFinal $final)}
 if($status -ne 'pass'){throw ('Rehearsal restoration is not complete. '+($cleanup -join '; '))}
 return
}
$asFound=@{installedVersion=$(if(Test-HarnessPath $uninstallKey){Version}else{$null});installExists=(Test-HarnessPath $install);paths=@($paths|ForEach-Object {Get-RehearsalPathState $_});tasks=@(Get-RehearsalTasks);markers=(Get-RehearsalMarkers $roots)}
Save 'as-found.json' $asFound
$canInstall=-not($asFound.installedVersion -or $asFound.installExists -or @($asFound.paths|Where-Object exists).Count -or $asFound.tasks.Count -or $asFound.markers.values.Count)
Save 'preflight.json' @{canInstall=$canInstall;installerStarted=$false;moveAsideRequested=[bool]$MoveAsideExistingState;handoffOnly=$false;feedDownloadTested=$false}
if($PreflightOnly){
 foreach($row in $asFound.paths){Assert-RehearsalPathState $row $row.path}
 $after=@{paths=@($paths|ForEach-Object {Get-RehearsalPathState $_});tasks=@(Get-RehearsalTasks);markers=(Get-RehearsalMarkers $roots)}
 Save 'preflight-after.json' $after
 Check 'preflight leaves file hashes, tasks and registration unchanged' $after ((Test-RehearsalTasks $after.tasks $asFound.tasks) -and (Test-RehearsalSnapshot $after.markers $asFound.markers))
 Complete-HarnessInvocation 'pass' -Cleanup|Out-Null;return
}
if(-not$canInstall -and -not$MoveAsideExistingState){throw 'Existing app state retained. The rehearsal requires an empty installation, data roots, product tasks and shortcuts.'}
if($asFound.installedVersion -or $asFound.installExists){throw 'An existing installation is never moved or uninstalled; retained.'}
Assert-RehearsalRecordClear (Get-RehearsalCurrentSid)
Assert-HarnessHostLease
Assert-NoForeignInstance $exe
if(-not$OldUrl -or $OldSha256 -notmatch '^[a-fA-F0-9]{64}$' -or -not$OldVersion -or -not$NewInstaller -or -not$NewVersion -or -not$HandoffProbe -or -not$PayloadHashes -or -not$SignedManifest){throw 'Old release identity, candidate, payload hashes, verification probe and signed manifest are required.'}
$env:ROO_HARNESS_NONCE=$nonce
$feed=[IO.File]::ReadAllText((Get-HarnessLongPath (Join-Path $Source 'tools\release\update-feed.txt'))).Trim()
$verification=Get-HarnessOutputPath $directory 'signed-input.json'
Invoke-HarnessProcess $HandoffProbe ('"'+$SignedManifest+'" "'+$feed+'" '+$OldVersion+' "'+$verification+'" "'+$NewInstaller+'"') 'verify-signed-input'|Out-Null
Register-HarnessFile $verification 'result' 'run'|Out-Null;$verified=Read-HarnessResult $verification $nonce
Check 'candidate signature and installer verified before mutation' $verified ($verified.result.Kind -eq 2 -and $verified.result.Release.Version -ceq $NewVersion -and $verified.file.Verified)
$oracle=[IO.File]::ReadAllText((Get-HarnessLongPath $PayloadHashes))|ConvertFrom-Json;if($oracle.data){$oracle=$oracle.data}
$sha=Get-HarnessFileSha256 $NewInstaller
if($oracle.installerSha256 -ine $sha -or -not@($oracle.files).Count){throw 'Payload list belongs to another installer or is empty.'}
foreach($file in $oracle.files){if($file.path -notmatch '^[A-Za-z0-9_][A-Za-z0-9_./ -]*$' -or $file.path -match '(^|/)\.\.(/|$)' -or $file.sha256 -notmatch '^[a-fA-F0-9]{64}$'){throw 'Invalid payload path or hash.'}}
$installParent=Split-Path $install -Parent
$paths+=@($(if(Test-HarnessPath $installParent){$install}else{$installParent}))
if(@(Get-HarnessEntries|Where-Object {$_.purpose -eq 'upgrade-state' -and $_.state -in 'active','error'}).Count){throw 'Restore the earlier rehearsal journal before starting another run.'}
$script:defender=Get-HarnessDefender
Check 'Defender real-time and behavior monitoring are on' $script:defender ($script:defender.realTime -and $script:defender.behavior)
$stateEntry=Save-RehearsalState $paths $roots $exe
Save 'state-journal.json' @{stateId=$stateEntry.id;ledger=$script:Harness.LedgerPath;paths=$stateEntry.metadata.paths}
$status='fail';$installAttempted=$false;$pending=$null;$runError=$null;$old=$null;$oldApp=$null;$oldRelease=$null
try{
 Suspend-RehearsalState $stateEntry
 Initialize-RehearsalRoots $stateEntry $data
 $selected=Get-RooIndustriesLocalDataRoot -LocalData (Get-RooIndustriesLocalAppData)
 Check 'the product selects the rehearsal data root' @{selected=$selected;expected=$data} ($selected -ieq $data)
 Initialize-HarnessCache $updates @($NewVersion)
 $downloads=Join-Path $directory 'download';New-HarnessDirectory $downloads 'download' 'run'|Out-Null
 $old=Join-Path $downloads ([IO.Path]::GetFileName(([uri]$OldUrl).AbsolutePath))
 [Net.ServicePointManager]::SecurityProtocol=[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
 Invoke-WebRequest -UseBasicParsing -Uri $OldUrl -OutFile (Get-HarnessToolPath $old)
 Check 'published old installer has the signed SHA-256' @{path=$old;sha256=(Get-HarnessFileSha256 $old)} ((Get-HarnessFileSha256 $old) -ieq $OldSha256)
 $installAttempted=$true
 Setup $old '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /TASKS="desktopicon"' 'install-old'|Out-Null
 $before=@{version=Version;key=(Get-ItemProperty $uninstallKey|Select-Object DisplayName,DisplayVersion,InstallLocation,Publisher);old=(Links $oldLinks);new=(Links $newLinks);oldTarget=(Target $oldLinks.app);oldDesktopTarget=(Target $oldLinks.desktop);newTarget=(Target $newLinks.app);newDesktopTarget=(Target $newLinks.desktop)}
 Save 'old-installed.json' $before
 Check 'old version installed with its shortcuts' $before ($before.version -ceq $OldVersion -and (($before.old.app -and $before.old.desktop -and $before.oldTarget -ieq $exe -and $before.oldDesktopTarget -ieq $exe) -or ($before.new.app -and $before.new.desktop -and $before.newTarget -ieq $exe -and $before.newDesktopTarget -ieq $exe)))
 Start-RehearsalApp $stateEntry;Settings
 if($LiveFeed){$current=WaitStatus ('Version '+$NewVersion+' is ready to install') 150}else{$current=WaitStatus 'You have the latest version' 90}
 Shot 'before-old-settings'
 Check 'old app reads the expected live feed' @{status=$current;pid=$script:app.Id;liveDownload=[bool]$LiveFeed} ($current -ceq $(if($LiveFeed){'Version '+$NewVersion+' is ready to install'}else{'You have the latest version'}))
 StopApp
 $ruleRoot=Join-Path $data 'process-rules'
 $fixture=Join-Path $directory 'PerformanceVertexRehearsalGame.exe';Copy-HarnessFile (Join-Path $env:SystemRoot 'System32\PING.EXE') $fixture 'rehearsal-process' 'run'|Out-Null
 $process=Start-OwnedProcess -FilePath $fixture -ArgumentList '-t 127.0.0.1' -Purpose rehearsal-process;$failure=$null
 try{
  $operation=Join-Path $data ('operations\rehearsal-'+$nonce)
  [IO.Directory]::CreateDirectory((Get-HarnessLongPath $operation))|Out-Null
  $preview=Join-Path $operation 'preview.json';$journal=Join-Path $operation 'journal.json'
  $originalPriority=(Core 'process-status' @{processId=$process.Identity.pid}).controls.cpuPriority.value
  Core 'process-preview' @{processId=$process.Identity.pid;controls=@{cpuPriority='BelowNormal'};outputPath=$preview}|Out-Null
  Core 'process-apply' @{previewPath=$preview;reviewHash=(Get-HarnessFileSha256 $preview);journalPath=$journal}|Out-Null
  $appliedPriority=(Core 'process-status' @{processId=$process.Identity.pid}).controls.cpuPriority.value
  Core 'process-restore' @{journalPath=$journal;acceptEarlierVersion=$true}|Out-Null
  $restoredPriority=(Core 'process-status' @{processId=$process.Identity.pid}).controls.cpuPriority.value
  Check 'owned probe applies and restores its priority' @{original=$originalPriority;applied=$appliedPriority;restored=$restoredPriority} ($appliedPriority -ceq 'BelowNormal' -and $restoredPriority -ceq $originalPriority)
 }catch{$failure=$_}finally{Invoke-HarnessFinish $failure @({Stop-HarnessProcess $process})}
 $presetRoot=Join-Path $data ('operations\rehearsal-preset-'+$nonce);$presetProfile='upgrade-rehearsal-'+$nonce;$rejected=[Collections.Generic.List[object]]::new();$chosen=$null
 $oldStatus=Core 'tweak-status' @{};Assert-RehearsalStateClear $oldStatus.state 'The old version''s tweak-status state';Assert-RehearsalRecordClear (Get-RehearsalCurrentSid)
 $owned=@(@(@($oldStatus.state.profiles)|Where-Object {$_ -and $_.id -cne $presetProfile}|ForEach-Object {@($_.claims)})+@($oldStatus.state.held)|Where-Object {$_}|ForEach-Object {if($_.target){$_.target}else{$_.original}})
 $catalogPath=Join-Path $install 'backend\catalogs\windows-tweaks.json';$catalog=[IO.File]::ReadAllText((Get-HarnessLongPath $catalogPath))|ConvertFrom-Json
 $options=[hashtable]::new([StringComparer]::Ordinal);foreach($setting in @($catalog.settings)){foreach($option in @($setting.options)){$options[$setting.id+'|'+$option.id]=$option}}
 $listed=@(@($catalog.presets)|Where-Object {$_ -and @($_.selections).Count -and -not@(@($_.selections)|Where-Object {$option=$options[$_.settingId+'|'+$_.optionId];-not$option -or @(@($option.controls)|Where-Object {$_}).Count -or -not@(@($option.changes)|Where-Object {$_}).Count -or @(@($option.changes)|Where-Object {$_.address.hive -cne 'CurrentUser' -or $_.address.view -cne 'Registry64' -or $_.address.kind -cne 'value' -or $null -eq $_.dword -or $_.value -or $_.token -or $_.bits -or $_.selector -or $_.formula}).Count}).Count})
 foreach($offer in $listed){
  $candidate=$offer.id
  $unoffered=@(foreach($choice in @($offer.selections)){$found=@(@($oldStatus.settings)|Where-Object {$_ -and $_.id -ceq $choice.settingId});if($found.Count -ne 1 -or $found[0].supported -ne $true -or @($found[0].availableChoices) -cnotcontains $choice.optionId){'Setting '+$choice.settingId+' is not offered on this PC: '+$(if($found.Count -eq 1 -and $found[0].error){$found[0].error}else{'it has no option '+$choice.optionId+'.'})}})
  if($unoffered.Count){$rejected.Add(@{preset=$candidate;reason=$unoffered[0]});continue}
  $preview=Join-Path $presetRoot ($candidate+'.json')
  try{$reviewed=PresetReviewed $preview (Core 'tweak-preview' @{profileId=$presetProfile;presetId=$candidate;outputPath=$preview})}catch{$rejected.Add(@{preset=$candidate;reason=$_.Exception.Message});continue}
  $plan=$reviewed.plan
  $mine=@(@($plan.profiles)|Where-Object {$_ -and $_.id -ceq $presetProfile});$changes=@(@($plan.changes)|Where-Object {$_})
  $others=$owned+@(@($plan.profiles)|Where-Object {$_ -and $_.id -cne $presetProfile}|ForEach-Object {@($_.claims)}|Where-Object {$_}|ForEach-Object {$_.target})
  $rows=@(foreach($claim in @(@($mine)|ForEach-Object {@($_.claims)}|Where-Object {$_})){$claimed=$claim.target.address;@{setting=$claim.settingId;option=$claim.optionId;keyExists=$claim.target.keyExists;address=@{hive=$claimed.hive;view=$claimed.view;kind=$claimed.kind;keyPath=$claimed.keyPath;valueName=$claimed.valueName};desired=(PresetData $claim.desired);original=(PresetData (PresetAt @($changes|ForEach-Object {$_.before}) $claimed|Select-Object -First 1).value)}})
  $reason=if(@(@($plan.dataLoss)|Where-Object {$_}).Count){'Applying it loses data: '+(@(@($plan.dataLoss)|Where-Object {$_}) -join ' ')}elseif(@(@($plan.skipped)|Where-Object {$_}).Count){'Skips settings this PC cannot use.'}elseif($mine.Count -ne 1 -or @(@($mine[0].controls)|Where-Object {$_}).Count -or @(@($plan.controls.changes)|Where-Object {$_}).Count -or -not$rows.Count){'Not a registry-only preset.'}elseif(@($rows|Where-Object {$_.address.hive -cne 'CurrentUser' -or $_.address.view -cne 'Registry64' -or $_.address.kind -cne 'value' -or -not$_.keyExists -or -not$_.desired.exists}).Count){'Touches more than existing current-user values.'}elseif(@($rows|Where-Object {@(PresetAt $others $_.address).Count}).Count){'Another Windows settings profile owns one of its values.'}elseif(@($rows|Where-Object {@(PresetAt @($changes|ForEach-Object {$_.before}) $_.address).Count -ne 1}).Count -or $changes.Count -ne $rows.Count){'This PC already has some of its values.'}elseif(@(PresetUnread $oldStatus $rows).Count){'The old version could not read one of its settings.'}elseif(@(PresetConfigured $oldStatus $rows).Count){'The old version already reports one of its options as applied.'}else{$null}
  if($reason){$rejected.Add(@{preset=$candidate;reason=$reason});continue}
  $chosen=@{id=$candidate;preview=$preview;hash=$reviewed.hash;rows=$rows;selections=(PresetChoices $plan.selections)};break
 }
 $named=[ordered]@{};foreach($known in 'explorer-details','gaming.show-file-extensions.14.disabled','gaming.show-hidden-files.18.disabled'){$named[$known]=@(@($catalog.presets)|Where-Object {$_}|ForEach-Object id) -ccontains $known}
 $untried=@($catalog.presets).Count-$rejected.Count-$(if($chosen){1}else{0})
 $selection=@{catalog=@{sha256=(Get-HarnessFileSha256 $catalogPath);presets=@($catalog.presets).Count;named=$named};chosen=$(if($chosen){$chosen.id});rejected=@($rejected);untried=$untried}
 try{Check 'a preset the installed version offers qualifies here' $selection ($null -ne $chosen)}catch{if($chosen){throw};throw ('No preset the installed version offers qualifies here. '+(@($rejected|ForEach-Object {$_.preset+': '+$_.reason}) -join ' ')+' '+$untried+' more set something other than current-user DWORD values.')}
 $live=@(foreach($row in $chosen.rows){@{setting=$row.setting;address=$row.address;reviewed=$row.original;read=(Read-RehearsalPresetValue $row.address)}})
 Check 'the registry holds the originals the old version reviewed' @{settings=$live} (-not@($live|Where-Object {-not(Test-RehearsalSnapshot $_.reviewed $_.read)}).Count)
 $script:preset=@{id=$chosen.id;profileId=$presetProfile;root=$presetRoot;selections=$chosen.selections;rows=$chosen.rows;rejected=@($rejected);undone=$false;restoredBy=$null}
 Save-RehearsalPreset $stateEntry (New-RehearsalPreset (Get-RehearsalCurrentSid) @(@($chosen.rows)|ForEach-Object {@{address=$_.address;original=$_.original;applied=$_.desired}}))
 Invoke-RehearsalMutation $stateEntry 'preset-apply' {Core 'tweak-apply' @{previewPath=$chosen.preview;reviewHash=$chosen.hash}}
 foreach($row in @($script:preset.rows)){$row.applied=Read-RehearsalPresetValue $row.address}
 Save 'preset-applied.json' (PresetEvidence)
 Check 'old version applies the preset to current-user values' (PresetEvidence) (-not@(@($script:preset.rows)|Where-Object {-not(Test-RehearsalSnapshot $_.applied $_.desired) -or (Test-RehearsalSnapshot $_.applied $_.original)}).Count)
 $rule=@{schemaVersion=1;ruleId=([Guid]::NewGuid().ToString('N'));owner=@{machine=$env:COMPUTERNAME;userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value};name='Upgrade rehearsal';enabled=$false;matchMode='path';executablePath=$fixture;executableHash=$null;cpuSelection=$null;controls=@{cpuPriority='BelowNormal'}}
 $savedRule=Core 'rule-save' @{policyRoot=$ruleRoot;rule=$rule}
 $seed=@(DataFiles);Save 'seed-preservation.json' @{files=$seed;ruleId=$savedRule.ruleId;journal=$journal}
 Check 'saved rule and genuine undo history seeded' @{files=$seed.Count;rule=$savedRule.ruleId;journal=$journal} ($savedRule.ruleId -and (Test-HarnessPath $journal) -and @($seed|Where-Object {$_.path -like '*\rules\*'}).Count -gt 0)
 $folder=Join-Path $updates $NewVersion
 $candidate=Join-Path $folder ('RooIndustries-OptimizationSuite-'+$NewVersion+'-setup.exe')
 if($LiveFeed){
  Check 'old app downloaded the signed live installer' @{path=$candidate;sha256=(Get-HarnessFileSha256 $candidate);bytes=(Get-HarnessItem $candidate).Length} ((Get-HarnessFileSha256 $candidate) -ieq $sha -and (Get-HarnessItem $candidate).Length -eq (Get-HarnessItem $NewInstaller).Length)
  Save 'live-download.json' @{feedDownloadTested=$true;primed=$false;path=$candidate;sha256=$sha}
 }else{
  New-HarnessDirectory $folder 'candidate-ota-cache' 'retained'|Out-Null
  Copy-HarnessFile $NewInstaller $candidate 'candidate-ota-cache' 'retained'|Out-Null
  Copy-HarnessFile $SignedManifest (Join-Path $folder 'manifest.json') 'candidate-signed-manifest' 'retained'|Out-Null
 }
 Start-RehearsalApp $stateEntry;Settings;$ready=WaitStatus ('Version '+$NewVersion+' is ready to install') 15
 Check 'old app accepts signed candidate' @{status=$ready} ($ready -ceq ('Version '+$NewVersion+' is ready to install'))
 Shot 'before-old-ready';$oldApp=$script:owned;$oldRelease=@{version=$OldVersion;images=@($install,$old)};Set-HarnessOldReleaseEnd $oldRelease $oldApp $candidate
 Click 'UpdateInstallButton';WaitFor {ById 'PrimaryButton'} 10 'Install confirmation'|Out-Null
 Start-Recording;Follow;WaitFor {$script:recording.state.frames -ge 15} 30 'three seconds of recording before Install'|Out-Null
 $script:appLogCursor=Get-ShippedLogCursor (Join-Path $data 'logs\app.log');Set-HarnessOldReleaseEnd $oldRelease -Press;$script:installPressed=[DateTime]::UtcNow;Start-ProcessTrace -Anchor $oldApp|Out-Null
 $script:recording.state.w=0;Start-Sleep -Milliseconds 300
 Assert-HarnessInstallStart $exe;Activate (ById 'PrimaryButton')
 $setup=WaitFor {@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -ieq $candidate}|ForEach-Object {Test-OwnedDescendant ([int]$_.ProcessId) -Ancestor $oldApp -PassThru})|Select-Object -First 1} 30 'owned update setup'
 $script:setupReceipts.Add($setup)
 $pendingPath=Join-Path $updates 'pending-install.json'
 $pending=[IO.File]::ReadAllText((Get-HarnessLongPath $pendingPath))|ConvertFrom-Json;Save 'pending-install-observed.json' $pending
 Check 'real updater pending record matches both versions' $pending ($pending.fromVersion -ceq $OldVersion -and $pending.toVersion -ceq $NewVersion -and $pending.logPath -ieq (Join-Path $updates ('install-'+$NewVersion+'.log')))
 if(-not$script:app.WaitForExit(30000)){throw 'Owned app did not close for update.'};if($script:app.ExitCode -ne 0){throw ('The app ended with exit code 0x'+$script:app.ExitCode.ToString('X8')+' instead of 0 when it closed for the update')}
 $script:owned=$null;$script:app=$null;$script:window=$null;$script:launchAfter=$script:installPressed
 Attach;Follow;Settings;$updated=WaitStatus ('Updated to version '+$NewVersion) 120;$shown=$script:recording.state.frames;WaitFor {$script:recording.state.frames -ge $shown+15} 30 'three seconds of recording after the update'|Out-Null;Stop-Recording;Shot 'after-new-settings'
 Check 'new version relaunched with the updated banner' @{status=$updated;pid=$script:app.Id;path=$script:app.Path} ($updated -ceq ('Updated to version '+$NewVersion) -and $script:app.Path -ieq $exe)
 Check 'pending record consumed' @{exists=(Test-HarnessPath $pendingPath)} (-not(Test-HarnessPath $pendingPath))
 $gone=CacheAbsentWithin $NewVersion;Check 'installed update cache removed' $gone $gone.absent
 $after=@{version=Version;key=(Get-ItemProperty $uninstallKey|Select-Object DisplayName,DisplayVersion,InstallLocation,Publisher);old=(Links $oldLinks);new=(Links $newLinks);newTarget=(Target $newLinks.app);desktopTarget=(Target $newLinks.desktop)}
 Save 'new-installed.json' $after
 Check 'same install entry and folder under the new name' @{before=$before.key;after=$after.key} ($after.version -ceq $NewVersion -and $after.key.DisplayName -ceq 'Performance Vertex Utility' -and $after.key.InstallLocation -ieq $before.key.InstallLocation)
 Check 'old shortcuts removed' $after.old (-not($after.old.folder -or $after.old.app -or $after.old.desktop))
 Check 'new shortcuts point at the same app' $after ($after.new.folder -and $after.new.app -and $after.new.guide -and $after.new.uninstall -and $after.new.desktop -and $after.newTarget -ieq $exe -and $after.desktopTarget -ieq $exe)
 $now=@{};foreach($file in DataFiles){$now[$file.path]=$file.sha256}
 $missing=@($seed|Where-Object {-not$now.ContainsKey($_.path)}|ForEach-Object path)
 $changed=@($seed|Where-Object {$now.ContainsKey($_.path) -and $now[$_.path] -ine $_.sha256}|ForEach-Object path)
 Check 'data folder files kept' @{asFound=$seed.Count;missing=$missing;changed=$changed} ($missing.Count -eq 0 -and $changed.Count -eq 0)
 $setupLog=[IO.File]::ReadAllText((Get-HarnessLongPath $pending.logPath))
 $errors=@($setupLog -split "`n"|Where-Object {$_ -match '(?i)\berror\b|\bexception\b' -and $_ -notmatch '^\d{4}-\d{2}-\d{2} .*?\s+(Dest filename|Source filename): '})
 Check 'update setup log has no errors' $errors ($errors.Count -eq 0)
 $rows=@($oracle.files|ForEach-Object {$p=Join-Path $install $_.path;@{path=$_.path;match=([IO.File]::Exists((Get-HarnessLongPath $p)) -and (Get-HarnessFileSha256 $p) -ieq $_.sha256)}})
 Check 'installed files match the new build' @{files=$rows.Count;mismatches=@($rows|Where-Object {-not$_.match}|ForEach-Object path)} ($rows.Count -gt 0 -and @($rows|Where-Object {-not$_.match}).Count -eq 0)
 $rules=@(Core 'rules-list' @{policyRoot=$ruleRoot});Check 'saved rule still readable' $rules (@($rules|Where-Object ruleId -CEQ $savedRule.ruleId).Count -eq 1)
 Click 'UpdateCheckButton';$live=WaitStatus 'You have the latest version' 60;Shot 'after-live-check'
 Check 'new version treats the live feed as current' @{status=$live} ($live -ceq 'You have the latest version')
 Save 'app-log.json' @{log=(Read-ShippedLog $script:appLogCursor)}
 $presetStatus=Core 'tweak-status' @{};$kept=@(PresetOwn $presetStatus.state.profiles)
 foreach($row in @($script:preset.rows)){$setting=@(@($presetStatus.settings)|Where-Object {$_ -and $_.id -ceq $row.setting});$seen=@(if($setting.Count -eq 1){PresetAt $setting[0].observations $row.address});$row.reported=@{configured=@(if($setting.Count -eq 1){@($setting[0].configuredChoices)|Where-Object {$_}});value=$(if($seen.Count -eq 1){PresetData $seen[0].value}else{'unreported'});current=(Read-RehearsalPresetValue $row.address)}}
 $undo=PresetUndo 'undo';$offered=Test-PresetUndo $undo.plan
 $reported=-not@(@($script:preset.rows)|Where-Object {@($_.reported.configured) -cnotcontains $_.option -or -not(Test-RehearsalSnapshot $_.reported.value $_.applied) -or -not(Test-RehearsalSnapshot $_.reported.current $_.applied)}).Count
 $selections=$(if($kept.Count -eq 1){PresetChoices $kept[0].selections})
 $unread=@(PresetUnread $presetStatus $script:preset.rows)
 Check 'new version reports the preset still applied with Undo offered' @{profiles=$kept.Count;selections=$selections;expected=$script:preset.selections;undoOffered=$offered;unread=$unread;settings=(PresetEvidence).settings} ($kept.Count -eq 1 -and $selections -ceq $script:preset.selections -and $reported -and $offered -and -not$unread.Count)
 Invoke-RehearsalMutation $stateEntry 'preset-undo' {PresetRestore $undo}
 $presetAfter=Core 'tweak-status' @{}
 $asFound=Confirm-RehearsalPreset $stateEntry.metadata.preset;$rows=@($script:preset.rows);for($i=0;$i -lt $rows.Count;$i++){$rows[$i].final=$asFound.values[$i]}
 $held=@(@($presetAfter.state.held)+@($presetAfter.state.controls)|Where-Object {$_})
 $left=@(@($presetAfter.state.profiles)|Where-Object {$_}).Count
 $configured=@(PresetConfigured $presetAfter $script:preset.rows|ForEach-Object setting);$unread=@(PresetUnread $presetAfter $script:preset.rows);$stale=@(PresetStale $presetAfter $script:preset.rows)
 Check 'new version Undo restores every original value' @{profiles=$left;held=$held.Count;configured=$configured;unread=$unread;stale=$stale;settings=(PresetEvidence).settings} ($left -eq 0 -and $held.Count -eq 0 -and -not$configured.Count -and -not$unread.Count -and -not$stale.Count -and -not$asFound.errors.Count)
 $status='pass'
}catch{$runError=$_.Exception.Message;throw}finally{
 $cleanup=[Collections.Generic.List[string]]::new()
 if($runError){$cleanup.Add($runError)}
 try{Stop-Recording}catch{$cleanup.Add($_.Exception.Message)}
 try{StopApp}catch{$cleanup.Add($_.Exception.Message)}
 foreach($process in @($script:setupReceipts)){try{Stop-HarnessProcess $process}catch{$cleanup.Add($_.Exception.Message)}}
 $teardown=@{early=0;late=0;undone=[bool]$script:preset.undone;restoredBy=$null;errors=$cleanup}
 try{Invoke-RehearsalTeardown $stateEntry {Test-HarnessPath $uninstallKey} {if($installAttempted){Setup (Join-Path $install 'unins000.exe') '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' 'uninstall'|Out-Null}} $teardown {if($script:preset){try{PresetCleanup}finally{$teardown.undone=[bool]$script:preset.undone}}}}catch{$cleanup.Add($_.Exception.Message)}
 try{$stateEntry=Get-HarnessEntryById $stateEntry.id}catch{$cleanup.Add($_.Exception.Message)}
 $final=$teardown.final
 if($script:preset){
  $script:preset.restoredBy=$teardown.restoredBy
  if(-not$final){$final=Confirm-RehearsalPreset $stateEntry.metadata.preset;foreach($reason in $final.errors){$cleanup.Add($reason)}}
  $rows=@($script:preset.rows);for($i=0;$i -lt $final.values.Count;$i++){$rows[$i].final=$final.values[$i]};$script:preset.keyFinal=$final.key
 }
 try{if(-not$oldRelease){$oldRelease=@{version=$OldVersion;images=@($install,$old)}};Set-HarnessOldReleaseEnd $oldRelease $oldApp $candidate;$defender=Compare-HarnessDefender $script:defender $oldRelease;Save 'defender.json' $defender;$script:checks.Add(@{check='no Defender detection from the new version';status=$(if($defender.failures.Count){'fail'}else{'pass'});observed=@{oldVersion=$defender.oldVersion;failures=$defender.failures}});Save 'checks.json' @($script:checks);foreach($reason in $defender.failures){$cleanup.Add($reason)}}catch{$cleanup.Add('Defender could not be read: '+$_.Exception.Message)}
 $installed=$(try{Test-HarnessPath $uninstallKey}catch{$cleanup.Add('The installation could not be checked: '+$_.Exception.Message);'not read: '+$_.Exception.Message})
 $installExists=$(try{Test-HarnessPath $install}catch{$cleanup.Add('The installation folder could not be checked: '+$_.Exception.Message);'not read: '+$_.Exception.Message})
 $restored=[bool]($stateEntry.metadata.restored -and $stateEntry.state -ceq 'restored')
 if($cleanup.Count -or -not$restored){$status='fail'}
 $proof=$null
 if($status -eq 'pass'){try{$proof=@{restored=$true;stateId=$stateEntry.id;paths=@($paths|ForEach-Object {Get-RehearsalPathState $_});markers=(Get-RehearsalMarkers $roots);tasks=@(Get-RehearsalTasks);archives=$stateEntry.metadata.paths.generated;preset=(PresetFinal $final)}}catch{$cleanup.Add($_.Exception.Message);$status='fail'}}
 $status=Finish $status $cleanup @{installedKey=$installed;installExists=$installExists;restored=$restored;preset=(PresetEvidence)} $proof
 if($status -ne 'pass'){throw ('Upgrade rehearsal failed; see checks.json and end-state.json. '+($cleanup -join '; '))}
}
