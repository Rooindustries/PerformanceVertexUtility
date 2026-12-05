param([Parameter(Mandatory)][string]$OutRoot,[string]$ToolRoot,
 [ValidateSet('All','Journey','JourneyEmpty','Recover','Compare','Untouched','TasksReady','TasksRunning','ForeignAccount','ForeignRoot','Atomic','Verify','Conflict','Reordered','ChangedField','BeforeOutput','Unsupported','Runner','ReplacedRoot','SelectedRoot','PreviousJournal','ReplaceError','ForeignJournal','CorruptPrimary','LateCommit','TeardownChange','OtherAccount','TasksNormalized','TaskAceChanged','FailedStop','FailedUninstall','CleanUninstall','CimFailure','DirectRestoreFails','FailedWrite','TaskWhitespace','UndoAfterGate','LegacyImage','LateValue','OutsideHidden','OutsideFileExt','CommittedNoUndo','InterruptedCompletion','KeyDigest','RaceBeforeUninstall','RaceAfterUninstall','RaceRecovery','OutsideAfterUninstall','RecoveryEvidence','RepeatOutside','RepeatAccount','RepeatLegacy','EmptyBeforeUninstall','EmptyRecovery','HardWrite','TransientOriginal','ReviewedOriginal','CleanupRecovery','CleanupTeardown','InstalledReadFails','SidFails','EndStateTeardown','EndStateRecovery','EndStatePass','DamagedKey','UndoKeyKept','UndoValueLeft','HealthyRecord','CommittedRecord','RecordPending','RecordProfile','RecordUnparsed','RecordClear','StatusHeld','ScopeNames','CleanupHost','CatalogOffered','CatalogUnsupported','CatalogNone','CatalogDataLoss','RecordKind','RecordFields','LatePending')][string]$Case='All',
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
foreach($name in 'Invoke-HarnessCheckpoint','Read-HarnessLedger','Get-HarnessLedgerGeneration','Invoke-HarnessLedger','Add-HarnessEntry','Get-HarnessEntries','Get-HarnessEntryById','Set-HarnessEntryState','Complete-HarnessInvocation'){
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
class FixtureRegistryNative{
 static [bool] Replace([Microsoft.Win32.RegistryHive]$Hive,[string]$Path,[string]$Name,[uint32]$ExpectedType,[byte[]]$Expected,[bool]$Exists,[uint32]$Type,[byte[]]$Data){
  $now=@(@((Read-RehearsalRegistryKey ([string]$Hive) $Path).values)|Where-Object {$_ -and $_.name -ieq $Name})
  if($now.Count -ne 1 -or [uint32]$now[0].type -ne $ExpectedType -or [string]$now[0].data -cne [Convert]::ToBase64String($Expected)){return $false}
  Write-RehearsalRegistryValue ([string]$Hive) $Path $Name @{exists=$Exists;type=[int]$Type;data=[Convert]::ToBase64String($Data)}
  return $true
 }
}
function Get-RehearsalRegistryNative{[FixtureRegistryNative]}
function Remove-FixtureRegistryKey([string]$Hive,[string]$Path){
 $key=Read-RehearsalRegistryKey $Hive $Path
 if(-not$key -or @($key.values).Count -or @($key.subkeys).Count){return}
 $registry=Read-Fixture 'registry.json';$registry.keys=@(@($registry.keys)|Where-Object {$_ -and $_.id -cne ($Hive+'\'+$Path)});Write-Fixture 'registry.json' $registry
}
$explorer='Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced';$tweakState='SOFTWARE\RooIndustriesOptimizationSuite\Tweaks\fixture-user'
$script:FixtureApplied=[ordered]@{HideFileExt=@{exists=$true;type=4;data='AAAAAA=='};Hidden=@{exists=$true;type=4;data='AQAAAA=='}}
$script:FixtureContext='"schemaVersion":1,"context":{"owner":{"userSid":"fixture-user"},"storeId":"fixture-store","windowsBuild":26100,"edition":"Professional"},"createdKeys":[],"history":[],"notices":[]'
$script:FixtureClear=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{'+$script:FixtureContext+',"revision":"r2","profiles":[],"held":[]}'))
$script:FixtureHeld=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{'+$script:FixtureContext+',"revision":"r1","profiles":[{"id":"upgrade-rehearsal-fixture"}],"held":[{"original":{"id":"fixture-value"}}]}'))
$script:FixtureUndone=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{'+$script:FixtureContext+',"revision":"r3","profiles":[],"held":[]}'))
function Get-FixtureSha([string]$Data){[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Convert]::FromBase64String($Data)))}
function Set-FixturePresetApplied{
 foreach($name in $script:FixtureApplied.Keys){Write-RehearsalRegistryValue 'CurrentUser' $explorer $name $script:FixtureApplied[$name]}
 Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BAUG'}
}
function Undo-FixturePreset{
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'HideFileExt' @{exists=$true;type=4;data='AQAAAA=='}
 Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=1;data='MQAAAA=='}
 Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BwgJ'}
}
function New-FixtureSetting([string]$Id,[string]$Hive,[int]$Dword,[int]$Maximum,[string[]]$DataLoss=@()){@{id=$Id;name=$Id;minimumBuild=10240;maximumBuild=$Maximum;options=@(@{id='on';name='On';dataLoss=$DataLoss;changes=@(@{address=@{hive=$Hive;view='Registry64';keyPath=$explorer;kind='value';valueName=$Id};dword=$Dword})})}}
function Save-FixturePreset($Entry){Save-RehearsalPreset $Entry (New-RehearsalPreset 'fixture-user' @(foreach($name in $script:FixtureApplied.Keys){$address=@{hive='CurrentUser';view='Registry64';kind='value';keyPath=$explorer;valueName=$name};@{address=$address;original=(Read-RehearsalPresetValue $address);applied=$script:FixtureApplied[$name]}}))}
function Start-FixturePreset($Entry){
 Save-FixturePreset $Entry
 Invoke-RehearsalMutation $Entry 'preset-apply' {Set-FixturePresetApplied}
}
function Start-FixtureJourney{$entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry;Start-RehearsalApp $entry;Start-FixturePreset $entry;return $entry}
function Get-CimInstance([string]$Class){if($Class -cne 'Win32_Process'){throw 'Unexpected fixture query.'};if($script:FixtureCimDown){throw 'CIM query failed: RPC server is unavailable.'};@($script:FixtureProcesses|Where-Object {$_})}
function Get-HarnessProcess([int]$ProcessId){$row=@(Get-HarnessEntries|Where-Object {$_.kind -eq 'process' -and $_.identity.pid -eq $ProcessId -and $_.state -eq 'active'});if($row.Count){[pscustomobject]@{Nonce=$row[0].nonce}}}
function Launch{
 Add-HarnessEntry 'process' @{pid=999999;creationTimeFileTimeUtc='fixture-birth';imagePath='fixture-app'} 'app'|Out-Null
 [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'generated app settings')
 [IO.File]::WriteAllText((Join-Path $OutRoot 'fresh/history.json'),'generated undo history')
 if($Case -eq 'JourneyEmpty'){
  $markers=Read-Fixture 'markers.json';foreach($parent in $markers.parents){$parent.exists=$true}
  $markers.values=@(@{name=(Join-Path $OutRoot 'data');kind='String';value='generated owner'});Write-Fixture 'markers.json' $markers
 }
}
function Remove-HarnessEntry($Entry){Set-HarnessEntryState $Entry.id 'absent'}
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
 if($Case -eq 'JourneyEmpty'){Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$false};foreach($path in $tweakState,'SOFTWARE\RooIndustriesOptimizationSuite\Tweaks','SOFTWARE\RooIndustriesOptimizationSuite'){Remove-FixtureRegistryKey 'LocalMachine' $path}}
 Write-Fixture 'ledger.json' @{frameId='fixture';manifestSha256='fixture-hash';machine=$env:COMPUTERNAME;entries=@();invocations=@()}
 Write-Fixture 'before.json' @{paths=@(foreach($name in 'data','fresh','shortcut.lnk'){Get-RehearsalPathState (Join-Path $OutRoot $name)});tasks=$tasks;markers=(Read-Fixture 'markers.json');registry=(Read-Fixture 'registry.json')}
}
$script:FixtureOutside=@{exists=$true;type=4;data='AgAAAA=='}
function Assert-FixtureHeld($Entry,[string]$Halted,[string]$Expected,$Registry,[string]$Phase){
 $persisted=Get-HarnessEntryById $Entry.id
 $changed=$(if($Registry){$Registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json'))}else{$false})
 $uninstalled=-not$script:FixtureInstalled
 if($Halted -notlike $Expected -or $changed -or -not(Test-RehearsalSnapshot $script:FixtureOutside (Read-RehearsalPresetValue @{hive='CurrentUser';keyPath=$explorer;valueName=$(if($Expected -like '*HideFileExt*'){'HideFileExt'}else{'Hidden'})})) -or ($Phase -eq 'before') -eq $uninstalled -or $persisted.metadata.outputsReady -or -not(Test-HarnessPath $persisted.metadata.paths[0].saved) -or $persisted.state -cne 'active' -or $persisted.metadata.restored -or $persisted.metadata.preset.restored){throw ('A preset value another program changed did not hold teardown at the preset gate '+$Phase+' the uninstall: '+$Halted+' uninstalled='+$uninstalled+' outputsReady='+$persisted.metadata.outputsReady)}
}
function Invoke-FixtureRehearsal([scriptblock]$Select,[switch]$RealCompletion){
 $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $ToolRoot 'Invoke-UpgradeRehearsal.ps1'),[ref]$tokens,[ref]$errors)
 foreach($node in $ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and ($node.Name -clike 'Preset*' -or $node.Name -ceq 'Test-PresetUndo' -or $node.Name -ceq 'Finish')},$true)){Invoke-Expression $node.Extent.Text}
 function Assert-HarnessHostLease{};function Save([string]$Name,$Value){Write-Fixture $Name $Value};function Check([string]$name,$observed,[bool]$passed){$script:FixtureChecks=@(@($script:FixtureChecks|Where-Object {$_})+@(@{check=$name;status=$(if($passed){'pass'}else{'fail'});observed=$observed}));Write-Fixture 'checks.json' $script:FixtureChecks;if(-not$passed){throw ('Check failed: '+$name)}}
 if(-not$RealCompletion){function Complete-HarnessInvocation([string]$Status){$Status}}
 & ([scriptblock]::Create((& $Select $ast)))
}
function Invoke-FixtureRecovery([string]$RestoreStateId,[switch]$RealCompletion){Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -ceq '$RestoreStateId'},$true).Extent.Text} -RealCompletion:$RealCompletion}
function Get-FixtureRegistryView($Registry){$record='LocalMachine\'+$tweakState;@(@($Registry.keys)|Where-Object {$_ -and $_.id -cne $record -and -not($record.StartsWith($_.id+'\') -and -not@(@($_.values)|Where-Object {$_}).Count)})}
function Invoke-FixtureStartCheck{Invoke-FixtureRehearsal {param($ast) $check=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike 'Assert-RehearsalRecordClear *'},$true);if(-not$check){throw 'The rehearsal has no start check.'};$check.Extent.Text}}
function Assert-FixtureRestored{
 $before=Read-Fixture 'before.json'
 foreach($path in $before.paths){Assert-RehearsalPathState $path $path.path}
 $tasks=@((Read-Fixture 'scheduler.json').tasks|Where-Object folder -CEQ '\'|Sort-Object name)
 if(-not(Test-RehearsalTasks $before.tasks $tasks) -or (@($before.tasks|Sort-Object name|ForEach-Object state) -join ',') -cne (@($tasks|ForEach-Object state) -join ',')){throw 'Original fixture tasks differ.'}
 $markers=Read-Fixture 'markers.json'
 if(-not(Test-RehearsalSnapshot $before.markers $markers)){throw 'Original fixture markers differ.'}
 if(-not(Test-RehearsalSnapshot (Get-FixtureRegistryView $before.registry) (Get-FixtureRegistryView (Read-Fixture 'registry.json')))){throw 'Original fixture registry differs.'}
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
 foreach($mode in @($(if(-not$MatrixOnly){'Compare','Untouched','TasksReady','TasksRunning','ForeignAccount','ForeignRoot','Atomic','Conflict','Reordered','ChangedField','BeforeOutput','Unsupported','Runner','ReplacedRoot','SelectedRoot','PreviousJournal','ReplaceError','ForeignJournal','CorruptPrimary','LateCommit','TeardownChange','OtherAccount','TasksNormalized','TaskAceChanged','FailedStop','FailedUninstall','CleanUninstall','CimFailure','DirectRestoreFails','FailedWrite','TaskWhitespace','UndoAfterGate','LegacyImage','LateValue','OutsideHidden','OutsideFileExt','CommittedNoUndo','InterruptedCompletion','KeyDigest','RaceBeforeUninstall','RaceAfterUninstall','RaceRecovery','OutsideAfterUninstall','RecoveryEvidence','RepeatOutside','RepeatAccount','RepeatLegacy','EmptyBeforeUninstall','EmptyRecovery','HardWrite','TransientOriginal','ReviewedOriginal','CleanupRecovery','CleanupTeardown','InstalledReadFails','SidFails','EndStateTeardown','EndStateRecovery','EndStatePass','DamagedKey','UndoKeyKept','UndoValueLeft','HealthyRecord','CommittedRecord','RecordPending','RecordProfile','RecordUnparsed','RecordClear','StatusHeld','ScopeNames','CleanupHost','CatalogOffered','CatalogUnsupported','CatalogNone','CatalogDataLoss','RecordKind','RecordFields','LatePending'}))){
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
 if($script:FixtureAt -and $script:FixtureAt -ceq $Name){& $script:FixtureAction}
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
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc='fixture-backend';imagePath='fixture-host'} 'backend'|Out-Null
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
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc='fixture-backend';imagePath='fixture-host'} 'backend'|Out-Null
  $script:FixtureStuck=$true;$script:FixtureInstalled=$true;$script:FixtureUninstalls=0
  function Remove-HarnessEntry($Entry){if($Entry.purpose -eq 'backend' -and $script:FixtureStuck){throw 'Fixture backend did not stop.'};Set-HarnessEntryState $Entry.id 'absent'}
  $registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureUninstalls++;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike '*backend writer (process 999997)*Teardown stopped*' -or $script:FixtureUninstalls -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or $persisted.state -cne 'active' -or $persisted.metadata.outputsReady){throw ('A failed writer stop did not halt teardown before any registry write, uninstall or output snapshot: '+$halted)}
  Set-FixturePresetApplied;$script:FixtureStuck=$false
  $refused=$false;try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$refused=$_.Exception.Message -like 'Remove only the ledger-owned test installation*'}
  $persisted=Get-HarnessEntryById $entry.id
  if(-not$refused -or $persisted.metadata.preset.restored -or $persisted.metadata.restored -or (Confirm-RehearsalPreset $persisted.metadata.preset).errors.Count){throw 'Recovery with the installation present did not repair the preset, leave completion unsaved and refuse the rest.'}
  $script:FixtureInstalled=$false;Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
 }
 'CimFailure'{
  $entry=Save-RehearsalState $paths $roots 'fixture-app';Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry;Start-RehearsalApp $entry;Start-FixturePreset $entry
  Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false;$script:FixtureCimDown=$true} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike 'CIM query failed*' -or $persisted.metadata.outputsReady -or $persisted.state -cne 'active'){throw ('A failed writer check did not halt teardown before the output snapshot: '+$halted)}
  [IO.File]::WriteAllText((Join-Path $OutRoot 'data/settings.json'),'final generated app settings');$script:FixtureCimDown=$false
  Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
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
   if($halted -notlike '*could not be written back:*Fixture registry write failed.*' -or $script:FixtureUninstalls -or (Get-HarnessEntryById $entry.id).state -cne 'active' -or $result.early -ne $phase.written -or ($result.restoredBy -ceq 'harness') -ne [bool]$phase.written -or $claims.Count -ne $phase.written -or ($phase.written -and $claims[0] -notlike 'The harness made 1 restore write(s) before the uninstall*')){throw ('Repair evidence counted a write that did not land: '+$halted+' early='+$result.early+' restoredBy='+$result.restoredBy+' '+($result.errors -join ' '))}
  }
 }
 'UndoAfterGate'{
  $entry=Start-FixtureJourney
  Add-HarnessEntry 'process' @{pid=999997;creationTimeFileTimeUtc='fixture-backend';imagePath='fixture-host'} 'backend'|Out-Null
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
  if($halted -notlike '*could not be written back:*Fixture registry write failed.*' -or $script:FixtureUninstalls -or -not$script:FixtureInstalled -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A failed direct restore did not hold the uninstall: '+$halted)}
  $script:FixtureWriteFault=$false
  $refused=$false;try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$refused=$_.Exception.Message -like 'Remove only the ledger-owned test installation*'}
  $persisted=Get-HarnessEntryById $entry.id
  if(-not$refused -or $persisted.metadata.preset.restored -or (Confirm-RehearsalPreset $persisted.metadata.preset).errors.Count){throw 'Recovery after the write fault cleared did not repair the preset with completion left unsaved.'}
 }
 {$_ -in 'FailedUninstall','CleanUninstall'}{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {Set-FixturePresetApplied;if($Case -eq 'FailedUninstall'){throw 'Fixture uninstall failed.'};$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if((Confirm-RehearsalPreset $persisted.metadata.preset).errors.Count -or ($Case -eq 'FailedUninstall') -ne ($halted -like 'Test installation remains*') -or $result.restoredBy -cne 'harness' -or $result.late -ne 2 -or ($Case -eq 'CleanUninstall') -ne [bool]$persisted.metadata.preset.restored -or -not@($result.errors|Where-Object {$_ -like '*2 preset repair write(s) after the uninstall*'}).Count){throw ('The repair after the uninstall was not restored and reported by the harness: '+$halted+' '+($result.errors -join ' '))}
  if($Case -eq 'FailedUninstall'){if($persisted.metadata.restored -or -not$script:FixtureInstalled){throw 'A failed uninstall reported the app state restored.'}}
  else{Assert-FixtureRestored}
 }
 'LegacyImage'{
  $entry=Save-RehearsalState $paths $roots 'fixture-app';Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry
  $script:FixtureProcesses=@([pscustomobject]@{ProcessId=999999;ExecutablePath='fixture-app'})
  $files=@('ledger.json','registry.json','markers.json','scheduler.json');$before=@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)})
  $refused='';try{Restore-RehearsalState $entry}catch{$refused=$_.Exception.Message}
  if($refused -cne 'An unproved app writer is running; retained.' -or (@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)}) -join ',') -cne ($before -join ',')){throw ('A live process at the saved app image without a receipt was not refused: '+$refused)}
  $script:FixtureProcesses=@();Restore-RehearsalState $entry;Assert-FixtureRestored
 }
 'LateValue'{
  $entry=Start-FixtureJourney;$script:FixtureAt='preset-final:before-read'
  $script:FixtureAction={$script:FixtureAt=$null;Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureApplied.Hidden};$reason='Preset value Hidden differs from as found.*'
  $halted='';try{Restore-RehearsalRecovery $entry {$false}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike $reason -or $persisted.state -cne 'active' -or $persisted.metadata.restored -or $persisted.metadata.preset.restored){throw ('Recovery that read drift before completing did not fail with the journal still open: '+$halted+' state='+$persisted.state)}
  Restore-RehearsalRecovery $entry {$false};Assert-FixtureRestored
 }
 {$_ -in 'OutsideHidden','OutsideFileExt'}{
  $setting=$(if($Case -eq 'OutsideHidden'){'Hidden'}else{'HideFileExt'})
  $entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry;Initialize-RehearsalRoots $entry;Start-RehearsalApp $entry;Save-FixturePreset $entry
  $refused='';try{Invoke-RehearsalMutation $entry 'preset-apply' {Write-RehearsalRegistryValue 'CurrentUser' $explorer $setting $script:FixtureOutside;throw 'The review is stale; nothing was applied.'}}catch{$refused=$_.Exception.Message}
  $script:FixtureInstalled=$true;$registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json');$left='Preset value '+$setting+' was changed by another program and was left as it is.*'
  $halted='';try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$halted=$_.Exception.Message}
  if($refused -cne 'The review is stale; nothing was applied.' -or $halted -notlike $left -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json'))){throw ('Recovery with the installation present did not name a value another program changed: '+$halted)}
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  Assert-FixtureHeld $entry $halted $left $registry 'before'
  if($result.early -or $result.late -or $result.restoredBy -cne 'unchanged'){throw ('Teardown counted a write it did not make: restoredBy='+$result.restoredBy)}
  $halted='';try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$halted=$_.Exception.Message}
  if($halted -notlike $left -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('Recovery wrote over a value another program changed: '+$halted)}
 }
 'OutsideAfterUninstall'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureOutside;$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  Assert-FixtureHeld $entry $halted 'Preset value Hidden was changed by another program and was left as it is.*' $null 'after'
 }
 {$_ -in 'RaceBeforeUninstall','RaceAfterUninstall','RaceRecovery'}{
  $entry=Start-FixtureJourney;$script:FixtureInstalled=$true
  $script:FixtureAt='preset-value:1:before-write';$script:FixtureAction={$script:FixtureAt=$null;Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureOutside}
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted=''
  try{
   if($Case -eq 'RaceBeforeUninstall'){Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result}
   elseif($Case -eq 'RaceAfterUninstall'){Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset};$result.undone=$true;Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {Set-FixturePresetApplied;$script:FixtureInstalled=$false} $result}
   else{$script:FixtureInstalled=$false;Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}
  }catch{$halted=$_.Exception.Message}
  if($script:FixtureAt){throw 'The outside write never ran at the write checkpoint.'}
  Assert-FixtureHeld $entry $halted 'Preset value Hidden was changed by another program and was left as it is.*' $null $(if($Case -eq 'RaceBeforeUninstall'){'before'}else{'after'})
 }
 'RecoveryEvidence'{
  $uninstallKey=Join-Path $OutRoot 'installed';[IO.File]::WriteAllText($uninstallKey,'')
  $entry=Start-FixtureJourney
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json'
  if($failed -notlike 'Rehearsal restoration is not complete. Remove only the ledger-owned test installation*' -or $end.restored -or -not$end.installedKey -or $end.preset.restoredBy -cne 'harness' -or @($end.cleanupErrors).Count -ne 1 -or @($end.preset.final.errors).Count -or $end.preset.stateAsFound.values[0].sha256 -cne (Get-FixtureSha 'AQID') -or $end.preset.final.key.values[0].sha256 -cne (Get-FixtureSha 'BAUG') -or (Test-HarnessPath (Join-Path $OutRoot 'restore-verification.json'))){throw ('A failed recovery did not write its end state: '+$failed)}
  [IO.File]::Delete($uninstallKey);Invoke-FixtureRecovery $entry.id
  $end=Read-Fixture 'end-state.json';$verify=Read-Fixture 'restore-verification.json'
  if(-not$end.restored -or $end.installedKey -or @($end.cleanupErrors).Count -or $end.preset.restoredBy -cne 'unchanged' -or @($end.preset.final.values).Count -ne 2 -or $end.preset.final.key.values[0].sha256 -cne $verify.preset.key.values[0].sha256 -or $end.preset.stateAsFound.values[0].sha256 -cne (Get-FixtureSha 'AQID') -or $end.preset.stateFinal.values[0].sha256 -cne (Get-FixtureSha 'BAUG')){throw 'A completed recovery did not write its end state from the final read.'}
  Assert-FixtureRestored
 }
 {$_ -in 'RepeatOutside','RepeatAccount','RepeatLegacy'}{
  $uninstallKey=Join-Path $OutRoot 'installed';$verification=Join-Path $OutRoot 'restore-verification.json'
  if($Case -eq 'RepeatLegacy'){$entry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $entry}else{$entry=Start-FixtureJourney}
  Invoke-FixtureRecovery $entry.id
  if(-not(Test-HarnessPath $verification)){throw 'The first recovery did not pass.'}
  [IO.File]::Delete($verification);$script:FixtureUserReads=0
  if($Case -eq 'RepeatOutside'){Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureOutside;$expected='*Preset value Hidden was changed by another program and was left as it is.*'}
  elseif($Case -eq 'RepeatAccount'){
   function Get-RehearsalCurrentSid{'another-fixture-user'}
   $reader=${function:Read-RehearsalRegistryKey};function Read-RehearsalRegistryKey([string]$Hive,[string]$Path){if($Hive -ceq 'CurrentUser'){$script:FixtureUserReads++};& $reader $Hive $Path}
   $expected='*Run recovery as that account; nothing was changed.*'
  }
  else{[IO.File]::WriteAllText($uninstallKey,'');$expected='*Remove only the ledger-owned test installation before restoring; retained.*'}
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json'
  if($failed -notlike $expected -or (Test-HarnessPath $verification) -or $end.invocation -cne 'fail' -or $script:FixtureUserReads -or ($Case -eq 'RepeatAccount' -and @($end.preset.final.values|Where-Object {$_ -notlike 'not read: this account is not fixture-user.'}).Count)){throw ('A repeated recovery passed on saved completion instead of its own checks: '+$failed+' userReads='+$script:FixtureUserReads)}
 }
 {$_ -in 'EmptyBeforeUninstall','EmptyRecovery'}{
  Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=3;data=''}
  $before=Read-Fixture 'before.json';$before.registry=Read-Fixture 'registry.json';Write-Fixture 'before.json' $before
  $entry=Start-FixtureJourney
  if($Case -eq 'EmptyBeforeUninstall'){
   $script:FixtureInstalled=$true
   $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
   Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result
   if($result.early -ne 2 -or $result.late){throw ('The empty original was not written back before the uninstall: early='+$result.early+' late='+$result.late)}
  }else{Restore-RehearsalRecovery $entry {$false}}
  if(-not(Test-RehearsalSnapshot @{exists=$true;type=3;data=''} (Read-RehearsalPresetValue @{hive='CurrentUser';keyPath=$explorer;valueName='Hidden'}))){throw 'The present zero-byte original was not restored.'}
  Assert-FixtureRestored
 }
 'HardWrite'{
  $entry=Start-FixtureJourney;$write=${function:Write-RehearsalRegistryValue}
  $script:FixtureFault='CurrentUser';$expected=@('*Preset value HideFileExt could not be written back:*Fixture registry write failed.*','*Preset value HideFileExt differs from as found.*','*Preset value Hidden differs from as found.*')
  function Write-RehearsalRegistryValue{if($script:FixtureFault -ceq $args[0]){throw 'Fixture registry write failed.'};& $write @args}
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json';$recorded=@($end.cleanupErrors) -join ' '
  $missing=@($expected|Where-Object {$failed -notlike $_ -or $recorded -notlike $_})
  if($missing.Count -or (Get-HarnessEntryById $entry.id).state -cne 'active' -or $end.restored){throw ('A hard restore error did not name every unresolved setting: '+$failed+' missing='+($missing -join ' | '))}
 }
 {$_ -in 'TransientOriginal','ReviewedOriginal','HealthyRecord','CommittedRecord','StatusHeld','LatePending','CleanupHost','CatalogOffered','CatalogUnsupported','CatalogNone','CatalogDataLoss'}{
  Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data=$script:FixtureClear};if($Case -in 'CommittedRecord','LatePending'){Invoke-FixtureStartCheck}
  $stateEntry=Save-RehearsalState $paths $roots;Suspend-RehearsalState $stateEntry
  if($Case -eq 'LatePending'){Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'Pending' @{exists=$true;type=3;data='e30='}}
  $install=Join-Path $OutRoot 'install';$catalogFile=Join-Path $install 'backend\catalogs\windows-tweaks.json';[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($catalogFile))|Out-Null
  $fixturePresets=[ordered]@{'fixture-recall'=@(@{settingId='RecallValue';optionId='on'});'fixture-machine'=@(@{settingId='MachineValue';optionId='on'});'fixture-taskbar'=@(@{settingId='TaskbarAl';optionId='on'});'fixture-explorer'=@(@{settingId='HideFileExt';optionId='on'},@{settingId='Hidden';optionId='on'})}
  $listed=$(if($Case -eq 'CatalogOffered'){'fixture-machine','fixture-explorer'}elseif($Case -eq 'CatalogUnsupported'){'fixture-taskbar','fixture-explorer'}elseif($Case -eq 'CatalogNone'){'fixture-machine','fixture-taskbar'}elseif($Case -eq 'CatalogDataLoss'){'fixture-recall','fixture-explorer'}else{@('fixture-explorer')})
  [IO.File]::WriteAllText($catalogFile,(@{schemaVersion=1;version='fixture';settings=@((New-FixtureSetting 'HideFileExt' 'CurrentUser' 0 99999),(New-FixtureSetting 'Hidden' 'CurrentUser' 1 99999),(New-FixtureSetting 'TaskbarAl' 'CurrentUser' 0 26200),(New-FixtureSetting 'MachineValue' 'LocalMachine' 1 99999),(New-FixtureSetting 'RecallValue' 'CurrentUser' 1 99999 @('Windows deletes saved Recall snapshots when this change takes effect. Restoring the setting cannot restore those snapshots.')));presets=@(foreach($presetId in $listed){@{id=$presetId;name=$presetId;selections=$fixturePresets[$presetId]}})}|ConvertTo-Json -Depth 20))
  $script:FixtureCatalog=[IO.File]::ReadAllText($catalogFile)|ConvertFrom-Json
  $data=Join-Path $OutRoot 'host';$nonce='fixture';$script:FixtureApplies=0;$script:FixtureReviewed=@{};$script:FixtureProfiles=@()
  $script:FixtureAddresses=[ordered]@{};foreach($name in $script:FixtureApplied.Keys){$script:FixtureAddresses[$name]=@{hive='CurrentUser';view='Registry64';kind='value';keyPath=$explorer;valueName=$name}}
  function Core([string]$Command,$Arguments){
   $addresses=$script:FixtureAddresses
   if($Command -ceq 'tweak-status'){
    return @{state=$(if($Case -eq 'StatusHeld'){@{profiles=@(@{id='earlier-profile'});held=@(@{original=@{id='earlier-value'}})}}else{@{profiles=@($script:FixtureProfiles);held=@()}});settings=@(foreach($setting in @($script:FixtureCatalog.settings)){$name=$setting.id;$inRange=$setting.minimumBuild -le 26300 -and $setting.maximumBuild -ge 26300;@{id=$name;supported=$inRange;error=$(if(-not$inRange){'No choice applies to this Windows version, edition or installed product.'});configuredChoices=@();availableChoices=@(if($inRange){@($setting.options|ForEach-Object id)});observations=@(if($addresses.Contains($name)){$now=Read-RehearsalPresetValue $addresses[$name];@{address=$addresses[$name];value=$(if($now.exists){@{type=$now.type;bytes=$now.data}})}})}})}|ConvertTo-Json -Depth 20|ConvertFrom-Json
   }
   if($Command -ceq 'tweak-preview'){
    if($Arguments.presetId -and @($script:FixtureCatalog.presets|ForEach-Object id) -cnotcontains $Arguments.presetId){throw 'Unknown setting preset.'}
    $reads=[ordered]@{};foreach($name in $addresses.Keys){$now=Read-RehearsalPresetValue $addresses[$name];if($Arguments.presetId){$script:FixtureReviewed[$name]=$now};$reads[$name]=@{address=$addresses[$name];keyExists=$true;value=$(if($now.exists){@{name=$name;type=$now.type;bytes=$now.data}})}}
    $after=@{};foreach($name in $addresses.Keys){$after[$name]=@{name=$name;type=$script:FixtureApplied[$name].type;bytes=$script:FixtureApplied[$name].data}}
    $json=@{profiles=@(@{id=$Arguments.profileId;controls=@();claims=@(foreach($name in $addresses.Keys){@{settingId=$name;optionId='on';target=$reads[$name];desired=$after[$name]}})});changes=@(foreach($name in $addresses.Keys){@{before=$reads[$name];after=$after[$name]}});selections=@(foreach($name in $addresses.Keys){@{settingId=$name;optionId='on'}});dataLoss=@(foreach($choice in @(@($script:FixtureCatalog.presets)|Where-Object id -CEQ $Arguments.presetId|ForEach-Object {@($_.selections)})){@($script:FixtureCatalog.settings)|Where-Object id -CEQ $choice.settingId|ForEach-Object {@($_.options)}|Where-Object id -CEQ $choice.optionId|ForEach-Object {@($_.dataLoss)}|Where-Object {$_}});skipped=@();controls=@{changes=@()}}|ConvertTo-Json -Depth 20
    if(-not$Arguments.presetId){$json=@{profiles=@();changes=@(foreach($name in $addresses.Keys){$was=$script:FixtureReviewed[$name];@{before=$reads[$name];after=$(if($was.exists){@{name=$name;type=$was.type;bytes=$was.data}})}});selections=@();skipped=@();controls=@{changes=@()}}|ConvertTo-Json -Depth 20}
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Arguments.outputPath))|Out-Null;[IO.File]::WriteAllText($Arguments.outputPath,$json)
    if($Case -eq 'TransientOriginal'){Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=4;data='AwAAAA=='};$script:FixtureTransient=$true}
    return $json|ConvertFrom-Json
   }
   if($Command -ceq 'tweak-apply'){
    $bytes=[IO.File]::ReadAllBytes($Arguments.previewPath)
    if([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne $Arguments.reviewHash){throw 'The preview changed since review.'}
    $plan=[Text.Encoding]::UTF8.GetString($bytes)|ConvertFrom-Json
    if(@(@($plan.dataLoss)|Where-Object {$_}).Count -and -not$Arguments.acceptDataLoss){throw 'This review includes irreversible data effects. Explicitly acknowledge the listed data loss before applying.'}
    $script:FixtureAppliedPreview=$Arguments.previewPath
    foreach($change in $plan.changes){if(-not(Test-RehearsalSnapshot (PresetData $change.before.value) (Read-RehearsalPresetValue $change.before.address))){throw 'The reviewed settings or their current values changed. Review again.'}}
    foreach($change in $plan.changes){Write-RehearsalRegistryValue 'CurrentUser' $explorer $change.after.name @{exists=$true;type=$change.after.type;data=$change.after.bytes}}
    Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data=$script:FixtureHeld}
    $script:FixtureProfiles=@(@($plan.profiles)|ForEach-Object {@{id=$_.id}});$script:FixtureApplies++;return
   }
   if($Command -ceq 'tweak-restore' -and $Case -eq 'CleanupHost'){return Invoke-HarnessHost $hostExe $Command $Arguments}
   if($Command -ceq 'tweak-restore'){foreach($name in $addresses.Keys){Write-RehearsalRegistryValue 'CurrentUser' $explorer $name $script:FixtureReviewed[$name]};Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data=$script:FixtureUndone};$script:FixtureProfiles=@();return}
   throw ('Unexpected host command: '+$Command)
  }
  $reader=${function:Read-RehearsalPresetValue}
  function Read-RehearsalPresetValue($Address){$value=& $reader $Address;if($script:FixtureTransient -and $Address.valueName -ceq 'Hidden'){$script:FixtureTransient=$false;Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' @{exists=$true;type=1;data='MQAAAA=='}};$value}
  $registry=Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')
  $failed='';try{Invoke-FixtureRehearsal {param($ast) $from=$ast.Find({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$presetRoot'},$true).Extent.StartOffset;$to=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike "Invoke-RehearsalMutation `$stateEntry 'preset-apply'*"},$true).Extent.EndOffset;$ast.Extent.Text.Substring($from,$to-$from)}}catch{$failed=$_.Exception.Message}
  $journal=(Get-HarnessEntryById $stateEntry.id).metadata.preset
  $uninstallKey=Join-Path $OutRoot 'installed';$verification=Join-Path $OutRoot 'restore-verification.json'
  function Stop-Recording{};function StopApp{};$script:setupReceipts=@();$installAttempted=$false
  $picked=@(if(Test-HarnessPath (Join-Path $OutRoot 'checks.json')){@(Read-Fixture 'checks.json')|Where-Object check -CEQ 'a preset the installed version offers qualifies here'})
  if($Case -in 'HealthyRecord','CommittedRecord','CatalogOffered','CatalogDataLoss'){
   $applied=Get-RehearsalRecord 'fixture-user';$last=$applied
   if(-not$failed){try{
    if($Case -ne 'CommittedRecord'){
     $undo=@{path='fixture-undo.json';hash='fixture-hash'}
     Invoke-FixtureRehearsal {param($ast) $from=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike "Invoke-RehearsalMutation `$stateEntry 'preset-undo'*"},$true).Extent.StartOffset;$to=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike "Check 'new version Undo restores every original value'*"},$true).Extent.EndOffset;$ast.Extent.Text.Substring($from,$to-$from)}
     $last=Get-RehearsalRecord 'fixture-user';$status='pass';$runError=$null
     Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text -clike '*Invoke-RehearsalTeardown $stateEntry*'},$true).Finally.Statements.Extent.Text -join "`n"}
    }else{Invoke-FixtureRecovery $stateEntry.id}
   }catch{$failed=$_.Exception.Message}}
   $end=Read-Fixture 'end-state.json';$after=$end.preset.stateFinal
   $changed=-not(Test-RehearsalSnapshot $journal.key $applied) -and ($Case -eq 'CommittedRecord' -or -not(Test-RehearsalSnapshot $applied $last))
   $reported=@($end.preset.stateAsFound.values)[0].sha256 -ceq (Get-FixtureSha (Get-RehearsalKeyValue $journal.key 'State').data) -and @($after.values)[0].sha256 -ceq (Get-FixtureSha (Get-RehearsalKeyValue $last 'State').data)
   if($failed -or $end.invocation -cne 'pass' -or -not(Test-HarnessPath $verification) -or -not$changed -or -not(Test-RehearsalSnapshot $last (Get-RehearsalRecord 'fixture-user')) -or -not$reported -or $end.preset.restoredBy -cne $(if($Case -ne 'CommittedRecord'){'product'}else{'harness'})){throw ('The harness wrote the record the product changed, or the run did not pass and report it as found and at the end: '+$failed)}
   Assert-FixtureRestored
   if($Case -eq 'CatalogDataLoss' -and ($picked.Count -ne 1 -or $picked[0].status -cne 'pass' -or $picked[0].observed.chosen -cne 'fixture-explorer' -or @($picked[0].observed.rejected).Count -ne 1 -or $picked[0].observed.rejected[0].preset -cne 'fixture-recall' -or $picked[0].observed.rejected[0].reason -cne 'Applying it loses data: Windows deletes saved Recall snapshots when this change takes effect. Restoring the setting cannot restore those snapshots.' -or $script:FixtureApplies -ne 1 -or [IO.Path]::GetFileName($script:FixtureAppliedPreview) -cne 'fixture-explorer.json' -or @($journal.targets).Count -ne 2)){throw ('A preset whose preview warns of data loss was not skipped before the journal for the next one: '+($picked|ConvertTo-Json -Depth 20 -Compress))}
   if($Case -eq 'CatalogOffered' -and ($picked.Count -ne 1 -or $picked[0].status -cne 'pass' -or $picked[0].observed.chosen -cne 'fixture-explorer' -or @($picked[0].observed.rejected|Where-Object {$_}).Count -or $picked[0].observed.untried -ne 1 -or $picked[0].observed.catalog.presets -ne 2 -or $picked[0].observed.catalog.sha256 -cne (Get-HarnessFileSha256 $catalogFile) -or (@($picked[0].observed.catalog.named.PSObject.Properties|ForEach-Object {$_.Name+'='+$_.Value}) -join ',') -cne 'explorer-details=False,gaming.show-file-extensions.14.disabled=False,gaming.show-hidden-files.18.disabled=False')){throw ('The run did not pick the preset the installed catalog offers or did not record the catalog: '+($picked|ConvertTo-Json -Depth 20 -Compress))}
   if($Case -eq 'CommittedRecord'){$refused='';try{Invoke-FixtureStartCheck}catch{$refused=$_.Exception.Message};if($refused -notlike ('The Windows settings record HKLM\'+$tweakState+' State lists profiles `[upgrade-rehearsal-fixture`]*')){throw ('A new run on a PC with a committed preset was not refused by the start check: '+$refused)}}
  }elseif($Case -in 'StatusHeld','LatePending','CatalogNone'){
   $status='fail';$runError=$failed
   $halted='';try{Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text -clike '*Invoke-RehearsalTeardown $stateEntry*'},$true).Finally.Statements.Extent.Text -join "`n"}}catch{$halted=$_.Exception.Message}
   $end=Read-Fixture 'end-state.json';$held=@{StatusHeld='The old version''s tweak-status state lists profiles `[earlier-profile`] and 1 held values*';LatePending=('The Windows settings record HKLM\'+$tweakState+' holds Pending*');CatalogNone='No preset the installed version offers qualifies here. fixture-taskbar: Setting TaskbarAl is not offered on this PC: No choice applies to this Windows version, edition or installed product. 1 more set something other than current-user DWORD values.'}[$Case]
   if($failed -notlike $held -or $halted -notlike ('*'+$held) -or $script:FixtureApplies -or $journal -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json')) -or $end.invocation -cne 'fail' -or -not$end.restored -or (Test-HarnessPath $verification)){throw ('A held old status or a late Pending record did not refuse before Apply with teardown completing: '+$failed+' | '+$halted)}
   if($Case -eq 'CatalogNone' -and ($picked.Count -ne 1 -or $picked[0].status -cne 'fail' -or $picked[0].observed.chosen -or @($picked[0].observed.rejected).Count -ne 1 -or $picked[0].observed.rejected[0].preset -cne 'fixture-taskbar' -or $picked[0].observed.untried -ne 1)){throw ('checks.json did not keep why each preset was rejected: '+($picked|ConvertTo-Json -Depth 20 -Compress))}
   Assert-FixtureRestored
  }elseif($Case -eq 'CatalogUnsupported'){
   if($failed -or $script:FixtureApplies -ne 1 -or $picked.Count -ne 1 -or $picked[0].observed.chosen -cne 'fixture-explorer' -or @($picked[0].observed.rejected).Count -ne 1 -or $picked[0].observed.rejected[0].preset -cne 'fixture-taskbar' -or $picked[0].observed.rejected[0].reason -cne 'Setting TaskbarAl is not offered on this PC: No choice applies to this Windows version, edition or installed product.'){throw ('A preset outside its build range was not skipped with its reason before the next one: '+$failed+' '+($picked|ConvertTo-Json -Depth 20 -Compress))}
  }elseif($Case -eq 'CleanupHost'){
   $hostExe=Join-Path $OutRoot 'host.exe';[IO.File]::WriteAllText($uninstallKey,'');[IO.File]::WriteAllText($hostExe,'')
   $common=[Management.Automation.Language.Parser]::ParseFile((Join-Path $ToolRoot 'Harness.Common.ps1'),[ref]$null,[ref]$null)
   foreach($name in 'Invoke-HarnessHost','Stop-HarnessProcess'){Invoke-Expression $common.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name},$true).Extent.Text}
   $script:FixtureStuck=$true;$script:FixtureSteps=[Collections.Generic.List[string]]::new()
   function Start-OwnedProcess([Diagnostics.ProcessStartInfo]$StartInfo,[string]$Purpose){
    $script:FixtureSteps.Add('host-started')
    $pipe=[pscustomobject]@{};foreach($method in 'ReadToEndAsync','WriteLine','Close'){$pipe|Add-Member ScriptMethod $method {}}
    $process=[pscustomobject]@{StandardOutput=$pipe;StandardError=$pipe;StandardInput=$pipe};$process|Add-Member ScriptMethod WaitForExit {$false}
    [pscustomobject]@{process=$process;LedgerId=(Add-HarnessEntry 'process' @{pid=999996;creationTimeFileTimeUtc='fixture-cleanup-host';imagePath='fixture-host'} $Purpose).id}
   }
   function Remove-HarnessEntry($Entry){if($Entry.purpose -eq 'backend' -and $script:FixtureStuck){$script:FixtureSteps.Add('stop-failed');Set-HarnessEntryState $Entry.id 'error' 'Fixture backend did not stop.';throw 'Fixture backend did not stop.'};Set-HarnessEntryState $Entry.id 'absent'}
   function Setup{$script:FixtureSteps.Add('uninstall');[IO.File]::Delete($uninstallKey)}
   $installAttempted=$true;$status='fail';$runError='Fixture check failed after Apply.'
   $halted='';try{Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text -clike '*Invoke-RehearsalTeardown $stateEntry*'},$true).Finally.Statements.Extent.Text -join "`n"}}catch{$halted=$_.Exception.Message}
   $persisted=Get-HarnessEntryById $stateEntry.id;$end=Read-Fixture 'end-state.json'
   $left=@($script:FixtureApplied.Keys|Where-Object {-not(Test-RehearsalSnapshot $script:FixtureApplied[$_] (Read-RehearsalPresetValue $script:FixtureAddresses[$_]))})
   if($failed -or $script:FixtureApplies -ne 1 -or ($script:FixtureSteps -join ',') -cne 'host-started,stop-failed,stop-failed' -or $halted -notlike '*Owned backend writer (process 999996) may still be running: Fixture backend did not stop.*' -or $left.Count -or -not(Test-HarnessPath $uninstallKey) -or $persisted.state -cne 'active' -or $persisted.metadata.restored -or $end.invocation -cne 'fail' -or (Test-HarnessPath $verification)){throw ('Teardown went on to a direct repair or the uninstall while the cleanup Undo host was live: '+$failed+' | '+($script:FixtureSteps -join ',')+' | '+$halted)}
   $script:FixtureStuck=$false;[IO.File]::Delete($uninstallKey);Invoke-FixtureRecovery $stateEntry.id
   if((Read-Fixture 'end-state.json').invocation -cne 'pass' -or -not(Test-HarnessPath $verification)){throw 'Recovery did not complete once the cleanup Undo host stopped.'}
   Assert-FixtureRestored
  }elseif($Case -eq 'TransientOriginal'){
   if($failed -cne 'Check failed: the registry holds the originals the old version reviewed' -or $script:FixtureApplies -or $journal -or $registry -cne (Get-HarnessFileSha256 (Join-Path $OutRoot 'registry.json'))){throw ('A value that changed between the preview and Apply was journaled as the original: '+$failed+' applies='+$script:FixtureApplies)}
  }elseif($failed -or $script:FixtureApplies -ne 1 -or @($journal.targets).Count -ne 2 -or @($journal.targets|Where-Object {-not(Test-RehearsalSnapshot $script:FixtureReviewed[$_.address.valueName] $_.original)}).Count){throw ('A stable preset did not journal the reviewed originals: '+$failed)}
 }
 {$_ -in 'RecordPending','RecordProfile','RecordUnparsed','RecordClear','RecordKind','RecordFields'}{
  Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=$(if($Case -eq 'RecordKind'){0}else{3});data=$(if($Case -eq 'RecordProfile'){$script:FixtureHeld}elseif($Case -eq 'RecordUnparsed'){'AQID'}elseif($Case -eq 'RecordFields'){[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"profiles":[],"held":[]}'))}else{$script:FixtureClear})}
  if($Case -eq 'RecordPending'){Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'Pending' @{exists=$true;type=3;data='e30='}}
  $files=@('ledger.json','registry.json','markers.json','scheduler.json');$before=@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)})
  $refused='';try{Invoke-FixtureStartCheck}catch{$refused=$_.Exception.Message}
  $record='The Windows settings record HKLM\'+$tweakState
  $expected=@{RecordPending=($record+' holds Pending*');RecordProfile=($record+' State lists profiles `[upgrade-rehearsal-fixture`] and 1 held values*');RecordUnparsed=($record+' State could not be parsed: *');RecordKind=($record+' State could not be parsed: it has registry type 0*');RecordFields=($record+' State could not be parsed: it lacks schemaVersion, context, revision, createdKeys, history, notices.*');RecordClear=''}[$Case]
  if($refused -notlike $expected -or (@($files|ForEach-Object {Get-HarnessFileSha256 (Join-Path $OutRoot $_)}) -join ',') -cne ($before -join ',')){throw ('The start check did not decide the run from the record before any change: '+$refused)}
  foreach($path in (Read-Fixture 'before.json').paths){Assert-RehearsalPathState $path $path.path}
 }
 {$_ -in 'CleanupRecovery','CleanupTeardown'}{
  $uninstallKey=Join-Path $OutRoot 'installed';$install=Join-Path $OutRoot 'install';$verification=Join-Path $OutRoot 'restore-verification.json'
  $entry=Start-FixtureJourney
  Invoke-HarnessLedger {param($ledger) $ledger.invocations=@([pscustomobject]@{nonce='fixture';scenario='fixture';status='running';cleanupErrors=@()})}|Out-Null
  function Stop-ProcessTrace{throw 'Fixture trace cleanup failed.'}
  $failed=''
  if($Case -eq 'CleanupRecovery'){try{Invoke-FixtureRecovery $entry.id -RealCompletion}catch{$failed=$_.Exception.Message}}
  else{
   Undo-FixturePreset
   function Stop-Recording{};function StopApp{};$script:setupReceipts=@();$script:preset=@{id='fixture';undone=$true;rows=@(@{setting='HideFileExt'},@{setting='Hidden'})}
   $stateEntry=$entry;$status='pass';$runError=$null;$installAttempted=$false
   try{Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text -clike '*Invoke-RehearsalTeardown $stateEntry*'},$true).Finally.Statements.Extent.Text -join "`n"} -RealCompletion}catch{$failed=$_.Exception.Message}
  }
  $end=Read-Fixture 'end-state.json'
  if($failed -notlike '*Harness cleanup failed: Fixture trace cleanup failed.*' -or (Test-HarnessPath $verification) -or @($end.cleanupErrors) -cnotcontains 'Harness cleanup failed: Fixture trace cleanup failed.' -or $end.invocation -cne 'fail' -or $end.restored -ne $true){throw ('Evidence did not record the failed invocation cleanup: '+$failed)}
  Assert-FixtureRestored
 }
 'InstalledReadFails'{
  $uninstallKey=Join-Path $OutRoot 'installed';$verification=Join-Path $OutRoot 'restore-verification.json'
  $entry=Start-FixtureJourney;$script:FixtureInstalledReads=0;$test=${function:Test-HarnessPath}
  function Test-HarnessPath{if($args[0] -ceq $uninstallKey -and ++$script:FixtureInstalledReads -eq 2){throw 'Fixture registration read failed.'};& $test @args}
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json'
  if($failed -notlike '*The installation could not be checked: Fixture registration read failed.*' -or (Test-HarnessPath $verification) -or $end.invocation -cne 'fail' -or $end.installedKey -cne 'not read: Fixture registration read failed.' -or @($end.cleanupErrors) -cnotcontains 'The installation could not be checked: Fixture registration read failed.'){throw ('A failed installation read suppressed the end state: '+$failed)}
 }
 'SidFails'{
  $entry=Start-FixtureJourney;$verification=Join-Path $OutRoot 'restore-verification.json'
  $reader=${function:Read-RehearsalRegistryKey};$script:FixtureUserReads=0
  function Read-RehearsalRegistryKey([string]$Hive,[string]$Path){if($Hive -ceq 'CurrentUser'){$script:FixtureUserReads++};& $reader $Hive $Path}
  function Get-RehearsalCurrentSid{throw 'Fixture SID lookup failed.'}
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json'
  if($failed -notlike '*Fixture SID lookup failed.*' -or @($end.cleanupErrors) -cnotcontains 'Fixture SID lookup failed.' -or (Test-HarnessPath $verification) -or $end.restored -or $script:FixtureUserReads -or @($end.preset.final.values).Count -ne 2 -or @($end.preset.final.values|Where-Object {$_ -cne 'not read: the account could not be confirmed: Fixture SID lookup failed.'}).Count -or -not@($end.preset.final.key.values).Count -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A failed account lookup suppressed the end state: '+$failed+' userReads='+$script:FixtureUserReads)}
 }
 {$_ -in 'EndStateTeardown','EndStateRecovery','EndStatePass'}{
  $uninstallKey=Join-Path $OutRoot 'installed';$install=Join-Path $OutRoot 'install';$verification=Join-Path $OutRoot 'restore-verification.json'
  $entry=Start-FixtureJourney;[IO.Directory]::CreateDirectory((Join-Path $OutRoot 'end-state.json'))|Out-Null
  $failed='';$expected=@('*end-state.json could not be written:*')
  if($Case -eq 'EndStateTeardown'){
   Undo-FixturePreset;$expected+='*Fixture rule seed failed.*'
   function Stop-Recording{};function StopApp{};$script:setupReceipts=@();$script:preset=@{id='fixture';undone=$true;rows=@(@{setting='HideFileExt'},@{setting='Hidden'})}
   $stateEntry=$entry;$status='fail';$runError='Fixture rule seed failed.';$installAttempted=$false
   try{Invoke-FixtureRehearsal {param($ast) $ast.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text -clike '*Invoke-RehearsalTeardown $stateEntry*'},$true).Finally.Statements.Extent.Text -join "`n"}}catch{$failed=$_.Exception.Message}
  }else{
   if($Case -eq 'EndStateRecovery'){Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureOutside;$expected+='*Preset value Hidden was changed by another program and was left as it is.*'}
   try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  }
  $missing=@($expected|Where-Object {$failed -notlike $_})
  if($missing.Count -or (Test-HarnessPath $verification)){throw ('An evidence write failure hid an earlier failure or left verification: '+$failed+' missing='+($missing -join ' | '))}
 }
 'DamagedKey'{
  $entry=Start-FixtureJourney;Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureOutside
  Invoke-HarnessLedger {param($ledger) (@($ledger.entries|Where-Object id -CEQ $entry.id)[0]).metadata.preset.key.values[0].data='AQI*'}|Out-Null
  $failed='';try{Invoke-FixtureRecovery $entry.id}catch{$failed=$_.Exception.Message}
  $end=Read-Fixture 'end-state.json';$hidden='Preset value Hidden was changed by another program and was left as it is.'
  if($failed -notlike ('*'+$hidden+'*') -or -not@($end.cleanupErrors|Where-Object {$_ -like ('*'+$hidden+'*')}).Count -or @($end.preset.stateAsFound.values)[0].unread -notlike 'not read: *' -or $end.invocation -cne 'fail' -or (Get-HarnessEntryById $entry.id).state -cne 'active'){throw ('A damaged journal key suppressed the end state or the restore failure: '+$failed)}
 }
 {$_ -in 'UndoKeyKept','UndoValueLeft'}{
  $stateEntry=Start-FixtureJourney;$undo=@{path='fixture-undo.json';hash='fixture-hash'}
  $script:preset=@{id='fixture';profileId='fixture-profile';undone=$false;rows=@(foreach($target in @($stateEntry.metadata.preset.targets)){@{setting=$target.address.valueName;option='on';address=$target.address;original=$target.original;desired=$target.applied}})}
  function Core([string]$Command,$Arguments){
   if($Command -ceq 'tweak-restore'){foreach($row in @($script:preset.rows)){if($Case -eq 'UndoKeyKept' -or $row.setting -cne 'Hidden'){Write-RehearsalRegistryValue 'CurrentUser' $explorer $row.setting $row.original}};return}
   if($Command -ceq 'tweak-status'){return @{state=@{profiles=@();held=@()};settings=@(foreach($row in @($script:preset.rows)){@{id=$row.setting;supported=$true;error=$null;configuredChoices=@();observations=@(@{address=$row.address;value=@{type=$row.original.type;bytes=$row.original.data}})}})}|ConvertTo-Json -Depth 20|ConvertFrom-Json}
   throw ('Unexpected host command: '+$Command)
  }
  $failed='';try{Invoke-FixtureRehearsal {param($ast) $from=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike "Invoke-RehearsalMutation `$stateEntry 'preset-undo'*"},$true).Extent.StartOffset;$to=$ast.Find({param($node) $node -is [Management.Automation.Language.PipelineAst] -and $node.Extent.Text -clike "Check 'new version Undo restores every original value'*"},$true).Extent.EndOffset;$ast.Extent.Text.Substring($from,$to-$from)}}catch{$failed=$_.Exception.Message}
  $keyKept=-not(Test-RehearsalSnapshot $stateEntry.metadata.preset.key (Get-RehearsalRecord 'fixture-user'))
  if($Case -eq 'UndoKeyKept'){if($failed -or -not$keyKept -or -not$script:preset.undone){throw ('A healthy Undo with the recovery key still present failed the check: '+$failed)}}
  elseif($failed -cne 'Check failed: new version Undo restores every original value'){throw ('An Undo that left a value applied passed the check: '+$failed)}
 }
 'CommittedNoUndo'{
  $entry=Start-FixtureJourney;$script:FixtureInstalled=$true
  $result=@{early=0;late=0;undone=$false;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result
  if($result.early -ne 2 -or $result.late -or $result.restoredBy -cne 'harness'){throw ('A committed preset without the product Undo was not written back by the harness: early='+$result.early+' restoredBy='+$result.restoredBy)}
  Assert-FixtureRestored
 }
 'InterruptedCompletion'{
  $entry=Start-FixtureJourney;Invoke-RehearsalMutation $entry 'preset-undo' {Undo-FixturePreset}
  $script:FixtureInstalled=$true;$script:FixtureAt='preset-final:before-read'
  $script:FixtureAction={$script:FixtureAt='journal:before-replace';$script:FixtureAction={throw [IO.IOException]::new('Fixture disk fault.')};Write-RehearsalRegistryValue 'CurrentUser' $explorer 'Hidden' $script:FixtureApplied.Hidden}
  $result=@{early=0;late=0;undone=$true;restoredBy=$null;errors=[Collections.Generic.List[string]]::new()}
  $halted='';try{Invoke-RehearsalTeardown $entry {$script:FixtureInstalled} {$script:FixtureInstalled=$false} $result}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -notlike 'Preset value Hidden differs from as found.*' -or @($result.final.errors).Count -ne 1 -or $persisted.state -cne 'active' -or $persisted.metadata.restored -or $persisted.metadata.preset.restored){throw ('Late drift in teardown left the journal marked restored: '+$halted+' state='+$persisted.state)}
  $halted='';try{Restore-RehearsalRecovery $entry {$script:FixtureInstalled}}catch{$halted=$_.Exception.Message}
  $persisted=Get-HarnessEntryById $entry.id
  if($halted -cne 'Fixture disk fault.' -or $persisted.state -cne 'active' -or $persisted.metadata.restored -or $persisted.metadata.preset.restored){throw ('An interrupted completion write left the journal marked restored: '+$halted+' state='+$persisted.state)}
  $script:FixtureAt=$null;Restore-RehearsalRecovery $entry {$script:FixtureInstalled};Assert-FixtureRestored
 }
 'ScopeNames'{
  $repo=Join-Path $ToolRoot '../../..';$scanned=@{}
  $automatic=@('_','PSItem','args','this','input','true','false','null','PSScriptRoot','PSCommandPath','MyInvocation','PSBoundParameters','Error','LASTEXITCODE','Matches','PID','PSHOME','HOME','Host','ExecutionContext','ErrorActionPreference','ProgressPreference','VerbosePreference','WarningPreference','InformationPreference','DebugPreference','ConfirmPreference','WhatIfPreference','PSVersionTable','IsWindows','IsLinux','IsMacOS','IsCoreCLR','OFS','PSCulture','PSUICulture','ShellId','StackTrace','PSDefaultParameterValues','PSEdition','PSCmdlet','NestedPromptLevel','foreach','switch','sender','EventArgs','Event','EventSubscriber','PWD','OutputEncoding')
  function Get-ScopeBounds($Node){
   for($p=$Node.Parent;$p;$p=$p.Parent){
    if($p -is [Management.Automation.Language.FunctionDefinitionAst] -or $p -is [Management.Automation.Language.FunctionMemberAst]){$p}
    elseif($p -is [Management.Automation.Language.ScriptBlockExpressionAst]){
     $c=$p;$up=$p.Parent
     while($up -and -not($up -is [Management.Automation.Language.CommandAst] -or $up -is [Management.Automation.Language.InvokeMemberExpressionAst] -or $up -is [Management.Automation.Language.ScriptBlockAst])){$c=$up;$up=$up.Parent}
     if(-not(($up -is [Management.Automation.Language.CommandAst] -and (($up.InvocationOperator -eq 'Dot' -and [object]::ReferenceEquals($up.CommandElements[0],$c)) -or $up.GetCommandName() -in 'ForEach-Object','%','foreach','Where-Object','?','where')) -or ($up -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $up.Member.Extent.Text -in 'ForEach','Where' -and @($up.Arguments) -contains $c))){$p}
    }
   }
  }
  function Test-ScopeTarget($Variable){
   $c=$Variable;$p=$Variable.Parent
   while($p -is [Management.Automation.Language.ConvertExpressionAst] -or $p -is [Management.Automation.Language.AttributedExpressionAst] -or $p -is [Management.Automation.Language.ArrayLiteralAst]){$c=$p;$p=$p.Parent}
   ($p -is [Management.Automation.Language.AssignmentStatementAst] -and [object]::ReferenceEquals($p.Left,$c)) -or ($p -is [Management.Automation.Language.ForEachStatementAst] -and [object]::ReferenceEquals($p.Variable,$Variable)) -or $Variable.Parent -is [Management.Automation.Language.ParameterAst]
  }
  function Get-ScopeName($Variable){$Variable.VariablePath.UserPath -replace '^(script|global|local|private):',''}
  function Read-ScopeNames([string]$File){
   if($scanned.ContainsKey($File)){return $scanned[$File]}
   $root=[Management.Automation.Language.Parser]::ParseFile((Join-Path $repo $File),[ref]$null,[ref]$null)
   $variables=@($root.FindAll({param($n) $n -is [Management.Automation.Language.VariableExpressionAst]},$true))
   $targets=@{};foreach($v in $variables){if(Test-ScopeTarget $v){$targets[$v]=$true}}
   $locals=@{}
   $names=[Collections.Generic.List[object]]::new()
   foreach($v in $variables){
    $path=$v.VariablePath;$name=Get-ScopeName $v
    if($path.IsDriveQualified -or $v.Parent -is [Management.Automation.Language.UsingExpressionAst] -or $name -in $automatic){continue}
    $bounds=@(Get-ScopeBounds $v);$assigned=$targets.ContainsKey($v)
    if($bounds.Count -and -not($path.IsScript -or $path.IsGlobal)){
     if($assigned){continue}
     $shadowed=$false
     foreach($bound in $bounds){
      if(-not$locals.ContainsKey($bound)){$own=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase);foreach($inner in $bound.FindAll({param($n) $n -is [Management.Automation.Language.VariableExpressionAst]},$true)){if($targets.ContainsKey($inner) -and -not($inner.VariablePath.IsScript -or $inner.VariablePath.IsGlobal)){$own.Add((Get-ScopeName $inner))|Out-Null}};$locals[$bound]=$own}
      if($locals[$bound].Contains($name)){$shadowed=$true;break}
     }
     if($shadowed){continue}
    }
    $names.Add([pscustomobject]@{name=$name;line=$v.Extent.StartLineNumber;file=$File;assigned=$assigned})
   }
   $dots=@(foreach($command in $root.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Dot'},$true)){
    $text=@($command.CommandElements[0].FindAll({param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -like '*.ps1'},$true))
    if(-not$text.Count){continue}
    $relative=$text[-1].Value.Replace('\','/')
    foreach($base in [IO.Path]::GetDirectoryName($File),''){$found=[IO.Path]::GetRelativePath($repo,(Join-Path (Join-Path $repo $base) $relative));if([IO.File]::Exists((Join-Path $repo $found))){$found;break}}
   })
   $scanned[$File]=@{names=$names;dots=$dots};$scanned[$File]
  }
  $twins=[ordered]@{}
  foreach($start in @([IO.Directory]::GetFiles($ToolRoot,'*.ps1')|ForEach-Object {[IO.Path]::GetRelativePath($repo,$_)}|Sort-Object)){
   $group=[Collections.Generic.List[string]]::new();$queue=[Collections.Generic.Queue[string]]::new();$queue.Enqueue($start)
   while($queue.Count){$next=$queue.Dequeue();if($group.Contains($next)){continue};$group.Add($next);foreach($dot in (Read-ScopeNames $next).dots){$queue.Enqueue($dot)}}
   if($group.Count -lt 2){continue}
   foreach($same in @(@(foreach($member in $group){(Read-ScopeNames $member).names})|Group-Object {$_.name.ToLowerInvariant()}|Where-Object {@($_.Group|ForEach-Object name|Sort-Object -Unique -CaseSensitive).Count -gt 1})){
    $spellings=@($same.Group|Group-Object name -CaseSensitive)
    for($i=0;$i -lt $spellings.Count;$i++){for($j=$i+1;$j -lt $spellings.Count;$j++){
     $pair=@(foreach($one in @($spellings[$i].Group|Sort-Object {-not$_.assigned},line)){foreach($two in @($spellings[$j].Group|Sort-Object {-not$_.assigned},line)){if($one.file -cne $two.file){,@($one,$two)}}})|Select-Object -First 1
     if(-not$pair){continue}
     $text=@(foreach($at in $pair){'$'+$at.name+' at '+$at.file+':'+$at.line})
     $key=(@($text|ForEach-Object {$_ -replace ':\d+$',''})|Sort-Object) -join '|'
     if(-not$twins.Contains($key)){$twins[$key]=$text -join ' and '}
    }}
   }
  }
  if($twins.Count){throw ('Script-scope variables differ only in case across dot-sourced scripts: '+(@($twins.Values) -join '; '))}
 }
 'KeyDigest'{
  $found=ConvertTo-RehearsalKeyEvidence (Get-RehearsalRecord 'fixture-user')
  Write-RehearsalRegistryValue 'LocalMachine' $tweakState 'State' @{exists=$true;type=3;data='BAUG'}
  $changed=ConvertTo-RehearsalKeyEvidence (Get-RehearsalRecord 'fixture-user')
  $expected=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](1,2,3)))
  if($found.values[0].bytes -ne 3 -or $changed.values[0].bytes -ne 3 -or $found.values[0].sha256 -cne $expected -or $changed.values[0].sha256 -ceq $expected){throw 'Key evidence does not tell apart values of the same length.'}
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
  $runner=Add-HarnessEntry 'process' @{pid=999998;creationTimeFileTimeUtc='fixture-runner';imagePath='fixture-wrapper'} 'interactive-wrapper' 'runner'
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
