param([Parameter(Mandatory)][string]$OutRoot,[string]$ToolRoot,
 [ValidateSet('All','Journey','JourneyEmpty','Recover','Compare','Untouched','TasksReady','TasksRunning','ForeignAccount','ForeignRoot','Atomic','Verify','Conflict','Reordered','ChangedField','BeforeOutput','Unsupported','Runner','ReplacedRoot','SelectedRoot','PreviousJournal','ReplaceError','ForeignJournal','CorruptPrimary','LateCommit','TeardownChange','OtherAccount','TasksNormalized','TaskAceChanged','FailedStop','FailedUninstall','CleanUninstall','CimFailure','InstallerChild','DirectRestoreFails','KeyOnly','QueuedBeforeUninstall','QueuedAfterUninstall','RecoveryOrphan','RunnerChild','PidReuse','FailedWrite','TaskWhitespace','UndoAfterGate','NoOpRepair','KeyWithoutUndo','HelperWorker','TraceClock','ReusedParent','ForeignEvent','HealthyGate')][string]$Case='All',
 [int]$KillAt=0,[switch]$SkipCrashMatrix,[switch]$MatrixOnly,[int]$MatrixParts=1,[int]$MatrixPart=0,[ValidateSet('Both','Journey','JourneyEmpty')][string]$MatrixVariant='Both')
$ErrorActionPreference='Stop'
if(-not$ToolRoot){$ToolRoot=$PSScriptRoot}
if($env:OS -eq 'Windows_NT'){throw 'Run the recovery fault-injection scenario on Linux PowerShell.'}
$env:COMPUTERNAME='fixture-machine'
function Read-Fixture([string]$Name){[IO.File]::ReadAllText((Join-Path $OutRoot $Name))|ConvertFrom-Json}
function Write-Fixture([string]$Name,$Value){[IO.File]::WriteAllText((Join-Path $OutRoot $Name),($Value|ConvertTo-Json -Depth 60))}
function Get-HarnessLongPath([string]$Path){$Path}
function Test-HarnessPath([string]$Path,[string]$PathType='Any'){if($PathType -eq 'Leaf'){return [IO.File]::Exists($Path)};[IO.File]::Exists($Path) -or [IO.Directory]::Exists($Path)}
function Get-HarnessItem([string]$Path,[switch]$Force){$i=Get-Item -LiteralPath $Path -Force;[pscustomobject]@{FullName=$i.FullName;IsDirectory=$i.PSIsContainer;Attributes=$i.Attributes}}
function Get-HarnessTree([string]$Path){Get-ChildItem -LiteralPath $Path -Recurse -Force|ForEach-Object {Get-HarnessItem $_.FullName}}
function Get-HarnessFileSha256([string]$Path){(Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $ToolRoot 'Harness.Common.ps1'),[ref]$tokens,[ref]$errors)
foreach($name in 'Invoke-HarnessCheckpoint','Read-HarnessLedger','Get-HarnessLedgerGeneration','Invoke-HarnessLedger','Add-HarnessEntry','Get-HarnessEntries','Get-HarnessEntryById','Set-HarnessEntryState','Get-HarnessFolderIdentity'){
 $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
 if($definition){Invoke-Expression $definition.Extent.Text}
}
if(-not(Get-Command Invoke-HarnessCheckpoint -ErrorAction SilentlyContinue)){function Invoke-HarnessCheckpoint([string]$Name){if($script:HarnessCheckpoint){& $script:HarnessCheckpoint $Name}}}
. (Join-Path $ToolRoot 'UpgradeRehearsal.State.ps1')
function Get-RehearsalCurrentSid{'fixture-user'}
function Get-RehearsalAccountSid([string]$User){$User}
function New-FixtureTask($Row){
 $task=[pscustomobject]@{Name=$Row.name;Xml=$Row.xml;Enabled=$Row.enabled;State=$Row.state;security=$Row.security;Definition=[pscustomobject]@{Principal=[pscustomobject]@{UserId=$Row.user;LogonType=$Row.logonType}}}
 $task|Add-Member ScriptMethod GetSecurityDescriptor {param($Flags) $this.security};return $task
}
function ConvertTo-FixtureWindowsTask([string]$Xml,[string]$Security){
 if($Security -cmatch '^(?<head>.*?D:)(?<flags>[A-Z]*)(?<aces>(\([^)]*\))*)(?<tail>.*)$'){
  $aces=@([regex]::Matches($Matches.aces,'\([^)]*\)')|ForEach-Object Value);$head=$Matches.head;$flags=$Matches.flags;$tail=$Matches.tail
  $explicit=@($aces|Where-Object {$_.Split(';')[1] -cnotmatch 'ID'});$inherited=@($aces|Where-Object {$_.Split(';')[1] -cmatch 'ID'})
  if($flags -cnotmatch 'AI'){$flags+='AI'}
  $Security=$head+$flags+(@($explicit)+@($inherited) -join '')+$tail
 }
 $document=[xml]::new();$document.PreserveWhitespace=$true;$document.LoadXml($Xml)
 $settings=[Xml.XmlWriterSettings]::new();$settings.Indent=$true;$settings.OmitXmlDeclaration=$true;$text=[IO.StringWriter]::new();$writer=[Xml.XmlWriter]::Create($text,$settings);$document.Save($writer);$writer.Dispose()
 return @($text.ToString().Replace('</RegistrationInfo>','<SecurityDescriptor>'+$Security+'</SecurityDescriptor></RegistrationInfo>'),$Security)
}
function New-FixtureFolder([string]$Path){
 $folder=[pscustomobject]@{Path=$Path}
 $folder|Add-Member ScriptMethod GetTask {param($Name) $row=@((Read-Fixture 'scheduler.json').tasks|Where-Object {$_.folder -ceq $this.Path -and $_.name -ceq $Name});if($row.Count -ne 1){throw 'Fixture task missing.'};New-FixtureTask $row[0]}
 $folder|Add-Member ScriptMethod GetTasks {param($Flags) foreach($row in @((Read-Fixture 'scheduler.json').tasks|Where-Object folder -CEQ $this.Path)){New-FixtureTask $row}}
 $folder|Add-Member ScriptMethod CreateFolder {param($Name,$Security) $path='\'+$Name;$s=Read-Fixture 'scheduler.json';$s.folders=@($s.folders)+@($path);Write-Fixture 'scheduler.json' $s;New-FixtureFolder $path}
 $folder|Add-Member ScriptMethod RegisterTask {param($Name,$Xml,$Flags,$User,$Password,$Logon,$Security)
  $s=Read-Fixture 'scheduler.json';if(@($s.tasks|Where-Object {$_.folder -ceq $this.Path -and $_.name -ceq $Name}).Count){throw 'Fixture task collision.'}
  $enabled=([xml]$Xml).Task.Enabled -eq 'true';if($Flags -band 8){$enabled=$false}
  $stored=ConvertTo-FixtureWindowsTask $Xml $Security
  $row=@{name=$Name;folder=$this.Path;xml=$stored[0];enabled=$enabled;user=$User;logonType=$Logon;security=$stored[1];state=3};$s.tasks=@($s.tasks)+@($row);Write-Fixture 'scheduler.json' $s;New-FixtureTask $row
 }
 $folder|Add-Member ScriptMethod DeleteTask {param($Name,$Flags) $s=Read-Fixture 'scheduler.json';$s.tasks=@($s.tasks|Where-Object {-not($_.folder -ceq $this.Path -and $_.name -ceq $Name)});Write-Fixture 'scheduler.json' $s}
 return $folder
}
function Get-RehearsalTaskService{
 $service=[pscustomobject]@{};$service|Add-Member ScriptMethod GetFolder {param($Path) New-FixtureFolder $Path};$service|Add-Member ScriptMethod Connect {};return $service
}
function New-Object([string]$ComObject){if($ComObject -cne 'Schedule.Service'){throw 'Unexpected fixture COM class.'};Get-RehearsalTaskService}
function Get-ScheduledTask{foreach($row in (Read-Fixture 'scheduler.json').tasks){[pscustomobject]@{TaskName=$row.name;TaskPath=$row.folder}}}
function Get-RehearsalMarkers([string[]]$Roots,[switch]$All){
 $markers=Read-Fixture 'markers.json'
 if(-not$All){$markers.values=@($markers.values|Where-Object {$name=$_.name;@($Roots|Where-Object {$name -ceq $_ -or $name.StartsWith($_+'|')}).Count})}
 return $markers
}
function Remove-RehearsalMarker([string]$Name){$markers=Read-Fixture 'markers.json';$markers.values=@($markers.values|Where-Object name -CNE $Name);Write-Fixture 'markers.json' $markers}
function Set-RehearsalMarker($Value){Remove-RehearsalMarker $Value.name;$markers=Read-Fixture 'markers.json';$markers.values=@($markers.values)+@($Value)|Sort-Object name;Write-Fixture 'markers.json' $markers}
function Remove-RehearsalEmptyMarkerParent([string]$Path){
 $markers=Read-Fixture 'markers.json'
 if($markers.values.Count){throw 'Fixture marker parent is not empty.'}
 foreach($parent in $markers.parents){if($parent.path -ceq $Path){$parent.exists=$false}}
 Write-Fixture 'markers.json' $markers
}
function Read-RehearsalRegistryKey([string]$Hive,[string]$Path){
 $id=$Hive+'\'+$Path;$keys=@(@((Read-Fixture 'registry.json').keys)|Where-Object {$_})
 $row=@($keys|Where-Object {$_.id -ceq $id});if(-not$row.Count){return $null}
 @{values=@(@($row[0].values)|Where-Object {$_}|Sort-Object name);subkeys=@($keys|Where-Object {$_.id.StartsWith($id+'\') -and $_.id.Substring($id.Length+1) -notlike '*\*'}|ForEach-Object {$_.id.Substring($id.Length+1)}|Sort-Object)}
}
function Write-RehearsalRegistryValue([string]$Hive,[string]$Path,[string]$Name,$Value){
 $registry=Read-Fixture 'registry.json';$keys=[Collections.Generic.List[object]]::new();foreach($key in @(@($registry.keys)|Where-Object {$_})){$keys.Add($key)}
 if($Value.exists){$parts=$Path.Split('\');for($i=1;$i -le $parts.Count;$i++){$ancestor=$Hive+'\'+($parts[0..($i-1)] -join '\');if(-not@($keys|Where-Object {$_.id -ceq $ancestor}).Count){$keys.Add([pscustomobject]@{id=$ancestor;values=@()})}}}
 $row=@($keys|Where-Object {$_.id -ceq ($Hive+'\'+$Path)})
 if($row.Count){$row[0].values=@(@(@($row[0].values)|Where-Object {$_ -and $_.name -cne $Name})+@($(if($Value.exists){[pscustomobject]@{name=$Name;type=[int]$Value.type;data=[string]$Value.data}}))|Sort-Object name)}
 $registry.keys=@($keys|Sort-Object id);Write-Fixture 'registry.json' $registry
}
function Remove-RehearsalRegistryKey([string]$Hive,[string]$Path){
 $key=Read-RehearsalRegistryKey $Hive $Path
 if(-not$key -or @($key.values).Count -or @($key.subkeys).Count){return}
 $registry=Read-Fixture 'registry.json';$registry.keys=@(@($registry.keys)|Where-Object {$_ -and $_.id -cne ($Hive+'\'+$Path)});Write-Fixture 'registry.json' $registry
}
$explorer='Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced';$tweakState='SOFTWARE\RooIndustriesOptimizationSuite\Tweaks\fixture-user'
function Set-FixturePresetApplied{
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'HideFileExt' @{exists=$true;type=4;data='AAAAAA=='}
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=4;data='AQAAAA=='}
 Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BAUG'}
}
function Undo-FixturePreset{
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'HideFileExt' @{exists=$true;type=4;data='AQAAAA=='}
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=1;data='MQAAAA=='}
 Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BwgJ'}
}
function Start-FixturePreset($Entry){
 Save-RehearsalPreset $Entry (New-RehearsalPreset 'fixture-user' @(foreach($name in 'HideFileExt','Hidden'){$address=@{hive='CurrentUser';view='Registry64';kind='value';keyPath=$explorer;valueName=$name};@{address=$address;original=(Read-RehearsalPresetValue $address)}}))
 Invoke-RehearsalMutation $Entry 'preset-apply' {Set-FixturePresetApplied}
}
function Start-FixtureJourney{$entry=Save-RehearsalState $paths $roots @((Join-Path $OutRoot 'install')) @('candidate-setup');Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry;Start-RehearsalApp $entry;Start-FixturePreset $entry;return $entry}
$script:FixtureBase=[DateTime]::new(2026,1,1,0,0,0,[DateTimeKind]::Utc);$script:FixtureQueue=[Collections.Generic.List[object]]::new()
function Get-FixtureBirth([double]$Seconds){$script:FixtureBase.AddSeconds($Seconds).ToFileTimeUtc().ToString()}
function Get-FixtureProcessRows{if(Test-HarnessPath (Join-Path $OutRoot 'processes.json')){@((Read-Fixture 'processes.json').processes|Where-Object {$_})}}
function Set-FixtureProcess([int]$Id,[int]$Parent,[string]$Name,[double]$Seconds,[string]$Image=$Name,[string]$Command=''){Write-Fixture 'processes.json' @{processes=@(@(Get-FixtureProcessRows)+@(@{id=$Id;parent=$Parent;name=$Name;image=$Image;command=$Command;born=(Get-FixtureBirth $Seconds)}))}}
function Remove-FixtureProcess([int]$Id,[string]$Born){$rows=@(Get-FixtureProcessRows);if($rows.Count){Write-Fixture 'processes.json' @{processes=@($rows|Where-Object {-not($_.id -eq $Id -and (-not$Born -or $_.born -ceq $Born))})}}}
function Get-CimInstance([string]$Class){
 if($Class -cne 'Win32_Process'){throw 'Unexpected fixture query.'};if($script:FixtureCimDown){throw 'CIM query failed: RPC server is unavailable.'}
 foreach($row in @(Get-FixtureProcessRows)){[pscustomobject]@{ProcessId=[int]$row.id;ParentProcessId=[int]$row.parent;Name=$row.name;ExecutablePath=$row.image;CommandLine=$row.command;CreationDate=[DateTime]::FromFileTimeUtc([long]$row.born).ToLocalTime()}}
}
function Add-FixtureEvent([int]$Id,[int]$Parent,[string]$Name,[double]$Seconds,[int]$Wait=-1){
 $event=[pscustomobject]@{id=[Guid]::NewGuid().ToString('N');nonce=$script:Harness.Nonce;kind='trace';identity=[pscustomobject]@{eventNonce=[Guid]::NewGuid().ToString('N');traceNonce='fixture-trace';processId=$Id;parentProcessId=$Parent;processName=$Name;timeCreatedFileTimeUtc=(Get-FixtureBirth $Seconds)};purpose='process-start';lifetime='invocation';metadata=$null;state='active';cleanupError=$null}
 if($Wait -lt 0){Invoke-HarnessLedger {param($ledger) $ledger.entries=@($ledger.entries)+@($event)}|Out-Null}else{$script:FixtureQueue.Add(@{wait=$Wait;event=$event})}
}
function Receive-ProcessTrace{
 $ready=@($script:FixtureQueue|Where-Object {$_.wait -le 0});foreach($item in $script:FixtureQueue){$item.wait--};foreach($item in $ready){$null=$script:FixtureQueue.Remove($item)}
 if($ready.Count){Invoke-HarnessLedger {param($ledger) $ledger.entries=@($ledger.entries)+@($ready|ForEach-Object {$_.event})}|Out-Null}
}
function New-RehearsalReceipt($Row){Add-HarnessEntry 'process' @{pid=$Row.pid;creationTimeFileTimeUtc=[string]$Row.born;imagePath=$Row.image} 'writer' 'invocation' @{ownershipProof=@{kind=$Row.proof}}}
function Launch{
 Add-HarnessEntry 'process' @{pid=999999;creationTimeFileTimeUtc=(Get-FixtureBirth 15);imagePath='fixture-app'} 'app'|Out-Null
 [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'generated app settings')
 [IO.File]::WriteAllText((Join-Path $OutRoot 'fresh/history.json'),'generated undo history')
 if($Case -eq 'JourneyEmpty'){
  $markers=Read-Fixture 'markers.json';foreach($parent in $markers.parents){$parent.exists=$true}
  $markers.values=@(@{name=(Join-Path $OutRoot 'data');kind='String';value='generated owner'});Write-Fixture 'markers.json' $markers
 }
}
function Remove-HarnessEntry($Entry){if($Entry.kind -eq 'process'){Remove-FixtureProcess $Entry.identity.pid $Entry.identity.creationTimeFileTimeUtc};Set-HarnessEntryState $Entry.id 'absent'}
function Initialize-Fixture{
 if(Test-HarnessPath $OutRoot){throw 'Fixture output exists; retained.'}
 [IO.Directory]::CreateDirectory((Join-Path $OutRoot 'data/empty'))|Out-Null
 [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'original settings')
 [IO.File]::WriteAllText((Join-Path $OutRoot 'data/.hidden'),'original hidden undo')
 [IO.File]::WriteAllText((Join-Path $OutRoot 'shortcut.lnk'),'original shortcut bytes')
 $tasks=@(foreach($name in 'Roo Industries Protected Session fixture','RooIndustries.Timer.fixture'){@{name=$name;folder='\';xml=('<Task xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Author>fixture</Author></RegistrationInfo><Name>'+$name+'</Name><Enabled>true</Enabled><Data><SecurityDescriptor>fixture payload</SecurityDescriptor></Data></Task>');security='O:BAG:SYD:(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;;FRFX;;;S-1-5-21-1-2-3-1001)';enabled=$true;user='fixture-user';logonType=3;state=3}})
 Write-Fixture 'scheduler.json' @{tasks=$tasks;folders=@('\')}
 Write-Fixture 'markers.json' @{parents=@(@{path='fixture-parent';exists=$true});values=@(@{name=(Join-Path $OutRoot 'data');kind='String';value='fixture-user'},@{name=((Join-Path $OutRoot 'data')+'|binary');kind='Binary';value=@(0,255,7)})}
 if($Case -eq 'JourneyEmpty'){Write-Fixture 'markers.json' @{parents=@(@{path='fixture-parent';exists=$false});values=@()}}
 Write-Fixture 'registry.json' @{keys=@()}
 Undo-FixturePreset;Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='AQID'}
 Write-RehearsalRegistryValue 'LocalMachine' 'SOFTWARE' 'fixture' @{exists=$true;type=4;data='AAAAAA=='};Write-RehearsalRegistryValue 'LocalMachine' 'SOFTWARE' 'fixture' @{exists=$false}
 if($Case -eq 'JourneyEmpty'){Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$false};foreach($path in $tweakState,'SOFTWARE\RooIndustriesOptimizationSuite\Tweaks','SOFTWARE\RooIndustriesOptimizationSuite'){Remove-RehearsalRegistryKey 'LocalMachine' $path}}
 Write-Fixture 'ledger.json' @{frameId='fixture';manifestSha256='fixture-hash';machine=$env:COMPUTERNAME;entries=@();invocations=@(@{nonce='fixture';startedAtUtc=$script:FixtureBase.AddSeconds(10).ToString('o');trace=@{subscribedAtUtc=$script:FixtureBase.AddSeconds(10).ToString('o')}})}
 Write-Fixture 'before.json' @{paths=@(foreach($name in 'data','fresh','shortcut.lnk'){Get-RehearsalPathState (Join-Path $OutRoot $name)});tasks=$tasks;markers=(Read-Fixture 'markers.json');registry=(Read-Fixture 'registry.json')}
}
function Assert-FixtureRestored{
 $before=Read-Fixture 'before.json'
 foreach($path in $before.paths){Assert-RehearsalPathState $path $path.path}
 $tasks=@((Read-Fixture 'scheduler.json').tasks|Where-Object folder -CEQ '\'|Sort-Object name)
 if(-not(Test-RehearsalTasks $before.tasks $tasks) -or (@($before.tasks|Sort-Object name|ForEach-Object state) -join ',') -cne (@($tasks|ForEach-Object state) -join ',')){throw 'Original fixture tasks differ.'}
 $markers=Read-Fixture 'markers.json'
 if(-not(Test-RehearsalSnapshot $before.markers $markers)){throw 'Original fixture markers differ.'}
 if(-not(Test-RehearsalSnapshot $before.registry (Read-Fixture 'registry.json'))){throw 'Original fixture registry differs.'}
 foreach($entry in @((Read-Fixture 'ledger.json').entries|Where-Object kind -EQ 'rehearsal-state')){if($entry.state -cne 'restored' -or -not$entry.metadata.restored){throw 'Recovery reported success without persisted completion.'}}
}
function Child([string]$Mode,[string]$Root,[int]$FailAt=0){
 $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'));$info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
 foreach($arg in @('-NoProfile','-File',$PSCommandPath,'-ToolRoot',$ToolRoot,'-OutRoot',$Root,'-Case',$Mode,'-KillAt',[string]$FailAt)){$info.ArgumentList.Add($arg)}
 $process=[Diagnostics.Process]::Start($info);$stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync();$process.WaitForExit();$code=$process.ExitCode
 $output=$stdout.Result+$stderr.Result;[IO.File]::WriteAllText(($Root+'.'+$Mode+'.log'),$output);$process.Dispose()
 if($code -ne 0){throw ('Child '+$Mode+' exited '+$code+': '+$output)}
}
$script:Harness=@{Root=$OutRoot;Nonce='fixture';LedgerPath=(Join-Path $OutRoot 'ledger.json');FrameId='fixture';Manifest='fixture-hash';ReadOnly=$false}
if($Case -eq 'All'){
 [IO.Directory]::CreateDirectory($OutRoot)|Out-Null;$results=[Collections.Generic.List[object]]::new()
 foreach($mode in @($(if(-not$MatrixOnly){'Compare','Untouched','TasksReady','TasksRunning','ForeignAccount','ForeignRoot','Atomic','Conflict','Reordered','ChangedField','BeforeOutput','Unsupported','Runner','ReplacedRoot','SelectedRoot','PreviousJournal','ReplaceError','ForeignJournal','CorruptPrimary','LateCommit','TeardownChange','OtherAccount','TasksNormalized','TaskAceChanged','FailedStop','FailedUninstall','CleanUninstall','CimFailure','InstallerChild','DirectRestoreFails','KeyOnly','QueuedBeforeUninstall','QueuedAfterUninstall','RecoveryOrphan','RunnerChild','PidReuse','FailedWrite','TaskWhitespace','UndoAfterGate','NoOpRepair','KeyWithoutUndo','HelperWorker','TraceClock','ReusedParent','ForeignEvent','HealthyGate'}))){
  try{Child $mode (Join-Path $OutRoot $mode);$results.Add(@{check=$mode;status='pass'})}catch{$results.Add(@{check=$mode;status='fail';error=$_.Exception.Message})}
 }
 if(-not$SkipCrashMatrix){
  foreach($journey in @($(if($MatrixVariant -eq 'Both'){'Journey','JourneyEmpty'}else{$MatrixVariant}))){
  $traceRoot=Join-Path $OutRoot ('trace-'+$journey);Child $journey $traceRoot
  $steps=@([IO.File]::ReadAllLines((Join-Path $traceRoot 'checkpoints.txt')))
  for($index=1;$index -le $steps.Count;$index++){
   if(($index-1)%$MatrixParts -ne $MatrixPart){continue}
   $root=Join-Path $OutRoot ($journey+'-kill-'+$index)
   $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'));$info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
   foreach($arg in @('-NoProfile','-File',$PSCommandPath,'-ToolRoot',$ToolRoot,'-OutRoot',$root,'-Case',$journey,'-KillAt',[string]$index)){$info.ArgumentList.Add($arg)}
   $process=[Diagnostics.Process]::Start($info);$stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync();$process.WaitForExit();$code=$process.ExitCode;$process.Dispose()
   try{
    if($code -ne 137){throw ('Expected SIGKILL exit 137, received '+$code+': '+$stdout.Result+$stderr.Result)}
    if(@([IO.File]::ReadAllLines((Join-Path $root 'checkpoints.txt'))).Count -ne $index){throw ($stdout.Result+$stderr.Result+'; wrong termination boundary.')}
    [IO.File]::ReadAllText((Join-Path $root 'ledger.json'))|ConvertFrom-Json|Out-Null
    Child 'Recover' $root
    $ledger=Get-HarnessFileSha256 (Join-Path $root 'ledger.json');$scheduler=Get-HarnessFileSha256 (Join-Path $root 'scheduler.json');$markers=Get-HarnessFileSha256 (Join-Path $root 'markers.json');$registry=Get-HarnessFileSha256 (Join-Path $root 'registry.json')
    Child 'Recover' $root
    if($ledger -cne (Get-HarnessFileSha256 (Join-Path $root 'ledger.json')) -or $scheduler -cne (Get-HarnessFileSha256 (Join-Path $root 'scheduler.json')) -or $markers -cne (Get-HarnessFileSha256 (Join-Path $root 'markers.json')) -or $registry -cne (Get-HarnessFileSha256 (Join-Path $root 'registry.json'))){throw 'Second recovery wrote state.'}
    $results.Add(@{check=($journey+'-kill-'+$index);boundary=$steps[$index-1];status='pass'})
   }catch{$results.Add(@{check=($journey+'-kill-'+$index);boundary=$steps[$index-1];status='fail';error=$_.Exception.Message})}
   if($index%20 -eq 0){Write-Output ('Checked '+$index+'/'+$steps.Count+' termination boundaries')}
  }
  }
 }
 Write-Fixture 'result.json' @{checks=@($results);status=$(if(@($results|Where-Object status -NE 'pass').Count){'fail'}else{'pass'});nativeWindowsTested=$false}
 if(@($results|Where-Object status -NE 'pass').Count){throw ((@($results|Where-Object status -NE 'pass')|ConvertTo-Json -Depth 8))}
 Write-Output ('PASS '+$results.Count+' fresh-process recovery cases');return
}
if($Case -notin 'Recover','Verify'){Initialize-Fixture}
$script:CheckpointIndex=0
$script:HarnessCheckpoint={param($Name)
 $script:CheckpointIndex++;[IO.File]::AppendAllText((Join-Path $OutRoot 'checkpoints.txt'),($Name+"`n"))
 if($KillAt -gt 0 -and $script:CheckpointIndex -eq $KillAt){[Diagnostics.Process]::GetCurrentProcess().Kill();[Threading.Thread]::Sleep(10000)}
}
$paths=@(foreach($name in 'data','fresh','shortcut.lnk'){Join-Path $OutRoot $name});$roots=@($paths[0],$paths[1])
switch($Case){
 'SelectedRoot'{
  Write-Fixture 'markers.json' @{parents=@(@{path='fixture-parent';exists=$true});values=@()}
  $local=Join-Path $OutRoot 'local'
  $productRoots=@((Join-Path $local 'RooOptimizationSuite'),(Join-Path $local 'RooIndustriesOptimizationSuite'))
  [IO.Directory]::CreateDirectory($productRoots[0])|Out-Null
  [IO.File]::WriteAllText((Join-Path $productRoots[0] 'original.json'),'original legacy data')
  $entry=Save-RehearsalState $productRoots $productRoots;Suspend-RehearsalState $entry
  Initialize-RehearsalRoots $entry $productRoots[1]
  . (Join-Path $ToolRoot '../../../backend/scripts/BrandCompatibility.Common.ps1')
  function Test-RooIndustriesDataRootMarked([string]$Root){$false}
  function Test-RooIndustriesDataRootMigrationInFlight([string]$Parent,[string]$Name){$false}
  $selected=Get-RooIndustriesLocalDataRoot -LocalData $local
  if($selected -cne $productRoots[1] -or (Test-HarnessPath $productRoots[0])){throw 'The actual product selector uses another root from the rehearsal cache.'}
  [IO.File]::WriteAllText((Join-Path $selected 'generated.json'),'app output')
  Restore-RehearsalState $entry
  if([IO.File]::ReadAllText((Join-Path $productRoots[0] 'original.json')) -cne 'original legacy data' -or -not(Test-HarnessPath (Join-Path $entry.metadata.paths[1].generated 'generated.json'))){throw 'Selected-root recovery lost original or generated data.'}
 }
 'PreviousJournal'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry
  Invoke-HarnessLedger {param($ledger) $null}|Out-Null
  [IO.File]::Delete((Join-Path $OutRoot 'ledger.json'))
  Child 'Recover' $OutRoot;Child 'Recover' $OutRoot
  Assert-FixtureRestored
 }
 'ReplaceError'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry
  $ledger=Join-Path $OutRoot 'ledger.json';$committed=Get-HarnessFileSha256 $ledger
  $script:HarnessCheckpoint={param($Name)
   if($Name -cne 'journal:before-replace'){return}
   $script:HarnessCheckpoint=$null
   $path=$script:Harness.LedgerPath;[IO.File]::Delete($path+'.previous');[IO.File]::Move($path,$path+'.previous')
   throw [IO.IOException]::new('Unable to move the replacement file to the file to be replaced.',-2147023719)
  }
  $failed=$false;try{Start-RehearsalApp $entry}catch{$failed=$true}
  if(-not$failed -or (Test-HarnessPath $ledger) -or [IO.Directory]::GetFiles($OutRoot,'ledger.json.*.tmp').Count -or (Get-HarnessFileSha256 ($ledger+'.previous')) -cne $committed){throw 'A failed journal replacement kept its uncommitted generation or lost the committed one.'}
  Child 'Recover' $OutRoot;Child 'Recover' $OutRoot
  Assert-FixtureRestored
 }
 'ForeignJournal'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry
  $saved=[IO.File]::ReadAllText((Join-Path $OutRoot 'ledger.json'))
  foreach($field in 'frameId','machine','manifestSha256'){
   $foreign=$saved|ConvertFrom-Json;$foreign.$field='foreign'
   Write-Fixture 'ledger.json.previous' $foreign
   [IO.File]::Delete((Join-Path $OutRoot 'ledger.json'))
   $before=Get-HarnessFileSha256 (Join-Path $OutRoot 'ledger.json.previous');$refused=$false
   try{Get-HarnessEntries|Out-Null}catch{$refused=$true}
   if(-not$refused -or (Test-HarnessPath (Join-Path $OutRoot 'ledger.json')) -or $before -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'ledger.json.previous'))){throw ('Foreign committed generation was accepted or changed: '+$field)}
  }
 }
 'CorruptPrimary'{
  Add-HarnessEntry 'file' @{path='fixture'} 'fixture'|Out-Null
  $previous=Get-HarnessFileSha256 (Join-Path $OutRoot 'ledger.json.previous')
  [IO.File]::WriteAllText((Join-Path $OutRoot 'ledger.json'),'{broken')
  $refused=$false;try{Get-HarnessEntries|Out-Null}catch{$refused=$true}
  if(-not$refused -or $previous -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'ledger.json.previous')) -or [IO.File]::ReadAllText((Join-Path $OutRoot 'ledger.json')) -cne '{broken'){throw 'Malformed primary silently selected or changed another generation.'}
 }
 'Compare'{Child 'Verify' $OutRoot}
 'Verify'{foreach($path in (Read-Fixture 'before.json').paths){Assert-RehearsalPathState $path $path.path}}
 'Untouched'{
  $entry=Save-RehearsalState $paths $roots;Restore-RehearsalState $entry
  $persisted=Get-HarnessEntryById $entry.id
  if($persisted.state -cne 'restored' -or -not$persisted.metadata.restored){throw 'Untouched recovery leaves an active journal.'}
  Child 'Recover' $OutRoot
 }
 'TasksReady'{
  $tasks=@(Get-RehearsalTasks);if($tasks.Count -ne 2){throw 'Current protected-session and timer tasks escape discovery.'}
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry
  if(@(Get-RehearsalTasks).Count){throw 'Original tasks were not suspended.'}
  Child 'Recover' $OutRoot
 }
 'TasksRunning'{
  foreach($name in @((Read-Fixture 'scheduler.json').tasks.name)){
   $scheduler=Read-Fixture 'scheduler.json';foreach($task in $scheduler.tasks){$task.state=$(if($task.name -ceq $name){4}else{3})};Write-Fixture 'scheduler.json' $scheduler
   $refused=$false;try{Save-RehearsalState $paths $roots|Out-Null}catch{$refused=$true}
   if(-not$refused -or @((Read-Fixture 'ledger.json').entries).Count -or (Test-HarnessPath ($paths[0]+'.rehearsal-fixture'))){throw ('Running task was not refused before mutation: '+$name)}
  }
 }
 'Unsupported'{
  foreach($name in @((Read-Fixture 'scheduler.json').tasks.name)){
   foreach($variant in 'queued','unknown','credentials','subfolder'){
    $scheduler=Read-Fixture 'scheduler.json'
    foreach($task in $scheduler.tasks){$task.state=3;$task.logonType=3;$task.folder='\';if($task.name -ceq $name){if($variant -eq 'queued'){$task.state=2}elseif($variant -eq 'unknown'){$task.state=0}elseif($variant -eq 'subfolder'){$task.folder='\PerformanceVertexFixture\'}else{$task.logonType=1}}}
    Write-Fixture 'scheduler.json' $scheduler
    $refused=$false;try{Save-RehearsalState $paths $roots|Out-Null}catch{$refused=$true}
    if(-not$refused -or @((Read-Fixture 'ledger.json').entries).Count){throw ('Unsupported task was accepted: '+$name+' '+$variant)}
   }
  }
 }
 'ForeignAccount'{
  $scheduler=Read-Fixture 'scheduler.json';$scheduler.tasks[1].user='another-fixture-user';Write-Fixture 'scheduler.json' $scheduler
  $refused=$false;try{Save-RehearsalState $paths $roots|Out-Null}catch{$refused=$true};if(-not$refused -or @((Read-Fixture 'ledger.json').entries).Count){throw 'Foreign timer principal was accepted.'}
 }
 'ForeignRoot'{
  $markers=Read-Fixture 'markers.json';$markers.values+=@(@{name=(Join-Path $OutRoot 'another-account/data');kind='String';value='another-fixture-user'});Write-Fixture 'markers.json' $markers
  $refused=$false;try{Save-RehearsalState $paths $roots|Out-Null}catch{$refused=$true};if(-not$refused -or @((Read-Fixture 'ledger.json').entries).Count){throw 'Foreign registered root was accepted.'}
 }
 'Atomic'{
  $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'));$info.UseShellExecute=$false;$info.RedirectStandardError=$true
  foreach($arg in @('-NoProfile','-File',$PSCommandPath,'-ToolRoot',$ToolRoot,'-OutRoot',($OutRoot+'-child'),'-Case','Journey','-KillAt','3')){$info.ArgumentList.Add($arg)}
  $process=[Diagnostics.Process]::Start($info);$process.WaitForExit();$process.Dispose()
  $ledger=[IO.File]::ReadAllText((Join-Path ($OutRoot+'-child') 'ledger.json'))|ConvertFrom-Json
  if(-not$ledger.frameId){throw 'Interrupted persistence destroyed the last complete generation.'}
 }
 {$_ -in 'Journey','JourneyEmpty'}{
  $entry=Save-RehearsalState $paths $roots
  Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry
  Start-RehearsalApp $entry;Start-FixturePreset $entry
  Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  Stop-RehearsalWriters $entry;Save-RehearsalOutputs $entry
  Restore-RehearsalState $entry;Assert-FixtureRestored
 }
 'Recover'{
  $entries=@(Get-HarnessEntries|Where-Object kind -EQ 'rehearsal-state')
  if($entries.Count){Restore-RehearsalState $entries[0]}
  Assert-FixtureRestored
 }
 'LateCommit'{
  $entry=Start-FixtureJourney;Undo-FixturePreset
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc=(Get-FixtureBirth 16);imagePath='fixture-host'} 'backend'|Out-Null
  function Remove-HarnessEntry($Entry){if($Entry.purpose -eq 'backend'){Set-FixturePresetApplied};Set-HarnessEntryState $Entry.id 'absent'}
  Restore-RehearsalState $entry
  Child 'Recover' $OutRoot;Assert-FixtureRestored
 }
 'TeardownChange'{
  $entry=Start-FixtureJourney;Undo-FixturePreset
  $null=Restore-RehearsalPreset $entry
  Write-RehearsalRegistryValue 'CurrentUser' $explorer 'HideFileExt' @{exists=$true;type=4;data='AAAAAA=='}
  Stop-RehearsalWriters $entry;Save-RehearsalOutputs $entry;Restore-RehearsalState $entry
  Assert-FixtureRestored;Child 'Recover' $OutRoot
 }
 'TasksNormalized'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Restore-RehearsalState $entry
  $stored=@((Read-Fixture 'scheduler.json').tasks|Where-Object folder -CEQ '\')
  if($stored.Count -ne 2 -or @($stored|Where-Object {$_.security -cnotlike '*D:AI(A;;*' -or $_.xml -cnotlike '*<SecurityDescriptor>*'}).Count){throw 'The scheduler stand-in did not store tasks the way Windows does.'}
  if((Get-HarnessEntryById $entry.id).state -cne 'restored'){throw 'Restored tasks in Windows form were not accepted.'}
 }
 'TaskAceChanged'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Restore-RehearsalState $entry
  $restored=[IO.File]::ReadAllText((Join-Path $OutRoot 'scheduler.json'))
  $faults=[ordered]@{'missing ACE'={param($t) $t.security=$t.security.Replace('(A;ID;FA;;;BA)','')};'extra ACE'={param($t) $t.security+='(A;;FR;;;WD)'};'mask'={param($t) $t.security=$t.security.Replace('(A;;FRFX;','(A;;FA;')};'SID'={param($t) $t.security=$t.security.Replace('-1001)','-1002)')};'owner'={param($t) $t.security=$t.security.Replace('O:BA','O:SY')};'enabled'={param($t) $t.enabled=$false};'XML'={param($t) $t.xml=$t.xml.Replace('<Author>fixture</Author>','<Author>other</Author>')};'task data descriptor'={param($t) $t.xml=$t.xml.Replace('fixture payload','other payload')}}
  foreach($fault in $faults.Keys){
   $scheduler=$restored|ConvertFrom-Json;& $faults[$fault] @($scheduler.tasks|Where-Object folder -CEQ '\')[0];Write-Fixture 'scheduler.json' $scheduler
   $refused=$false;try{Assert-RehearsalRestored $entry}catch{$refused=$_.Exception.Message -like 'Restored product tasks differ*'}
   if(-not$refused){throw ('A restored task with a different '+$fault+' was accepted.')}
  }
  [IO.File]::WriteAllText((Join-Path $OutRoot 'scheduler.json'),$restored)
  $row=@(($restored|ConvertFrom-Json).tasks|Where-Object folder -CEQ '\')[0];$user='S-1-5-21-1-2-3-1001'
  $pairs=[ordered]@{
   'registration audit ACE'=@{xml=$row.xml.Replace('</SecurityDescriptor></RegistrationInfo>','S:(AU;SA;FA;;;WD)</SecurityDescriptor></RegistrationInfo>')},@{xml=$row.xml.Replace('</SecurityDescriptor></RegistrationInfo>','S:(AU;FA;FA;;;WD)</SecurityDescriptor></RegistrationInfo>')}
   'quoted condition'=@{security=$row.security+'(XA;;FA;;;WD;(@User.Title == "Level )) one"))'},@{security=$row.security+'(XA;;FA;;;WD;(@User.Title == "Level )) two"))'}
   'allow and deny order'=@{security=('O:BAG:SYD:(D;;FA;;;'+$user+')(A;;FA;;;'+$user+')')},@{security=('O:BAG:SYD:(A;;FA;;;'+$user+')(D;;FA;;;'+$user+')')}
  }
  foreach($pair in $pairs.Keys){
   $rows=@(foreach($change in $pairs[$pair]){$copy=$row|ConvertTo-Json -Depth 5|ConvertFrom-Json;foreach($name in $change.Keys){$copy.$name=$change[$name]};$copy})
   if(-not(Test-RehearsalTasks @($rows[0]) @($rows[0])) -or (Test-RehearsalTasks @($rows[0]) @($rows[1]))){throw ('A task with a different '+$pair+' was accepted.')}
  }
 }
 'FailedStop'{
  $entry=Start-FixtureJourney
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc=(Get-FixtureBirth 16);imagePath='fixture-host'} 'backend'|Out-Null
  $script:FixtureStuck=$true;$script:FixtureInstalled=$true;$script:FixtureUninstalls=0
  function Remove-HarnessEntry($Entry){if($Entry.purpose -eq 'backend' -and $script:FixtureStuck){throw 'Fixture backend did not stop.'};Set-HarnessEntryState $Entry.id 'absent'}
  $registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*backend writer (process 999997)*Teardown stopped*' -or $script:FixtureUninstalls -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A failed writer stop did not halt teardown before any registry write or uninstall: '+$halted)}
  Set-FixturePresetApplied;$script:FixtureStuck=$false
  $refused=$false;try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$refused=$_.Exception.Message -like 'Remove only the ledger-owned test installation*'}
  $persisted=Get-HarnessEntryById $entry.id
  if(-not$refused -or -not$persisted.metadata.preset.restored -or $persisted.metadata.restored){throw 'Recovery with the installation present did not repair the preset and refuse the rest.'}
  Assert-RehearsalPreset $persisted.metadata.preset
  $script:FixtureInstalled=$false;Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
 }
 'CimFailure'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry;Start-RehearsalApp $entry;Start-FixturePreset $entry
  Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false;$script:FixtureCimDown=$true} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike 'CIM query failed*' -or $persisted.metadata.outputsReady -or $persisted.state -cne 'active'){throw ('A failed writer check did not halt teardown before the output snapshot: '+$halted)}
  [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'final generated app settings');$script:FixtureCimDown=$false
  Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
 }
 'InstallerChild'{
  $temp=Join-Path $OutRoot 'temp';[IO.Directory]::CreateDirectory((Join-Path $temp 'is-FIXTURE.tmp'))|Out-Null;$env:TMPDIR=$temp
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true;$script:FixtureSawChild=$false
  Set-FixtureProcess 999996 999995 'other-setup.tmp' 21 (Join-Path $temp 'is-FIXTURE.tmp/other-setup.tmp');Add-FixtureEvent 999995 999999 'candidate-setup.exe' 20;Add-FixtureEvent 999996 999995 'other-setup.tmp' 21
  $uninstall={if(@(Get-FixtureProcessRows).Count){$script:FixtureSawChild=$true};$script:FixtureInstalled=$false}
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} $uninstall $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*no proof of ownership*999996 (other-setup.tmp)*' -or -not$script:FixtureInstalled -or $script:FixtureSawChild){throw ('A traced installer child without proof of ownership did not halt teardown: '+$halted)}
  Remove-FixtureProcess 999996;Set-FixtureProcess 999996 999995 'candidate-setup.tmp' 21 (Join-Path $temp 'is-FIXTURE.tmp/candidate-setup.tmp')
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} $uninstall $result
  if($script:FixtureSawChild -or $script:FixtureInstalled -or @(Get-FixtureProcessRows).Count){throw 'The uninstaller ran while a traced installer child was live.'}
  Assert-FixtureRestored
 }
 'QueuedBeforeUninstall'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  Add-HarnessEntry 'process' @{pid=999995;creationTimeFileTimeUtc=(Get-FixtureBirth 20);imagePath='candidate-setup.exe'} 'descendant'|Out-Null;Set-FixtureProcess 999995 999999 'candidate-setup.exe' 20
  $script:FixtureInstalled=$true;$script:FixtureUninstalls=0;$remove=${function:Remove-HarnessEntry}
  function Remove-HarnessEntry($Entry){if($Entry.identity.pid -eq 999995){Set-FixtureProcess 999996 999995 'candidate-setup.tmp' 21;Add-FixtureEvent 999996 999995 'candidate-setup.tmp' 21 1};& $remove $Entry}
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*no proof of ownership*999996 (candidate-setup.tmp)*' -or $script:FixtureUninstalls -or -not$script:FixtureInstalled -or (Get-HarnessEntryById $entry.id).state -cne 'active' -or $script:FixtureQueue.Count -ne 1){throw ('A live installer child whose start event was still queued did not hold the uninstall: '+$halted)}
 }
 'QueuedAfterUninstall'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $uninstall={
   $setup=Add-HarnessEntry 'process' @{pid=999994;creationTimeFileTimeUtc=(Get-FixtureBirth 30);imagePath='unins000.exe'} 'uninstall'
   Set-FixtureProcess 999993 999994 'unins000.tmp' 31;Add-FixtureEvent 999993 999994 'unins000.tmp' 31 1
   Set-HarnessEntryState $setup.id 'removed';$script:FixtureInstalled=$false
  }
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} $uninstall $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999993 (unins000.tmp)*' -or $persisted.metadata.outputsReady -or $persisted.state -cne 'active'){throw ('A live uninstaller child whose start event was still queued did not halt teardown before the output snapshot: '+$halted)}
  [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'final generated app settings');Remove-FixtureProcess 999993
  Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
  if([IO.File]::ReadAllText((Join-Path (Get-HarnessEntryById $entry.id).metadata.paths[0].generated 'settings.json')) -cne 'final generated app settings'){throw 'Recovery did not capture the output the writer left before it exited.'}
 }
 'RecoveryOrphan'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  Add-HarnessEntry 'process' @{pid=999986;creationTimeFileTimeUtc=(Get-FixtureBirth 20);imagePath='candidate-setup.exe'} 'descendant'|Out-Null;Set-FixtureProcess 999985 999986 'candidate-setup.tmp' 22
  $script:Harness.Nonce='fixture-recovery';$registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')
  $halted='';try{Restore-RehearsalRecovery $entry {$false}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999985 (candidate-setup.tmp)*' -or $persisted.metadata.preset.restored -or $persisted.metadata.restored -or $persisted.metadata.outputsReady -or $persisted.state -cne 'active' -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json'))){throw ('Recovery repaired or completed while an orphaned installer child was live: '+$halted)}
  Write-RehearsalRegistryValue 'CurrentUser' $explorer 'HideFileExt' @{exists=$true;type=4;data='AAAAAA=='};Remove-FixtureProcess 999985
  Restore-RehearsalRecovery $entry {$false};Assert-FixtureRestored
 }
 'RunnerChild'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $runner=Add-HarnessEntry 'process' @{pid=999998;creationTimeFileTimeUtc=(Get-FixtureBirth 0);imagePath='fixture-runner'} 'interactive-child' 'runner'
  Set-FixtureProcess 999998 4242 'fixture-runner' 0;Set-FixtureProcess 999984 999998 'conhost.exe' 1
  $script:FixtureInstalled=$true
  $uninstall={Set-FixtureProcess 999983 999998 'unins000.exe' 40;Add-FixtureEvent 999983 999998 'unins000.exe' 40;$script:FixtureInstalled=$false}
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} $uninstall $result
  if(@(Get-FixtureProcessRows|Where-Object id -EQ 999983).Count){throw 'A child the runner started after the run began was not stopped.'}
  Assert-FixtureRestored
  if((Get-HarnessEntryById $runner.id).state -cne 'active' -or @(Get-FixtureProcessRows|Where-Object {$_.id -in 999998,999984}).Count -ne 2){throw 'The writer gate stopped the runner or its console host.'}
 }
 'PidReuse'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  foreach($retired in @(@(999982,20,'candidate-setup.exe'),@(999980,60,'unins000.exe'))){$receipt=Add-HarnessEntry 'process' @{pid=$retired[0];creationTimeFileTimeUtc=(Get-FixtureBirth $retired[1]);imagePath=$retired[2]} 'descendant';Set-HarnessEntryState $receipt.id 'removed'}
  foreach($process in @(@(999982,4242,'foreign.exe',50),@(999981,999982,'foreign-child.exe',55),@(999979,999980,'unins000.tmp',61),@(999980,4242,'foreign-reuse.exe',70))){Set-FixtureProcess @process;Add-FixtureEvent @process}
  $script:FixtureInstalled=$false
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {} $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*no proof of ownership*999979 (unins000.tmp)*' -or $halted -like '*999981*'){throw ('The gate matched a parent by PID without its birth: '+$halted)}
  Remove-FixtureProcess 999979
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {} $result
  if(@(Get-FixtureProcessRows|Where-Object {$_.id -in 999982,999981,999980}).Count -ne 3){throw 'The writer gate stopped a process outside the run.'}
  Assert-FixtureRestored
 }
 'FailedWrite'{
  $entry=Start-FixtureJourney
  $script:FixtureInstalled=$true;$script:FixtureUninstalls=0;$write=${function:Write-RehearsalRegistryValue}
  function Write-RehearsalRegistryValue{if($script:FixtureFault -in $args[0],$args[2]){throw 'Fixture registry write failed.'};& $write @args}
  foreach($phase in @(@{fault='CurrentUser';written=0},@{fault='Hidden';written=1})){
   $script:FixtureFault=$phase.fault
   $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
   $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
   $claims=@($result.errors|Where-Object {$_ -like 'The harness made*'})
   if($halted -notlike '*could not be written back: Fixture registry write failed.' -or $script:FixtureUninstalls -or (Get-HarnessEntryById $entry.id).state -cne 'active' -or $result.early -ne $phase.written -or ($result.restoredBy -ceq 'harness') -ne [bool]$phase.written -or $claims.Count -ne $phase.written -or ($phase.written -and $claims[0] -notlike 'The harness made 1 restore write(s) before the uninstall*')){throw ('Repair evidence counted a write that did not land: '+$halted+' early='+$result.early+' restoredBy='+$result.restoredBy+' '+($result.errors -join ' '))}
  }
 }
 'HelperWorker'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true;$script:FixtureUninstalls=0
  Set-FixtureProcess 999989 999990 'candidate-worker.exe' 22;Add-FixtureEvent 999990 999999 'candidate-helper.exe' 20 3;Add-FixtureEvent 999989 999990 'candidate-worker.exe' 22 3
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999989 (candidate-worker.exe)*' -or $script:FixtureUninstalls -or $persisted.metadata.outputsReady -or $persisted.metadata.preset.restored -or $persisted.state -cne 'active'){throw ('The worker of an exited helper passed the gate before its start records arrived: '+$halted+' uninstalls='+$script:FixtureUninstalls)}
  Remove-FixtureProcess 999989;Set-FixtureProcess 999989 999990 'candidate-worker.exe' 22 (Join-Path $OutRoot 'install/candidate-worker.exe')
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result
  if(@(Get-FixtureProcessRows|Where-Object id -EQ 999989).Count -or $script:FixtureUninstalls -ne 1){throw 'A worker running from the installation folder was not stopped before the uninstall.'}
  Assert-FixtureRestored
 }
 'TraceClock'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  Add-FixtureEvent 999988 999999 'candidate-helper.exe' 22;Set-FixtureProcess 999987 999988 'candidate-worker.exe' 21;Add-FixtureEvent 999987 999988 'candidate-worker.exe' 23
  $script:Harness.Nonce='fixture-recovery'
  $halted='';try{Restore-RehearsalRecovery $entry {$false}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999987 (candidate-worker.exe)*' -or $persisted.metadata.preset.restored -or $persisted.metadata.restored -or $persisted.metadata.outputsReady -or $persisted.state -cne 'active'){throw ('Recovery compared a trace time with a process-table time and passed a live child: '+$halted)}
 }
 'ReusedParent'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  Add-FixtureEvent 999978 999999 'candidate-helper.exe' 20;Set-FixtureProcess 999977 999978 'candidate-worker.exe' 20.5;Set-FixtureProcess 999978 4242 'foreign-reuse.exe' 21;Add-FixtureEvent 999978 4242 'foreign-reuse.exe' 21
  $script:Harness.Nonce='fixture-recovery'
  $halted='';try{Restore-RehearsalRecovery $entry {$false}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999977 (candidate-worker.exe)*' -or $halted -like '*999978*' -or $persisted.metadata.restored -or $persisted.state -cne 'active' -or @(Get-FixtureProcessRows|Where-Object {$_.id -in 999977,999978}).Count -ne 2){throw ('A reused parent PID hid a live worker: '+$halted)}
 }
 'ForeignEvent'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $retired=Add-HarnessEntry 'process' @{pid=999976;creationTimeFileTimeUtc=(Get-FixtureBirth 20);imagePath='candidate-setup.exe'} 'descendant';Set-HarnessEntryState $retired.id 'removed'
  Add-FixtureEvent 999976 4242 'foreign.exe' 24;Set-FixtureProcess 999975 999976 'foreign-child.exe' 25;Add-FixtureEvent 999975 999976 'foreign-child.exe' 25
  $script:Harness.Nonce='fixture-recovery'
  $other=Add-HarnessEntry 'process' @{pid=999975;creationTimeFileTimeUtc=(Get-FixtureBirth 25);imagePath='foreign-child.exe'} 'descendant'
  $halted='';try{Restore-RehearsalRecovery $entry {$false}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*no proof of ownership*999975 (foreign-child.exe)*' -or (Get-HarnessEntryById $other.id).state -cne 'active' -or -not@(Get-FixtureProcessRows|Where-Object id -EQ 999975).Count -or $persisted.metadata.restored -or $persisted.state -cne 'active'){throw ('A foreign child was stopped with another invocation''s receipt: '+$halted)}
 }
 'HealthyGate'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $install=Join-Path $OutRoot 'install'
  Add-HarnessEntry 'process' @{pid=999998;creationTimeFileTimeUtc=(Get-FixtureBirth 0);imagePath='fixture-runner'} 'interactive-wrapper' 'runner'|Out-Null;Set-FixtureProcess 999998 4242 'fixture-runner' 0
  Set-FixtureProcess $PID 999998 'pwsh' 12 'pwsh' ('pwsh -File "'+(Join-Path $install 'tool.ps1')+'"')
  Set-FixtureProcess 999960 999999 'RooIndustries.OptimizationSuite.Host.exe' 30 (Join-Path $install 'RooIndustries.OptimizationSuite.Host.exe');Set-FixtureProcess 999959 999960 'powershell.exe' 31
  $retired=Add-HarnessEntry 'process' @{pid=999958;creationTimeFileTimeUtc=(Get-FixtureBirth 20);imagePath='candidate-setup.exe'} 'descendant';Set-HarnessEntryState $retired.id 'removed'
  Set-FixtureProcess 999958 4242 'foreign.exe' 40;Add-FixtureEvent 999958 4242 'foreign.exe' 40;Set-FixtureProcess 999957 999958 'foreign-child.exe' 41
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result
  $left=@(Get-FixtureProcessRows|ForEach-Object id)
  if(@($left|Where-Object {$_ -in 999960,999959}).Count -or @($left|Where-Object {$_ -in $PID,999998,999958,999957}).Count -ne 4 -or @(Get-HarnessEntries|Where-Object {$_.kind -eq 'process' -and $_.identity.pid -eq $PID}).Count){throw ('The gate stopped the wrong processes; left: '+($left -join ','))}
  Assert-FixtureRestored
 }
 'UndoAfterGate'{
  $entry=Start-FixtureJourney
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc=(Get-FixtureBirth 16);imagePath='fixture-host'} 'backend'|Out-Null
  $script:FixtureStuck=$true;$script:FixtureInstalled=$true;$script:FixtureSteps=[Collections.Generic.List[string]]::new()
  function Remove-HarnessEntry($Entry){if($Entry.purpose -eq 'backend'){if($script:FixtureStuck){throw 'Fixture backend did not stop.'};$script:FixtureSteps.Add('stop')};Set-HarnessEntryState $Entry.id 'absent'}
  $undo={$script:FixtureSteps.Add('undo');Undo-FixturePreset;$result.undone=$true}
  $registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result $undo}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*backend writer (process 999997)*Teardown stopped*' -or $script:FixtureSteps.Count -or -not$script:FixtureInstalled -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A restore path ran before a live writer stopped: '+$halted+' '+($script:FixtureSteps -join ','))}
  $script:FixtureStuck=$false
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result $undo
  if(($script:FixtureSteps -join ',') -cne 'stop,undo' -or $result.restoredBy -cne 'product' -or $result.early -or $result.late){throw ('The product Undo did not run first once the writers stopped: '+($script:FixtureSteps -join ',')+' restoredBy='+$result.restoredBy+' '+($result.errors -join ' '))}
  Assert-FixtureRestored
 }
 'NoOpRepair'{
  Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$false};foreach($path in $tweakState,'SOFTWARE\RooIndustriesOptimizationSuite\Tweaks','SOFTWARE\RooIndustriesOptimizationSuite'){Remove-RehearsalRegistryKey 'LocalMachine' $path}
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $uninstall={Write-RehearsalRegistryValue 'LocalMachine' 'SOFTWARE\RooIndustriesOptimizationSuite' 'Leftover' @{exists=$true;type=4;data='AQAAAA=='};$script:FixtureInstalled=$false;$script:FixtureRegistry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')}
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} $uninstall $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike 'Windows settings recovery differs from as found*' -or $script:FixtureRegistry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or $result.early -or $result.late -or $result.restoredBy -cne 'product' -or @($result.errors|Where-Object {$_ -like 'The harness made*'}).Count){throw ('A repair that changed nothing was counted: '+$halted+' late='+$result.late+' restoredBy='+$result.restoredBy+' '+($result.errors -join ' '))}
 }
 'KeyWithoutUndo'{
  $entry=Start-FixtureJourney;Undo-FixturePreset
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result
  if($result.early -ne 1 -or $result.late -or $result.restoredBy -cne 'harness' -or -not@($result.errors|Where-Object {$_ -like 'The harness made 1 restore write(s) before the uninstall*'}).Count){throw ('A recovery key put-back without a completed product Undo was not counted: early='+$result.early+' restoredBy='+$result.restoredBy+' '+($result.errors -join ' '))}
  Assert-FixtureRestored
 }
 'TaskWhitespace'{
  $row=@((Read-Fixture 'scheduler.json').tasks)[0];$data='<Data><SecurityDescriptor>fixture payload</SecurityDescriptor></Data>'
  $rows=@(foreach($xml in '<Data> </Data>','<Data></Data>'){$copy=$row|ConvertTo-Json -Depth 5|ConvertFrom-Json;$copy.xml=$row.xml.Replace($data,$xml);$copy})
  if(-not(Test-RehearsalTasks @($rows[0]) @($rows[0])) -or (Test-RehearsalTasks @($rows[0]) @($rows[1]))){throw 'Task data holding a single space compared equal to empty task data.'}
  $scheduler=Read-Fixture 'scheduler.json';$scheduler.tasks[0].xml=$rows[0].xml;Write-Fixture 'scheduler.json' $scheduler
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Restore-RehearsalState $entry
  $stored=@((Read-Fixture 'scheduler.json').tasks|Where-Object {$_.folder -ceq '\' -and $_.xml -clike '*<Data> </Data>*'})
  if($stored.Count -ne 1 -or $stored[0].xml -cnotmatch '\n +<RegistrationInfo>' -or $stored[0].security -cnotlike '*D:AI(A;;*' -or (Get-HarnessEntryById $entry.id).state -cne 'restored'){throw 'A task with whitespace data was not restored in the form Windows stores it.'}
 }
 'DirectRestoreFails'{
  $entry=Start-FixtureJourney
  $script:FixtureInstalled=$true;$script:FixtureUninstalls=0;$script:FixtureWriteFault=$true;$write=${function:Write-RehearsalRegistryValue}
  function Write-RehearsalRegistryValue{if($script:FixtureWriteFault -and $args[0] -ceq 'CurrentUser'){throw 'Fixture registry write failed.'};& $write @args}
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  if($halted -notlike '*could not be written back: Fixture registry write failed.' -or $script:FixtureUninstalls -or -not$script:FixtureInstalled -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A failed direct restore did not hold the uninstall: '+$halted)}
  $script:FixtureWriteFault=$false
  $refused=$false;try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$refused=$_.Exception.Message -like 'Remove only the ledger-owned test installation*'}
  $persisted=Get-HarnessEntryById $entry.id
  if(-not$refused -or -not$persisted.metadata.preset.restored){throw 'Recovery after the write fault cleared did not repair the preset.'}
  Assert-RehearsalPreset $persisted.metadata.preset
 }
 'KeyOnly'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BAUG'};$script:FixtureInstalled=$false} $result
  if($result.restoredBy -cne 'harness' -or $result.late -ne 1 -or $result.early -or -not@($result.errors|Where-Object {$_ -like '*1 preset repair write(s) after the uninstall*'}).Count){throw ('A receipt-only repair after the uninstall was not reported: '+$result.restoredBy+' '+($result.errors -join ' '))}
  Assert-FixtureRestored
 }
 {$_ -in 'FailedUninstall','CleanUninstall'}{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {Set-FixturePresetApplied;if($Case -eq 'FailedUninstall'){throw 'Fixture uninstall failed.'};$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  Assert-RehearsalPreset $persisted.metadata.preset
  if(($Case -eq 'FailedUninstall') -ne ($halted -like 'Test installation remains*') -or $result.restoredBy -cne 'harness' -or $result.late -ne 3 -or -not$persisted.metadata.preset.restored -or -not@($result.errors|Where-Object {$_ -like '*3 preset repair write(s) after the uninstall*'}).Count){throw ('The repair after the uninstall was not restored and reported by the harness: '+$halted+' '+($result.errors -join ' '))}
  if($Case -eq 'FailedUninstall'){if($persisted.metadata.restored -or -not$script:FixtureInstalled){throw 'A failed uninstall reported the app state restored.'}}
  else{Assert-FixtureRestored}
 }
 'OtherAccount'{
  $entry=Start-FixtureJourney
  $files=@('ledger.json','registry.json','markers.json','scheduler.json');$before=@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)})
  function Get-RehearsalCurrentSid{'another-fixture-user'}
  $refused=$false;try{Restore-RehearsalState $entry}catch{$refused=$_.Exception.Message -like '*account fixture-user.*nothing was changed*'}
  if(-not$refused -or (@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)}) -join ',') -cne ($before -join ',') -or -not(Test-HarnessPath $entry.metadata.paths[0].saved)){throw 'Recovery under another account was not refused before any change.'}
 }
 'Conflict'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry
  [IO.Directory]::CreateDirectory($paths[0])|Out-Null;[IO.File]::WriteAllText((Join-Path $paths[0] 'foreign'),'unproved output')
  $refused=$false;try{Restore-RehearsalState $entry}catch{$refused=$true};if(-not$refused -or -not(Test-HarnessPath ($paths[0]+'.rehearsal-fixture'))){throw 'Unproved destination was overwritten.'}
 }
 'BeforeOutput'{
  $entry=Save-RehearsalState $paths $roots;$row=$entry.metadata.paths[0]
  $entry.metadata.started=$true;$row.movePlanned=$true;Set-RehearsalJournal $entry $entry.metadata
  Move-RehearsalPath $paths[0] $row.saved
  $staging=$paths[0]+'.owned';[IO.Directory]::CreateDirectory($staging)|Out-Null
  $row['claim']=(& stat -c '%d:%i:%W' -- $staging);Set-RehearsalJournal $entry $entry.metadata
  Move-RehearsalPath $staging $paths[0];[IO.File]::WriteAllText((Join-Path $paths[0] 'generated'),'old app wrote before the output checkpoint')
  Restore-RehearsalPaths $entry
  Child 'Recover' $OutRoot
  if([IO.File]::ReadAllText((Join-Path $row.generated 'generated')) -cne 'old app wrote before the output checkpoint'){throw 'Pre-checkpoint app output was lost.'}
 }
 'Reordered'{
  $entry=Save-RehearsalState $paths $roots
  function Reverse-Properties($Value){
   if($null -eq $Value){return $null}
   if($Value -is [Collections.IDictionary] -or $Value -is [pscustomobject]){$r=[ordered]@{};$names=@($(if($Value -is [Collections.IDictionary]){$Value.Keys}else{$Value.PSObject.Properties.Name})|Sort-Object -Descending);foreach($name in $names){$r[$name]=Reverse-Properties $Value.$name};return $r}
   if($Value -is [Collections.IEnumerable] -and $Value -isnot [string]){return ,@(foreach($item in $Value){Reverse-Properties $item})};return $Value
  }
  Write-Fixture 'ledger.json' (Reverse-Properties (Read-Fixture 'ledger.json'));Child 'Recover' $OutRoot
 }
 'ChangedField'{
  $entry=Save-RehearsalState $paths $roots
  $original=[IO.File]::ReadAllText((Join-Path $OutRoot 'ledger.json'))
  foreach($field in 'relative','directory','attributes','created','written','security','sha256','task.xml','task.security','task.enabled','task.user','task.logonType','marker.kind','marker.value','marker.name','parent.exists'){
   $ledger=$original|ConvertFrom-Json;$state=$ledger.entries[0].metadata
   switch -Regex ($field){
    '^task\.'{$name=$field.Substring(5);$state.tasks[0].$name=$(if($name -eq 'enabled'){-not$state.tasks[0].enabled}elseif($name -eq 'logonType'){5}else{'changed'});break}
    '^marker\.'{$state.markers.values[0].($field.Substring(7))='changed';break}
    '^parent\.'{$state.markers.parents[0].exists=$false;break}
    default{$item=$state.paths[0].before.items[0];$item.$field=$(if($field -eq 'directory'){-not$item.directory}elseif($field -in 'created','written','attributes'){[long]$item.$field+1}else{'changed'})}
   }
   Write-Fixture 'ledger.json' $ledger
   $refused=$false;try{Restore-RehearsalState $entry}catch{$refused=$true};if(-not$refused){throw ('A changed snapshot field was ignored: '+$field)}
  }
 }
 'Runner'{
  $entry=Save-RehearsalState $paths $roots
  $runner=Add-HarnessEntry 'process' @{pid=999998;creationTimeFileTimeUtc=(Get-FixtureBirth 0);imagePath='fixture-wrapper'} 'interactive-wrapper' 'runner'
  Suspend-RehearsalState $entry;Restore-RehearsalState $entry
  if((Get-HarnessEntryById $runner.id).state -cne 'active'){throw 'Recovery stopped the supervising runner.'}
 }
 'ReplacedRoot'{
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry
  Move-RehearsalPath $paths[0] ($paths[0]+'.replaced');[IO.Directory]::CreateDirectory($paths[0])|Out-Null
  foreach($action in @({Save-RehearsalOutputs $entry},{Restore-RehearsalState $entry})){
   $refused=$false;try{& $action}catch{$refused=$true};if(-not$refused){throw 'A replacement root was accepted as owned output.'}
  }
  if(-not(Test-HarnessPath $entry.metadata.paths[0].saved)){throw 'Original archive was lost.'}
 }
}
