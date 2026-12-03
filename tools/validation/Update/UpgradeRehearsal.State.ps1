function ConvertTo-RehearsalValue($Value){
 if($null -eq $Value){return $null}
 if($Value -is [string] -or $Value.GetType().IsValueType){return $Value}
 if($Value -is [Collections.IDictionary] -or $Value -is [pscustomobject]){
  $result=[ordered]@{};$names=[string[]]@($(if($Value -is [Collections.IDictionary]){$Value.Keys}else{$Value.PSObject.Properties.Name}));[Array]::Sort($names,[StringComparer]::Ordinal)
  foreach($name in $names){$result[$name]=ConvertTo-RehearsalValue $Value.$name}
  return $result
 }
 if($Value -is [Collections.IEnumerable] -and $Value -isnot [string]){return ,@(foreach($item in $Value){ConvertTo-RehearsalValue $item})}
 return $Value
}
function Test-RehearsalSnapshot($Expected,$Actual){
 (ConvertTo-Json -InputObject (ConvertTo-RehearsalValue $Expected) -Depth 60 -Compress) -ceq (ConvertTo-Json -InputObject (ConvertTo-RehearsalValue $Actual) -Depth 60 -Compress)
}
function Get-RehearsalPathState([string]$Path){
 $exists=Test-HarnessPath $Path
 $rows=@(if($exists){
  $items=@(Get-HarnessItem $Path -Force)
  if($items[0].IsDirectory){$items+=@(Get-HarnessTree $Path)}
  foreach($item in $items){
   if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw ('Linked rehearsal state retained: '+$item.FullName)}
   $security=if($env:OS -eq 'Windows_NT'){$acl=if($item.IsDirectory){[IO.Directory]::GetAccessControl((Get-HarnessLongPath $item.FullName))}else{[IO.File]::GetAccessControl((Get-HarnessLongPath $item.FullName))};$acl.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]'Access,Owner,Group')}else{''}
   @{relative=$item.FullName.Substring($Path.Length);directory=$item.IsDirectory;attributes=[int]$item.Attributes;created=[IO.File]::GetCreationTimeUtc((Get-HarnessLongPath $item.FullName)).Ticks;written=[IO.File]::GetLastWriteTimeUtc((Get-HarnessLongPath $item.FullName)).Ticks;security=$security;sha256=$(if(-not$item.IsDirectory){Get-HarnessFileSha256 $item.FullName}else{''})}
  }
 })
 @{path=$Path;exists=$exists;items=@($rows|Sort-Object {$_.relative})}
}
function Assert-RehearsalPathState($Expected,[string]$Path){
 $actual=Get-RehearsalPathState $Path
 if($actual.exists -ne $Expected.exists -or -not(Test-RehearsalSnapshot @($Expected.items|Sort-Object {$_.relative}) $actual.items)){throw ('Rehearsal state hash or metadata mismatch; retained: '+$Path)}
}
function Move-RehearsalPath([string]$From,[string]$To){
 if(Test-HarnessPath $To){throw ('Rehearsal destination exists; retained: '+$To)}
 if([IO.Path]::GetDirectoryName($From) -ine [IO.Path]::GetDirectoryName($To)){throw 'Rehearsal moves must stay in the same directory.'}
 if((Get-HarnessItem $From -Force).IsDirectory){[IO.Directory]::Move((Get-HarnessLongPath $From),(Get-HarnessLongPath $To))}else{[IO.File]::Move((Get-HarnessLongPath $From),(Get-HarnessLongPath $To))}
}
function Get-RehearsalTaskService{$service=New-Object -ComObject Schedule.Service;$service.Connect();return $service}
function Get-RehearsalAccountSid([string]$User){
 try{return [Security.Principal.SecurityIdentifier]::new($User).Value}catch [ArgumentException]{return ([Security.Principal.NTAccount]::new($User).Translate([Security.Principal.SecurityIdentifier])).Value}
}
function Get-RehearsalCurrentSid{[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
function ConvertTo-RehearsalAclView([string]$Text,[switch]$Ordered){
 $flags=[Text.StringBuilder]::new();$aces=[Collections.Generic.List[string]]::new();$depth=0;$quoted=$false;$start=0
 for($i=0;$i -lt $Text.Length;$i++){
  $c=$Text[$i]
  if($quoted){if($c -eq '"'){$quoted=$false};continue}
  if($c -eq '"'){if($depth -eq 0){return $null};$quoted=$true}
  elseif($c -eq '('){if($depth -eq 0){$start=$i};$depth++}
  elseif($c -eq ')'){$depth--;if($depth -lt 0){return $null};if($depth -eq 0){$aces.Add($Text.Substring($start,$i-$start+1))}}
  elseif($depth -eq 0){if($aces.Count){return $null};$null=$flags.Append($c)}
 }
 if($depth -or $quoted){return $null}
 $list=$aces.ToArray()
 if(-not$Ordered -or -not@($list|Where-Object {$_.Substring(1).Split(';')[0] -cin 'D','OD','XD'}).Count){[Array]::Sort($list,[StringComparer]::Ordinal)}
 @{flags=($flags.ToString() -creplace 'AI','');aces=$list}
}
function ConvertTo-RehearsalSecurityView([string]$Sddl){
 $parts=@{};$key=$null;$depth=0;$quoted=$false;$text=[Text.StringBuilder]::new()
 for($i=0;$i -lt $Sddl.Length;$i++){
  $c=$Sddl[$i]
  if(-not$quoted -and $depth -eq 0 -and $i+1 -lt $Sddl.Length -and $Sddl[$i+1] -eq ':' -and 'O','G','D','S' -ccontains [string]$c -and -not$parts.ContainsKey([string]$c)){if($key){$parts[$key]=$text.ToString()}elseif($text.Length){return @{raw=$Sddl}};$key=[string]$c;$parts[$key]='';$null=$text.Clear();$i++;continue}
  if($quoted){if($c -eq '"'){$quoted=$false}}elseif($c -eq '"'){$quoted=$true}elseif($c -eq '('){$depth++}elseif($c -eq ')'){$depth--}
  $null=$text.Append($c)
 }
 if(-not$key){return @{raw=$Sddl}}
 $parts[$key]=$text.ToString()
 $view=@{owner=$parts['O'];group=$parts['G'];dacl=$(if($parts.ContainsKey('D')){ConvertTo-RehearsalAclView $parts['D'] -Ordered});sacl=$(if($parts.ContainsKey('S')){ConvertTo-RehearsalAclView $parts['S']})}
 if(($parts.ContainsKey('D') -and -not$view.dacl) -or ($parts.ContainsKey('S') -and -not$view.sacl)){return @{raw=$Sddl}}
 $view
}
function ConvertTo-RehearsalTaskView($Row){
 $document=[xml]::new();$document.PreserveWhitespace=$true;$document.LoadXml($Row.xml)
 foreach($node in @($document.SelectNodes('//*'))+@(,$document)){if($node.SelectSingleNode('*')){foreach($space in @($node.ChildNodes|Where-Object {'Whitespace','SignificantWhitespace' -contains [string]$_.NodeType})){$null=$node.RemoveChild($space)}}}
 $names=[Xml.XmlNamespaceManager]::new($document.NameTable);$names.AddNamespace('t','http://schemas.microsoft.com/windows/2004/02/mit/task')
 $registration=@($document.SelectNodes('/t:Task/t:RegistrationInfo/t:SecurityDescriptor',$names));$read=ConvertTo-RehearsalSecurityView $Row.security
 if($registration.Count -eq 1){$descriptor=ConvertTo-RehearsalSecurityView $registration[0].InnerText;$null=$registration[0].ParentNode.RemoveChild($registration[0])}else{$descriptor=$read}
 foreach($element in @($document.SelectNodes('//*'))){if(-not$element.HasChildNodes){$element.IsEmpty=$true}}
 @{name=$Row.name;folder=$Row.folder;xml=$document.OuterXml;security=$read;registration=$descriptor;enabled=[bool]$Row.enabled;user=$Row.user;logonType=$Row.logonType}
}
function Test-RehearsalTasks($Expected,$Actual){
 $view={@(@($args[0])|Where-Object {$_}|Sort-Object {$_.folder},{$_.name}|ForEach-Object {ConvertTo-RehearsalTaskView $_})}
 Test-RehearsalSnapshot (& $view $Expected) (& $view $Actual)
}
function Get-RehearsalTaskRow($Saved,$Current){@{name=$Saved.name;folder=$Saved.folder;xml=$Current.Xml;security=$Current.GetSecurityDescriptor(7);enabled=$Current.Enabled;user=$Saved.user;logonType=$Saved.logonType}}
function Get-RehearsalTasks{
 $service=Get-RehearsalTaskService
 @(Get-ScheduledTask|Where-Object {$_.TaskName -match '^(RooIndustriesOptimizationSuite|RooOptimizationSuite)\.|^Roo Protected Session |^Roo Industries Protected Session |^RooIndustries\.Timer\.'}|ForEach-Object {
  if($_.TaskPath -cne '\'){throw 'A product task outside the Task Scheduler root folder cannot be preserved; retained.'}
  $task=$service.GetFolder($_.TaskPath).GetTask($_.TaskName)
  if($task.State -notin 1,3){throw 'A product task is running, queued or has an unknown state; retained.'}
  $principal=$task.Definition.Principal
  if($principal.LogonType -notin 3,5){throw 'A product task needs credentials; retained.'}
  if($principal.LogonType -eq 3 -and (Get-RehearsalAccountSid $principal.UserId) -cne (Get-RehearsalCurrentSid)){throw 'A product task belongs to another account; retained.'}
  @{name=$_.TaskName;folder=$_.TaskPath;xml=$task.Xml;security=$task.GetSecurityDescriptor(7);enabled=$task.Enabled;user=$principal.UserId;logonType=[int]$principal.LogonType}
 })
}
function Get-RehearsalMarkers([string[]]$Roots,[switch]$All){
 $keys=@('SOFTWARE\RooIndustries','SOFTWARE\RooIndustries\OptimizationSuite','SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots')
 $parents=@(foreach($path in $keys){$key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($path);try{@{path=$path;exists=($null -ne $key)}}finally{if($key){$key.Dispose()}}})
 $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($keys[-1])
 try{
  $values=@(if($key){foreach($name in $key.GetValueNames()){
   if($All -or @($Roots|Where-Object {$name -ieq $_ -or $name.StartsWith($_+'|',[StringComparison]::OrdinalIgnoreCase) -or $name.StartsWith($_+'\',[StringComparison]::OrdinalIgnoreCase)}).Count){
    @{name=$name;kind=[string]$key.GetValueKind($name);value=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)}
   }
  }})
  @{parents=$parents;values=@($values|Sort-Object {$_.name})}
 }finally{if($key){$key.Dispose()}}
}
function Remove-RehearsalMarker([string]$Name){
 $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots',$true)
 try{if($key){$key.DeleteValue($Name,$false)}}finally{if($key){$key.Dispose()}}
}
function Set-RehearsalMarker($Value){
 $key=[Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots')
 try{
  $kind=[Microsoft.Win32.RegistryValueKind][Enum]::Parse([Microsoft.Win32.RegistryValueKind],$Value.kind);$data=$Value.value
  if($kind -eq 'QWord'){$data=[long]$data}elseif($kind -eq 'DWord'){$data=[int]$data}elseif($kind -in 'Binary','None'){$data=[byte[]]$data}elseif($kind -eq 'MultiString'){$data=[string[]]$data}
  $key.SetValue($Value.name,$data,$kind)
 }finally{$key.Dispose()}
}
function Remove-RehearsalEmptyMarkerParent([string]$Path){
 $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Path)
 try{$empty=$key -and $key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0}finally{if($key){$key.Dispose()}}
 if($empty){[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($Path,$false)}
}
function Assert-RehearsalBoundary([string[]]$Roots){
 $all=Get-RehearsalMarkers $Roots -All;$scoped=Get-RehearsalMarkers $Roots
 if(-not(Test-RehearsalSnapshot $all $scoped)){throw 'A foreign protected root cannot be preserved; retained.'}
 foreach($value in $scoped.values){if($value.kind -notin 'String','ExpandString','MultiString','Binary','None','DWord','QWord'){throw 'Unsupported protected-folder value kind; retained.'}}
}
function Set-RehearsalJournal($Entry,$State,[switch]$Restored){
 Invoke-HarnessLedger {param($ledger)
  $row=@($ledger.entries|Where-Object id -CEQ $Entry.id);if($row.Count -ne 1){throw 'Rehearsal journal is missing.'}
  $row[0].metadata=$State;if($Restored){$row[0].state='restored'}
 }|Out-Null
 if($Restored){$Entry.state='restored'}
}
function Invoke-RehearsalMutation($Entry,[string]$Name,[scriptblock]$Action){
 $state=$Entry.metadata
 if($state -isnot [Collections.IDictionary] -and -not$state.PSObject.Properties['operations']){$state|Add-Member operations @()}
 $operation=@($state.operations|Where-Object name -CEQ $Name)
 if(-not$operation.Count){$operation=@(@{name=$Name;complete=$false});$state.operations=@($state.operations)+$operation}
 if($operation[0].complete){return}
 Set-RehearsalJournal $Entry $state
 Invoke-HarnessCheckpoint ($Name+':before-mutation')
 & $Action|Out-Null
 Invoke-HarnessCheckpoint ($Name+':after-mutation')
 $operation[0].complete=$true;Set-RehearsalJournal $Entry $state
}
function Save-RehearsalState([string[]]$Paths,[string[]]$Roots,[string[]]$Folders,[string[]]$Setups){
 Assert-RehearsalBoundary $Roots
 $tasks=@(Get-RehearsalTasks)
 $pathsState=@(foreach($path in $Paths){
  for($ancestor=$path;$ancestor;$ancestor=[IO.Path]::GetDirectoryName($ancestor)){
   if((Test-HarnessPath $ancestor) -and ((Get-HarnessItem $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Linked rehearsal ancestry retained.'}
  }
  $saved=$path+'.rehearsal-'+$script:Harness.Nonce;$generated=$path+'.rehearsal-output-'+$script:Harness.Nonce;$staging=$path+'.rehearsal-owned-'+$script:Harness.Nonce
  if((Test-HarnessPath $saved) -or (Test-HarnessPath $generated) -or (Test-HarnessPath $staging)){throw 'Rehearsal archive exists; retained.'}
  @{before=(Get-RehearsalPathState $path);saved=$saved;generated=$generated;staging=$staging;claim=$null;movePlanned=$false;archivePlanned=$false;output=$null}
 })
 $state=@{paths=$pathsState;roots=$Roots;folders=@($Folders);setups=@($Setups);temp=[IO.Path]::GetTempPath();tasks=$tasks;markers=(Get-RehearsalMarkers $Roots);taskFolder=('\PerformanceVertexRehearsal_'+$script:Harness.Nonce);operations=@();started=$false;outputsReady=$false;generatedMarkers=$null;restored=$false}
 Add-HarnessEntry 'rehearsal-state' @{path=$script:Harness.Root} 'upgrade-state' 'retained' $state
}
function Suspend-RehearsalState($Entry){
 $state=$Entry.metadata
 Assert-RehearsalBoundary $state.roots
 if(-not(Test-RehearsalTasks $state.tasks (Get-RehearsalTasks)) -or -not(Test-RehearsalSnapshot $state.markers (Get-RehearsalMarkers $state.roots))){throw 'Product state changed before suspension; retained.'}
 foreach($row in $state.paths){Assert-RehearsalPathState $row.before $row.before.path}
 $state.started=$true;Set-RehearsalJournal $Entry $state
 $service=Get-RehearsalTaskService
 if($state.tasks.Count){Invoke-RehearsalMutation $Entry 'task-folder' {$null=$service.GetFolder('\').CreateFolder($state.taskFolder.Trim('\'),$null)}}
 for($i=0;$i -lt $state.tasks.Count;$i++){
  $task=$state.tasks[$i];$backupName='original-'+$i;$folder=$service.GetFolder($task.folder)
  $current=$folder.GetTask($task.name)
  if($current.State -in 2,4 -or -not(Test-RehearsalTasks @($task) @(Get-RehearsalTaskRow $task $current))){throw 'Product task changed after review; retained.'}
  Invoke-RehearsalMutation $Entry ('task-backup:'+ $i) {
   $backup=$service.GetFolder($state.taskFolder);$null=$backup.RegisterTask($backupName,$task.xml,58,$task.user,$null,$task.logonType,$task.security)
   if($backup.GetTask($backupName).Enabled){throw 'Task archive is enabled; retained.'}
  }
  Invoke-RehearsalMutation $Entry ('task-delete:'+ $i) {$folder.DeleteTask($task.name,0)}
 }
 for($i=0;$i -lt $state.paths.Count;$i++){
  $row=$state.paths[$i]
  if($row.before.exists){$row.movePlanned=$true;Invoke-RehearsalMutation $Entry ('root-move:'+ $i) {Move-RehearsalPath $row.before.path $row.saved;Assert-RehearsalPathState $row.before $row.saved}}
 }
 for($i=0;$i -lt $state.markers.values.Count;$i++){$value=$state.markers.values[$i];Invoke-RehearsalMutation $Entry ('marker-hide:'+ $i) {Remove-RehearsalMarker $value.name}}
}
function Get-RehearsalRootIdentity([string]$Path){
 $item=Get-HarnessItem $Path -Force
 if(-not$item.IsDirectory -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Generated root identity changed; retained.'}
 if($env:OS -eq 'Windows_NT'){
  $handle=[RooIndustriesValidationOwnership.Native]::CreateFile((Get-HarnessLongPath $Path),[uint32]2147483648,7,[IntPtr]::Zero,3,0x02200000,[IntPtr]::Zero)
  try{return [RooIndustriesValidationOwnership.Native]::FileId($handle)}finally{$handle.Dispose()}
 }
 return (& stat -c '%d:%i:%W' -- $Path)
}
function Initialize-RehearsalRoots($Entry,[string]$ActiveRoot){
 $state=$Entry.metadata
 if($ActiveRoot -and $ActiveRoot -notin $state.roots){throw 'The active data root is outside the saved rehearsal scope.'}
 for($i=0;$i -lt $state.paths.Count;$i++){
  $row=$state.paths[$i]
  if($row.before.path -notin $state.roots){continue}
  if($ActiveRoot -and $row.before.path -ine $ActiveRoot){continue}
  Invoke-RehearsalMutation $Entry ('root-prepare:'+ $i) {
   if(Test-HarnessPath $row.staging){throw 'Generated staging root exists without an identity; retained.'}
   if($env:OS -eq 'Windows_NT'){
    $security=[Security.AccessControl.DirectorySecurity]::new();$security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'));$security.SetAccessRuleProtection($true,$false)
    $inherit=[Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    foreach($sid in @('S-1-5-18','S-1-5-32-544','S-1-3-4',(Get-RehearsalCurrentSid))){
     $rights=[Security.AccessControl.FileSystemRights]$(if($sid -in 'S-1-5-18','S-1-5-32-544'){'FullControl'}else{'ReadAndExecute,Synchronize'})
     $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),$rights,$inherit,[Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Allow))
    }
    [IO.DirectoryInfo]::new((Get-HarnessLongPath $row.staging)).Create($security)
   }else{[IO.Directory]::CreateDirectory((Get-HarnessLongPath $row.staging))|Out-Null}
   $row.claim=Get-RehearsalRootIdentity $row.staging
  }
  Invoke-RehearsalMutation $Entry ('root-claim:'+ $i) {Move-RehearsalPath $row.staging $row.before.path}
 }
}
function Test-RehearsalLocation($Row,$State,[long]$Start){
 $separator=[IO.Path]::DirectorySeparatorChar
 foreach($folder in @(@($State.folders)|Where-Object {$_})){
  $prefix=$folder.TrimEnd('\','/')+$separator
  if($Row.image.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -or $Row.command.IndexOf($prefix,[StringComparison]::OrdinalIgnoreCase) -ge 0){return $true}
 }
 if(-not$State.temp -or [IO.Path]::GetExtension($Row.image) -ine '.tmp' -or [IO.Path]::GetFileNameWithoutExtension($Row.image) -notin @($State.setups)){return $false}
 $folder=[IO.Path]::GetDirectoryName($Row.image)
 if([IO.Path]::GetFileName($folder) -notlike 'is-*.tmp' -or ([IO.Path]::GetDirectoryName($folder)+$separator) -ine ($State.temp.TrimEnd('\','/')+$separator) -or -not(Test-HarnessPath $folder)){return $false}
 [long](Get-HarnessFolderIdentity $folder).creationTimeFileTimeUtc -ge $Start
}
function Get-RehearsalWriters($Entry,$Entries,$Live){
 $invocations=@(Invoke-HarnessLedger {param($ledger) @($ledger.invocations)} -NoWrite)
 $invocation=@($invocations|Where-Object nonce -CEQ $Entry.nonce)
 if($invocation.Count -ne 1){throw 'The run that changed this state is not in the ledger; teardown stopped; retained.'}
 $start=([DateTime]$invocation[0].startedAtUtc).ToFileTimeUtc()
 $current=@($invocations|Where-Object {$_.nonce -ceq $script:Harness.Nonce -and $_.trace})
 $traced=$(if($current.Count -eq 1){([DateTime]$current[0].trace.subscribedAtUtc).ToFileTimeUtc()}else{[long]::MaxValue})
 $rows=@{}
 foreach($process in @($Live)){$rows[[int]$process.ProcessId]=@{pid=[int]$process.ProcessId;parent=[int]$process.ParentProcessId;born=$(if($process.CreationDate){$process.CreationDate.ToUniversalTime().ToFileTimeUtc()}else{[long]::MaxValue});name=$process.Name;image=[string]$process.ExecutablePath;command=[string]$process.CommandLine;proof=$null;doubt=$null}}
 $harness=@{};$harness[$PID]=$true
 for($row=$rows[$PID];$row;$row=$up){$harness[$row.pid]=$true;$up=$rows[$row.parent];if(-not$up -or $harness.ContainsKey($up.pid) -or $up.born -ge $row.born){break}}
 $receipts=@($Entries|Where-Object {$_.kind -eq 'process' -and $_.nonce -ceq $Entry.nonce -and $_.metadata.platform -ne 'linux'})
 $events=@($Entries|Where-Object {$_.kind -eq 'trace' -and $_.nonce -in $Entry.nonce,$script:Harness.Nonce})
 $owned={param($row)
  if($null -ne $row.proof){return $row.proof}
  $row.proof='';$up=$rows[$row.parent]
  if(@($receipts|Where-Object {[int]$_.identity.pid -eq $row.pid -and [Math]::Abs([long]$_.identity.creationTimeFileTimeUtc-$row.born) -le 10}).Count){$row.proof='receipt'}
  elseif(-not$harness.ContainsKey($row.pid) -and (Test-RehearsalLocation $row $Entry.metadata $start)){$row.proof='location'}
  elseif($up -and $up.born -lt $row.born -and (& $owned $up)){$row.proof='parent'}
  $row.proof
 }
 $run=@{};foreach($receipt in $receipts){$run[[int]$receipt.identity.pid]=$true}
 foreach($row in @($rows.Values)){if(& $owned $row){$run[$row.pid]=$true}}
 do{$grew=$false;foreach($event in $events){if($run.ContainsKey([int]$event.identity.parentProcessId) -and -not$run.ContainsKey([int]$event.identity.processId)){$run[[int]$event.identity.processId]=$true;$grew=$true}}}while($grew)
 $doubt={param($row)
  if($null -ne $row.doubt){return $row.doubt}
  $row.doubt='';$up=$rows[$row.parent]
  if($row.born -lt $start -or $harness.ContainsKey($row.pid) -or (& $owned $row)){return ''}
  if($up -and $up.born -lt $row.born){$row.doubt=& $doubt $up}
  elseif($run.ContainsKey($row.parent)){$row.doubt='parent'}
  elseif($row.born -ge $traced -and -not@($events|Where-Object {[int]$_.identity.processId -eq $row.pid -and [int]$_.identity.parentProcessId -eq $row.parent}).Count){$row.doubt='unrecorded'}
  $row.doubt
 }
 foreach($row in @($rows.Values)){if($row.born -ge $start -and -not$harness.ContainsKey($row.pid) -and ((& $owned $row) -or (& $doubt $row))){$row}}
}
function New-RehearsalReceipt($Row){
 $process=Get-Process -Id $Row.pid -ErrorAction SilentlyContinue
 $receipt=$(if($process){New-OwnedProcess $process})
 if(-not$receipt -or [Math]::Abs([long]$receipt.Identity.creationTimeFileTimeUtc-$Row.born) -gt 10){return $null}
 Add-HarnessEntry 'process' $receipt.Identity 'writer' 'invocation' @{ownershipProof=@{kind=$Row.proof}}
}
function Stop-RehearsalWriters($Entry){
 for($pass=1;;$pass++){
  Receive-ProcessTrace
  $entries=@(Get-HarnessEntries);$live=@(Get-CimInstance Win32_Process)
  $stop=@($entries|Where-Object {$_.kind -eq 'process' -and $_.nonce -ceq $Entry.nonce -and $_.lifetime -ne 'runner' -and $_.state -in 'active','error' -and $_.identity.pid -ne $PID}|ForEach-Object id)
  $writers=@(Get-RehearsalWriters $Entry $entries $live);$owned=@($writers|Where-Object {$_.proof})
  foreach($row in $owned){
   $mine=@($entries|Where-Object {$_.kind -eq 'process' -and $_.nonce -in $Entry.nonce,$script:Harness.Nonce -and [int]$_.identity.pid -eq $row.pid -and [Math]::Abs([long]$_.identity.creationTimeFileTimeUtc-$row.born) -le 10})
   $held=@($mine|Where-Object state -In 'active','error')
   if($held.Count){$stop+=@($held|ForEach-Object id)}
   elseif($mine.Count){throw ('Writer process '+$row.pid+' ('+$row.name+') remains; teardown stopped; retained.')}
   else{$receipt=New-RehearsalReceipt $row;if($receipt){$stop+=@($receipt.id)}}
  }
  $stop=@($stop|Select-Object -Unique)
  foreach($id in $stop){
   $process=Get-HarnessEntryById $id
   try{Invoke-RehearsalMutation $Entry ('writer-stop:'+ $id) {Remove-HarnessEntry $process}}catch{throw ('Owned '+$process.purpose+' writer (process '+$process.identity.pid+') may still be running: '+$_.Exception.Message+' Teardown stopped; retained.')}
  }
  $names=@($writers|ForEach-Object {[string]$_.pid+' ('+$_.name+')'})
  if($stop.Count -or $owned.Count){if($pass -ge 40){throw ('Writers were still running after 40 rounds of stops: '+($names -join ', ')+'. Teardown stopped; retained.')};continue}
  $doubt=@($writers|Where-Object {$_.doubt -eq 'parent'}|ForEach-Object {[string]$_.pid+' ('+$_.name+')'})
  if($doubt.Count){throw ('Live processes with no proof of ownership may descend from this run: '+($doubt -join ', ')+'. Teardown stopped; retained.')}
  if(-not$names.Count){return}
  if($pass -ge 40){throw ('Live processes started during the run have no start record: '+($names -join ', ')+'. Teardown stopped; retained.')}
  Start-Sleep -Milliseconds 250
 }
}
function Start-RehearsalApp($Entry){
 $index=@($Entry.metadata.operations|Where-Object {$_.name -like 'app-start:*'}).Count
 Invoke-RehearsalMutation $Entry ('app-start:'+ $index) {Launch}
}
function Save-RehearsalOutputs($Entry){
 Invoke-RehearsalMutation $Entry 'outputs-record' {
  foreach($row in $Entry.metadata.paths){
   if($row.claim -and (Test-HarnessPath $row.before.path) -and (Get-RehearsalRootIdentity $row.before.path) -cne $row.claim){throw 'Generated root was replaced; retained.'}
   $row.output=Get-RehearsalPathState $row.before.path
  }
  $Entry.metadata.outputsReady=$true
 }
}
function Assert-RehearsalRestored($Entry){
 if($Entry.metadata.preset){Assert-RehearsalPreset $Entry.metadata.preset}
 foreach($row in $Entry.metadata.paths){Assert-RehearsalPathState $row.before $row.before.path}
 $saved=$Entry.metadata.markers
 if(-not(Test-RehearsalSnapshot @{parents=$saved.parents;values=@($saved.values|Sort-Object {$_.name})} (Get-RehearsalMarkers $Entry.metadata.roots))){throw 'Protected-folder registration restore differs; retained.'}
 if(-not(Test-RehearsalTasks $Entry.metadata.tasks (Get-RehearsalTasks))){throw 'Restored product tasks differ; retained.'}
}
function Assert-RehearsalAccount($Entry){
 $preset=$Entry.metadata.preset
 if($preset -and (Get-RehearsalCurrentSid) -cne $preset.sid){throw ('The rehearsal changed Windows settings for account '+$preset.sid+'. Run recovery as that account; nothing was changed.')}
}
function Repair-RehearsalPreset($Entry){
 $Entry=Get-HarnessEntryById $Entry.id;Assert-RehearsalAccount $Entry
 Stop-RehearsalWriters $Entry
 if(-not$Entry.metadata.preset){return 0}
 $written=Restore-RehearsalPreset $Entry
 $state=$Entry.metadata;$state.preset.restored=$true;Set-RehearsalJournal $Entry $state
 return $written
}
function Invoke-RehearsalTeardown($Entry,[scriptblock]$Installed,[scriptblock]$Uninstall,$Result,[scriptblock]$ProductUndo={}){
 $start=@([int]$script:RehearsalValueWrites,[int]$script:RehearsalKeyWrites);$mark=$null
 try{
  Stop-RehearsalWriters $Entry
  try{& $ProductUndo}catch{$Result.errors.Add('Product Undo was not used: '+$_.Exception.Message)}
  if($Entry.metadata.preset){$null=Restore-RehearsalPreset $Entry}
  $mark=@([int]$script:RehearsalValueWrites,[int]$script:RehearsalKeyWrites)
  if(& $Installed){try{& $Uninstall}catch{$Result.errors.Add($_.Exception.Message)}}
  $null=Repair-RehearsalPreset $Entry
  if(& $Installed){throw 'Test installation remains; keep archives and restore only after it is removed.'}
  Save-RehearsalOutputs (Get-HarnessEntryById $Entry.id)
  Restore-RehearsalState $Entry
 }finally{
  $early=$(if($null -eq $mark){@([int]$script:RehearsalValueWrites,[int]$script:RehearsalKeyWrites)}else{$mark})
  $Result.early=$early[0]-$start[0]+$(if($Result.undone){0}else{$early[1]-$start[1]})
  $Result.late=$(if($null -eq $mark){0}else{[int]$script:RehearsalValueWrites+[int]$script:RehearsalKeyWrites-$mark[0]-$mark[1]})
  $Result.restoredBy=$(if($Result.early -or $Result.late){'harness'}elseif($Result.undone){'product'}else{'unchanged'})
  if($Result.early){$Result.errors.Add('The harness made '+$Result.early+' restore write(s) before the uninstall; the product Undo did not restore them.')}
  if($Result.late){$Result.errors.Add('The harness made '+$Result.late+' preset repair write(s) after the uninstall.')}
 }
}
function Restore-RehearsalRecovery($Entry,[scriptblock]$Installed){
 $Entry=Get-HarnessEntryById $Entry.id
 if($Entry.metadata.preset -and -not($Entry.metadata.restored -and $Entry.state -eq 'restored')){$null=Repair-RehearsalPreset $Entry}
 if(& $Installed){throw 'Remove only the ledger-owned test installation before restoring; retained.'}
 Restore-RehearsalState $Entry
}
function Restore-RehearsalState($Entry){
 $Entry=Get-HarnessEntryById $Entry.id;$state=$Entry.metadata
 Assert-RehearsalAccount $Entry
 if($state.restored -and $Entry.state -eq 'restored'){Assert-RehearsalRestored $Entry;return}
 if($state.started){
  $null=Repair-RehearsalPreset $Entry
  $Entry=Get-HarnessEntryById $Entry.id;$state=$Entry.metadata
  Restore-RehearsalPaths $Entry
  if(-not$state.generatedMarkers){$state.generatedMarkers=Get-RehearsalMarkers $state.roots;Set-RehearsalJournal $Entry $state}
  for($i=0;$i -lt $state.generatedMarkers.values.Count;$i++){$value=$state.generatedMarkers.values[$i];Invoke-RehearsalMutation $Entry ('marker-remove:'+ $i) {Remove-RehearsalMarker $value.name}}
  for($i=0;$i -lt $state.markers.values.Count;$i++){$value=$state.markers.values[$i];Invoke-RehearsalMutation $Entry ('marker-restore:'+ $i) {Set-RehearsalMarker $value}}
  $parents=@($state.markers.parents);[array]::Reverse($parents)
  for($i=0;$i -lt $parents.Count;$i++){$parent=$parents[$i];if(-not$parent.exists){Invoke-RehearsalMutation $Entry ('marker-parent:'+ $i) {Remove-RehearsalEmptyMarkerParent $parent.path}}}
  $service=Get-RehearsalTaskService
  for($i=0;$i -lt $state.tasks.Count;$i++){
   $task=$state.tasks[$i];$folder=$service.GetFolder($task.folder)
   $found=@($folder.GetTasks(1)|Where-Object Name -CEQ $task.name)
   if($found.Count -and -not(Test-RehearsalTasks @($task) @(Get-RehearsalTaskRow $task $found[0]))){throw 'Product task restore destination changed; retained.'}
   if(-not$found.Count){Invoke-RehearsalMutation $Entry ('task-restore:'+ $i) {$null=$folder.RegisterTask($task.name,$task.xml,50,$task.user,$null,$task.logonType,$task.security)}}
  }
 }
 Assert-RehearsalRestored $Entry
 $state.restored=$true;Set-RehearsalJournal $Entry $state -Restored
 $persisted=Get-HarnessEntryById $Entry.id
 if(-not$persisted.metadata.restored -or $persisted.state -cne 'restored'){throw 'Rehearsal completion was not persisted; retained.'}
}
function Restore-RehearsalPaths($Entry){
 $state=$Entry.metadata
 foreach($row in $state.paths){
  if($row.movePlanned -and (Test-HarnessPath $row.saved)){Assert-RehearsalPathState $row.before $row.saved}
  elseif($row.before.exists){Assert-RehearsalPathState $row.before $row.before.path}
 }
 for($i=0;$i -lt $state.paths.Count;$i++){
  $row=$state.paths[$i];$path=$row.before.path
  if($row.movePlanned -and -not(Test-HarnessPath $row.saved)){continue}
  if(Test-HarnessPath $path){
   if($row.before.exists -and -not$row.movePlanned){continue}
   if($row.claim -and (Get-RehearsalRootIdentity $path) -cne $row.claim){throw 'Generated root was replaced; retained.'}
   if(-not$row.output){
    if(-not$row.claim -or (Get-RehearsalRootIdentity $path) -cne $row.claim){throw 'Restore destination is occupied without a recorded output snapshot or root identity; retained.'}
    $row.output=Get-RehearsalPathState $path;Set-RehearsalJournal $Entry $state
   }
   Assert-RehearsalPathState $row.output $path
   $row.archivePlanned=$true
   Invoke-RehearsalMutation $Entry ('root-archive:'+ $i) {Move-RehearsalPath $path $row.generated}
  }
  if($row.before.exists -and (Test-HarnessPath $row.saved)){Invoke-RehearsalMutation $Entry ('root-restore:'+ $i) {Move-RehearsalPath $row.saved $path}}
  Assert-RehearsalPathState $row.before $path
 }
 foreach($row in $state.paths){if($row.archivePlanned){Assert-RehearsalPathState $row.output $row.generated}}
}
function Get-RehearsalRegistryNative{
 if(-not('PerformanceVertexRehearsalRegistry' -as [type])){Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
public static class PerformanceVertexRehearsalRegistry {
 [DllImport("advapi32.dll",CharSet=CharSet.Unicode)] static extern int RegQueryValueExW(SafeRegistryHandle key,string name,IntPtr reserved,out uint type,byte[] data,ref uint size);
 [DllImport("advapi32.dll",CharSet=CharSet.Unicode)] static extern int RegSetValueExW(SafeRegistryHandle key,string name,int reserved,uint type,byte[] data,uint size);
 public static object[] Read(RegistryKey key,string name){
  uint type;uint size=0;
  int result=RegQueryValueExW(key.Handle,name,IntPtr.Zero,out type,null,ref size);
  if(result==2)return null;
  if(result!=0)throw new Win32Exception(result);
  byte[] data=new byte[size];
  result=RegQueryValueExW(key.Handle,name,IntPtr.Zero,out type,data,ref size);
  if(result!=0)throw new Win32Exception(result);
  Array.Resize(ref data,(int)size);
  return new object[]{type,data};
 }
 public static void Write(RegistryKey key,string name,uint type,byte[] data){
  int result=RegSetValueExW(key.Handle,name,0,type,data,(uint)data.Length);
  if(result!=0)throw new Win32Exception(result);
 }
}
'@}
 [PerformanceVertexRehearsalRegistry]
}
function Read-RehearsalRegistryKey([string]$Hive,[string]$Path){
 $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive,[Microsoft.Win32.RegistryView]::Registry64)
 try{
  $key=$base.OpenSubKey($Path);if(-not$key){return $null}
  try{
   $native=Get-RehearsalRegistryNative
   @{values=@(foreach($name in @($key.GetValueNames()|Sort-Object)){$raw=$native::Read($key,$name);if($null -ne $raw){@{name=$name;type=[int]$raw[0];data=[Convert]::ToBase64String([byte[]]$raw[1])}}});subkeys=@($key.GetSubKeyNames()|Sort-Object)}
  }finally{$key.Dispose()}
 }finally{$base.Dispose()}
}
function Write-RehearsalRegistryValue([string]$Hive,[string]$Path,[string]$Name,$Value){
 $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive,[Microsoft.Win32.RegistryView]::Registry64)
 try{
  if($Value.exists){$key=$base.CreateSubKey($Path);try{(Get-RehearsalRegistryNative)::Write($key,$Name,[uint32]$Value.type,[Convert]::FromBase64String($Value.data))}finally{$key.Dispose()}}
  else{$key=$base.OpenSubKey($Path,$true);if($key){try{$key.DeleteValue($Name,$false)}finally{$key.Dispose()}}}
 }finally{$base.Dispose()}
}
function Remove-RehearsalRegistryKey([string]$Hive,[string]$Path){
 $key=Read-RehearsalRegistryKey $Hive $Path
 if(-not$key -or @($key.values).Count -or @($key.subkeys).Count){return}
 $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive,[Microsoft.Win32.RegistryView]::Registry64)
 try{$base.DeleteSubKey($Path,$false)}finally{$base.Dispose()}
}
function Read-RehearsalPresetValue($Address){
 $value=@(@((Read-RehearsalRegistryKey $Address.hive $Address.keyPath).values)|Where-Object {$_ -and $_.name -ieq $Address.valueName})
 if($value.Count -ne 1){return @{exists=$false;type=$null;data=$null}}
 @{exists=$true;type=[int]$value[0].type;data=[string]$value[0].data}
}
function Get-RehearsalPresetKey([string]$Sid){
 $product='SOFTWARE\RooIndustriesOptimizationSuite';$tweaks=$product+'\Tweaks';$path=$tweaks+'\'+$Sid
 $key=Read-RehearsalRegistryKey 'LocalMachine' $path
 @{sid=$Sid;path=$path;parents=@(foreach($name in $product,$tweaks,$path){@{path=$name;exists=($null -ne (Read-RehearsalRegistryKey 'LocalMachine' $name))}});subkeys=@(@($key.subkeys)|Where-Object {$_});values=@(@($key.values)|Where-Object {$_})}
}
function Restore-RehearsalPresetKey($Found){
 $now=Get-RehearsalPresetKey $Found.sid
 if(Test-RehearsalSnapshot $Found $now){return}
 if(-not(Test-RehearsalSnapshot @($Found.subkeys) @($now.subkeys))){throw 'Windows settings recovery has subkeys this run did not create; retained.'}
 try{
  foreach($value in @($now.values)){if(-not@(@($Found.values)|Where-Object {$_ -and $_.name -ceq $value.name}).Count){Write-RehearsalRegistryValue 'LocalMachine' $Found.path $value.name @{exists=$false}}}
  foreach($value in @(@($Found.values)|Where-Object {$_})){Write-RehearsalRegistryValue 'LocalMachine' $Found.path $value.name @{exists=$true;type=$value.type;data=$value.data}}
  $parents=@($Found.parents);for($i=$parents.Count-1;$i -ge 0;$i--){if(-not$parents[$i].exists){Remove-RehearsalRegistryKey 'LocalMachine' $parents[$i].path}}
 }catch{throw ('The Windows settings recovery key could not be written back: '+$_.Exception.Message)}finally{if(-not(Test-RehearsalSnapshot $now (Get-RehearsalPresetKey $Found.sid))){$script:RehearsalKeyWrites++}}
}
function New-RehearsalPreset([string]$Sid,$Targets){@{sid=$Sid;targets=@($Targets);key=(Get-RehearsalPresetKey $Sid);restored=$false}}
function Save-RehearsalPreset($Entry,$Preset){
 $state=$Entry.metadata
 if($state -is [Collections.IDictionary]){$state['preset']=$Preset}else{$state|Add-Member -Force preset $Preset}
 Set-RehearsalJournal $Entry $state
}
function Assert-RehearsalPreset($Preset){
 foreach($target in @($Preset.targets)){if(-not(Test-RehearsalSnapshot $target.original (Read-RehearsalPresetValue $target.address))){throw ('Preset value '+$target.address.valueName+' differs from as found; retained.')}}
 if(-not(Test-RehearsalSnapshot $Preset.key (Get-RehearsalPresetKey $Preset.key.sid))){throw 'Windows settings recovery differs from as found; retained.'}
}
function Restore-RehearsalPreset($Entry){
 $preset=$Entry.metadata.preset
 if(-not$preset){return 0}
 $targets=@($preset.targets);$written=0
 for($i=0;$i -lt $targets.Count;$i++){
  $target=$targets[$i]
  $now=Read-RehearsalPresetValue $target.address
  if(-not(Test-RehearsalSnapshot $target.original $now)){
   Invoke-HarnessCheckpoint ('preset-value:'+$i+':before-write')
   try{Write-RehearsalRegistryValue $target.address.hive $target.address.keyPath $target.address.valueName $target.original}catch{throw ('Preset value '+$target.address.valueName+' could not be written back: '+$_.Exception.Message)}finally{if(-not(Test-RehearsalSnapshot $now (Read-RehearsalPresetValue $target.address))){$written++;$script:RehearsalValueWrites++}}
   Invoke-HarnessCheckpoint ('preset-value:'+$i+':after-write')
  }
 }
 Invoke-HarnessCheckpoint 'preset-key:before-write';Restore-RehearsalPresetKey $preset.key;Invoke-HarnessCheckpoint 'preset-key:after-write'
 Assert-RehearsalPreset $preset
 return $written
}
