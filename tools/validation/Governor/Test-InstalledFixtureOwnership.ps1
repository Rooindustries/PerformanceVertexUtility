param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutDir,[ValidateSet('checks','exit1','exception','arguments','wait')][string]$Mode='checks',[string]$Value='',[Parameter(Mandatory)][string]$ExpectedMachine)
$ErrorActionPreference='Stop'
if($Mode -eq 'wait'){Start-Sleep -Seconds 5;'PASS private delayed child';exit 0}
if($Mode -eq 'exit1'){'PASS child creates done but exits one';exit 1}
if($Mode -eq 'exception'){throw 'Exact child exception fixture'}
if($Mode -eq 'arguments'){if($Value -cne "space and O'Brien"){throw ('Argument changed: '+$Value)};'PASS exact arguments';exit 0}
if($env:COMPUTERNAME -cne $ExpectedMachine){throw 'Wrong fixture computer'}
$frame='C:\Windows\Temp\roo-industries-percent-folders'
if([IO.File]::ReadAllText((Join-Path $frame 'fixture-owner.txt')).Trim() -cne 'Roo Industries percent folders owned scratch'){throw 'Wrong private fixture parent'}
if(-not [IO.Path]::GetFullPath($OutDir).StartsWith($frame+'\',[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $OutDir)){throw 'Fresh private fixture required'}
if($env:ROO_INDUSTRIES_HARNESS_ROOT){
 if(-not$script:Harness -or $script:Harness.Root -ine $env:ROO_INDUSTRIES_HARNESS_ROOT -or $script:Harness.FrameId -cne $env:ROO_INDUSTRIES_HARNESS_FRAME_ID -or $script:Harness.Manifest -cne $env:ROO_INDUSTRIES_HARNESS_MANIFEST_SHA256 -or $script:Harness.Nonce -cne $env:ROO_INDUSTRIES_HARNESS_NONCE){Open-HarnessRun $env:ROO_INDUSTRIES_HARNESS_ROOT $env:ROO_INDUSTRIES_HARNESS_FRAME_ID $env:ROO_INDUSTRIES_HARNESS_MANIFEST_SHA256 $env:ROO_INDUSTRIES_HARNESS_NONCE}
 Ensure-HarnessOutputDirectory $OutDir
}else{[IO.Directory]::CreateDirectory($OutDir)|Out-Null}
$env:TEMP=$OutDir;$env:TMP=$OutDir
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
. (Join-Path $Source 'backend\scripts\BrandCompatibility.Common.ps1')
$results=[Collections.Generic.List[object]]::new();$processes=[Collections.Generic.List[object]]::new();$files=[Collections.Generic.List[object]]::new();$taskReceipts=[Collections.Generic.List[object]]::new()
function Assert([bool]$Ok,[string]$Message){if(-not$Ok){throw $Message}}
function Refuses([scriptblock]$Body,[string]$Expected=''){$refused=$false;try{&$Body}catch{if($Expected){Assert ($_.Exception.Message.Contains($Expected)) ('Wrong refusal: '+$_.Exception.Message)};$refused=$true;Add-Content (Join-Path $OutDir 'refusals.log') $_.Exception.Message};Assert $refused 'Expected refusal'}
function Case([string]$Name,[scriptblock]$Body){try{&$Body;$results.Add(@{name=$Name;passed=$true});'PASS '+$Name}catch{$results.Add(@{name=$Name;passed=$false;error=$_.Exception.Message});'FAIL '+$Name+' :: '+$_.Exception.Message}}
function Load([string]$Name){$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'tools\validation\Governor\Test-GovernorInstalled.ps1'),[ref]$tokens,[ref]$errors);Assert ($errors.Count -eq 0) 'GI parse';$f=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true));Assert ($f.Count -eq 1) ('Missing exact GI entry '+$Name);Set-Item ('Function:script:'+$Name) ([scriptblock]::Create($f[0].Extent.Text));. ([scriptblock]::Create($f[0].Extent.Text));Set-Item ('Function:script:'+$Name) (Get-Item ('Function:'+$Name)).ScriptBlock}
function Seed-Probe([string]$Name){[IO.Directory]::CreateDirectory((Split-Path (Join-Path $OutDir $Name) -Parent))|Out-Null;$f=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') (Join-Path $OutDir $Name);$files.Add($f.Identity);$f.Dispose();$p=Start-Process $f.Identity.path -ArgumentList '-n','600','127.0.0.1' -WindowStyle Hidden -PassThru;$r=New-OwnedProcess $p;$processes.Add($r);[pscustomobject]@{identity=$r.Identity;file=$f.Identity;original=@{cpuPriority='Normal'};stopped=$false}}
$software=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software');try{$before=ConvertTo-Json @($software.GetValueNames()|Sort-Object|ForEach-Object {@{name=$_;kind=[int]$software.GetValueKind($_);value=$software.GetValue($_,$null,'DoNotExpandEnvironmentNames')}}) -Depth 20 -Compress}finally{$software.Dispose()}
try{
 foreach($name in 'Assert-GiProbeReceipt','Get-GiProbe','Stop-GiProbes','Assert-GiRule','Remove-GiRule','Assert-GiState','Set-StateValue','Save-State','Restore-GiTask','Remove-GiDamagedRule','Invoke-GiCleanup','Check','Start-Probe','Set-GiTaskDisabled','Get-GiTaskWithoutEnabled'){Load $name}
 Case 'actual-GI-stale-native-time-and-wrong-image-refuse' {$row=Seed-Probe 'RooIndustriesGovernorProbe.exe';$script:probeExe=$row.file.path;$script:state=[pscustomobject]@{probes=@($row)};$bad=$row|ConvertTo-Json -Depth 20|ConvertFrom-Json;$bad.identity.creationTimeFileTimeUtc=([long]$bad.identity.creationTimeFileTimeUtc+1).ToString();Refuses {Get-GiProbe $bad};$script:state=[pscustomobject]@{probes=@($bad)};Refuses {Stop-GiProbes};Assert (-not$processes[0].process.HasExited) 'Stale identity killed live probe';$bad=$row|ConvertTo-Json -Depth 20|ConvertFrom-Json;$bad.identity.imagePath=[RooIndustriesValidationOwnership.Native]::Canonical((Join-Path ([Environment]::SystemDirectory) 'cmd.exe'));Refuses {Get-GiProbe $bad};Assert (-not$processes[0].process.HasExited) 'Wrong image killed live probe';$foreignProcess=Start-Process (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') -ArgumentList '-n','600','127.0.0.1' -WindowStyle Hidden -PassThru;$foreignReceipt=New-OwnedProcess $foreignProcess;$processes.Add($foreignReceipt);$bad=$row|ConvertTo-Json -Depth 20|ConvertFrom-Json;$bad.identity.pid=$foreignProcess.Id;$bad.identity.creationTimeFileTimeUtc=$foreignReceipt.Identity.creationTimeFileTimeUtc;Refuses {Get-GiProbe $bad};$script:state=[pscustomobject]@{probes=@($bad)};Refuses {Stop-GiProbes};Assert (-not$foreignProcess.HasExited) 'Current PID wrong actual image killed foreign process'}
 Case 'actual-GI-cleanup-all-retained-and-foreign-same-name-survives' {$owned=Seed-Probe 'owned.exe';$secondProcess=Start-Process $owned.file.path -ArgumentList '-n','600','127.0.0.1' -WindowStyle Hidden -PassThru;$secondReceipt=New-OwnedProcess $secondProcess;$processes.Add($secondReceipt);$second=[pscustomobject]@{identity=$secondReceipt.Identity;file=$owned.file;original=@{cpuPriority='Normal'};stopped=$false};$foreign=Seed-Probe 'foreign\RooIndustriesGovernorProbe.exe';$script:probeExe=$owned.file.path;$script:statePath=Join-Path $OutDir 'cleanup-state.json';$script:state=[pscustomobject]@{probes=@($owned,$second)};Stop-GiProbes;Assert ($processes[$processes.Count-3].process.HasExited -and $secondProcess.HasExited -and -not$processes[$processes.Count-1].process.HasExited) 'GI cleanup crossed process ownership';Assert (@($state.probes|Where-Object {-not$_.stopped}).Count -eq 0) 'Prior receipts forgotten'}
 Case 'actual-GI-changed-rule-refuses-before-delete' {$script:policyRoot=Join-Path $OutDir 'private-policy';[IO.Directory]::CreateDirectory((Join-Path $policyRoot 'rules'))|Out-Null;$script:state=[pscustomobject]@{ruleId=[Guid]::NewGuid().ToString('N');ruleSha256='WRONG';ruleDeleted=$false};$path=Join-Path $policyRoot ('rules\'+$state.ruleId+'.json');[IO.File]::WriteAllText($path,'foreign changed rule');$script:hostCalls=0;function Host-Call {$script:hostCalls++;throw 'Product invocation forbidden'};Refuses {Remove-GiRule};Assert ($hostCalls -eq 0 -and [IO.File]::ReadAllText($path) -ceq 'foreign changed rule') 'Changed rule reached delete'}
 Case 'actual-GI-missing-and-substituted-state-refuse' {$script:fixtureOwner=[pscustomobject]@{fixtureId=[Guid]::NewGuid().ToString('N')};$script:fixtureOwnerHash='EXACT';$script:state=[pscustomobject]@{};Refuses {Assert-GiState};$script:state=[pscustomobject]@{protocol='roo-industries-gi/v1';fixtureId=$fixtureOwner.fixtureId;ownerSha256='CHANGED';probes=@()};Refuses {Assert-GiState}}
 Case 'actual-GI-cleanup-preserves-OptimizationSuite-sibling' {$sibling=Join-Path $OutDir 'foreignOptimizationSuiteSibling';[IO.Directory]::CreateDirectory($sibling)|Out-Null;[IO.File]::WriteAllText((Join-Path $sibling 'foreign.txt'),'keep');$text=[IO.File]::ReadAllText((Join-Path $Source 'tools\validation\Governor\Test-GovernorInstalled.ps1'));Assert ($text -notmatch 'Get-Process -Name .RooIndustriesGovernorProbe.|Remove-Item -LiteralPath \$policyRoot|process-rules\.\*.*Remove-Item|Stop-Process -Id \$worker') 'Broad GI cleanup remains';$script:Work=$OutDir;$script:fixtureOwner=[pscustomobject]@{fixtureId=[Guid]::NewGuid().ToString('N')};$script:fixtureOwnerHash='PRIVATE';$script:state=[pscustomobject]@{protocol='roo-industries-gi/v1';fixtureId=$fixtureOwner.fixtureId;ownerSha256=$fixtureOwnerHash;probes=@()};$script:out=[ordered]@{checks=@()}
  $cleanup=@(Invoke-GiCleanup)
  Assert ($cleanup.Count -eq 1 -and $cleanup[0] -cmatch '^PASS ') 'Expected exactly one successful GI cleanup check'
  Assert ([IO.File]::ReadAllText((Join-Path $sibling 'foreign.txt')) -ceq 'keep') 'Actual GI cleanup changed sibling'
  Assert ($out.left.ownedProbes -eq 0 -and -not$out.left.ownedRuleRemaining -and $out.left.evidenceRetained) 'Fixture cleanup readback incorrect'
 }
 Case 'task-create-only-and-changed-definition-refusal' {$name='RooIndustries_InstalledOwnership_'+[Guid]::NewGuid().ToString('N');$r=Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') '-n 1 127.0.0.1' $OutDir 'S-1-5-18' 3 5;$taskReceipts.Add($r);Refuses {Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') '/c exit 0' $OutDir 'S-1-5-18' 3 5};$folder=Get-OwnedTaskFolder '\';$d=$folder.GetTask($name).Definition;$d.Actions.Item(1).Arguments='-n 2 127.0.0.1';$new=$folder.RegisterTaskDefinition($name,$d,4,'S-1-5-18',$null,5,$null);$changed=Get-OwnedTaskReceipt $name;$taskReceipts.Add($changed);Refuses {Remove-OwnedTask $r};Assert ($folder.GetTask($name).Xml -ceq $changed.xml) 'Foreign changed task altered';$r|ConvertTo-Json -Depth 10|Set-Content (Join-Path $OutDir 'task-before.json');$changed|ConvertTo-Json -Depth 10|Set-Content (Join-Path $OutDir 'task-after.json'); $script:state=[pscustomobject]@{taskVisual=[pscustomobject]@{before=$r;after=$r}};Refuses {Restore-GiTask};Assert ($folder.GetTask($name).Xml -ceq $changed.xml) 'Actual GI restore changed foreign task';Remove-OwnedTask $changed}
 Case 'actual-GI-damaged-rule-file-changed-refuses' {$script:FixtureId=[Guid]::NewGuid().ToString('N');$script:policyRoot=Join-Path $OutDir 'damaged-private';[IO.Directory]::CreateDirectory((Join-Path $policyRoot 'rules'))|Out-Null;$source=Join-Path $OutDir 'damaged-source.json';[IO.File]::WriteAllText($source,'{ this is not a rule');$path=Join-Path $policyRoot ('rules\damaged-'+$FixtureId+'.json');$f=Copy-OwnedProbe $source $path;$identity=$f.Identity;$f.Dispose();$script:state=[pscustomobject]@{damagedRule=$identity};[IO.File]::WriteAllText($path,'foreign changed bytes');Refuses {Remove-GiDamagedRule};Assert ([IO.File]::ReadAllText($path) -ceq 'foreign changed bytes') 'Actual GI damaged cleanup deleted changed content'}
 Case 'actual-GI-unsupported-modes-refuse-before-mutation' {foreach($phase in 'kill-setup','kill-setup-rerun','legacy-before'){Refuses {& (Join-Path $Source 'tools\validation\Governor\Test-GovernorInstalled.ps1') -Phase $phase -Work 'absent' -Source 'absent' -FixtureId ([Guid]::NewGuid().ToString('N')) -SourceManifestSha256 ('0'*64)} 'cannot prove exclusive child ownership'}}
 Case 'actual-GI-missing-substituted-owner-marker-refuses' {
  $m=Get-Content -Raw (Join-Path $Source 'source-verification.json')|ConvertFrom-Json
  $parent=Split-Path $Source -Parent
  $path=Join-Path $parent ('gi-'+$m.frameId)
  Assert (-not(Test-Path -LiteralPath $path)) 'Private owner fixture already exists'
  [IO.Directory]::CreateDirectory($path,(Get-Acl -LiteralPath $parent))|Out-Null
  [IO.File]::WriteAllText((Join-Path $path 'fixture-owner.json'),'foreign substituted marker')
  [IO.File]::WriteAllText((Join-Path $path 'foreign.txt'),'keep')
  foreach($hash in @('',('0'*64))){Refuses {& (Join-Path $Source 'tools\validation\Governor\Test-GovernorInstalled.ps1') -Phase cleanup -Work $path -Source $Source -SourceManifestSha256 (Get-FileHash -LiteralPath (Join-Path $Source 'source-verification.json')).Hash -FixtureId $m.frameId -OwnerSha256 $hash} 'Missing or substituted GI ownership receipt'}
  Assert ([IO.File]::ReadAllText((Join-Path $path 'fixture-owner.json')) -ceq 'foreign substituted marker' -and [IO.File]::ReadAllText((Join-Path $path 'foreign.txt')) -ceq 'keep') 'Actual GI cleanup adopted substituted marker'
 }
 Case 'actual-GI-start-persists-prior-probes-and-stops-on-receipt-write-failure' {
  $compiled=Join-Path $OutDir 'compiled-sleeper.exe'
  $signal=[Guid]::NewGuid().ToString('N')
  Add-Type -TypeDefinition @"
using System.Threading;
public static class InstalledOwnershipSleeper {
 public static void Main() {
  using(var ready=EventWaitHandle.OpenExisting("$signal")) ready.Set();
  Thread.Sleep(600000);
 }
}
"@ -OutputAssembly $compiled -OutputType ConsoleApplication
  $script:probeExe=Join-Path $OutDir 'receipt-sleeper.exe'
  $f=Copy-OwnedProbe $compiled $probeExe
  try{$files.Add($f.Identity);$script:state=[pscustomobject]@{probes=@();probeFile=$f.Identity}}finally{$f.Dispose()}
  $script:statePath=Join-Path $OutDir 'write-failure'
  [IO.Directory]::CreateDirectory($statePath)|Out-Null
  function Read-Controls($Process){
   Assert ($ready.WaitOne(10000)) 'The probe did not enter Main during startup'
   [ordered]@{cpuPriority=[string]$Process.PriorityClass}
  }
  $ready=[Threading.EventWaitHandle]::new($false,'AutoReset',$signal)
  $reader=$null
  try{
   Refuses {Start-Probe}
   Assert ($state.probes.Count -eq 1) 'Created probe receipt absent in memory'
   $p=Get-GiProbe $state.probes[0]
   Assert ($null -eq $p -or $p.HasExited) 'Receipt write failure left owned probe alive'
   [void]$ready.Reset()
   $script:statePath=Join-Path $OutDir 'all-probes-state.json'
   $reader=[IO.File]::Open($probeExe,'Open','Read','Read')
   $first=Start-Probe
   $processes.Add((New-OwnedProcess $first))
   $prior=$state.probes[1].identity.creationTimeFileTimeUtc
   $second=Start-Probe
   $secondReceipt=New-OwnedProcess $second
   $processes.Add($secondReceipt)
   $saved=Get-Content -Raw $statePath|ConvertFrom-Json
   Assert ($saved.probes.Count -eq 3 -and $saved.probes[1].identity.creationTimeFileTimeUtc -ceq $prior -and $saved.probes[2].identity.creationTimeFileTimeUtc -ceq $secondReceipt.Identity.creationTimeFileTimeUtc) 'Actual GI start overwrote older ownership receipt'
   Stop-GiProbes
   Assert ($first.HasExited -and $second.HasExited) 'Actual retained probes remain'
  }finally{if($reader){$reader.Dispose()};$ready.Dispose()}
 }
 Case 'actual-GI-task-toggle-default-enabled-exact-roundtrip' {$name='RooIndustries_InstalledOwnership_'+[Guid]::NewGuid().ToString('N');$r=Register-OwnedProbeTask $name (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') '-n 1 127.0.0.1' $OutDir 'S-1-5-18' 3 5;$taskReceipts.Add($r);$script:fixtureToggleName=$name;function Tasks {Get-ScheduledTask -TaskName $script:fixtureToggleName -TaskPath '\'};$script:state=[pscustomobject]@{taskVisual=$null};$script:statePath=Join-Path $OutDir 'toggle-state.json';try{Set-GiTaskDisabled;Assert (-not(Get-OwnedTaskFolder '\').GetTask($name).Enabled) 'Actual GI task was not disabled';$taskReceipts.Add($state.taskVisual.after);Restore-GiTask;Assert-OwnedTaskUnchanged $r;Assert ((Get-OwnedTaskFolder '\').GetTask($name).Enabled) 'Actual GI restore did not restore default Enabled'}finally{if($state.taskVisual){Remove-OwnedTask $state.taskVisual.after}else{Remove-OwnedTask $r}}}
 Case 'actual-GI-valid-account-principal-and-exact-toggle-roundtrip' {
  Load 'Tasks'
  $script:sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $script:policyRoot=Join-Path $OutDir 'exact-task-policy';[IO.Directory]::CreateDirectory($policyRoot)|Out-Null
  $script:hostExe=Join-Path $OutDir 'task-host.exe';$f=Copy-OwnedProbe (Join-Path ([Environment]::SystemDirectory) 'PING.EXE') $hostExe;$files.Add($f.Identity);$f.Dispose()
  $hash=[Security.Cryptography.SHA256]::Create();try{$suffix=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid+'|'+$policyRoot.ToUpperInvariant())))).Replace('-','').Substring(0,20)}finally{$hash.Dispose()}
  $name='RooIndustriesOptimizationSuite.ProcessRules.'+$suffix
  $expected=New-RooIndustriesElevatedTaskAction $hostExe @('policy-run',(Join-Path $policyRoot 'worker-request.json')) (Split-Path $hostExe -Parent)
  $r=Register-OwnedProbeTask $name $expected.Execute $expected.Arguments $expected.WorkingDirectory $sid 3 3;$taskReceipts.Add($r)
  $folder=Get-OwnedTaskFolder '\';$d=$folder.GetTask($name).Definition;$d.RegistrationInfo.Description='Roo Industries process rules | '+$sid+' | '+$policyRoot;[void]$folder.RegisterTaskDefinition($name,$d,4,$sid,$null,3,$null);$r=Get-OwnedTaskReceipt $name;$taskReceipts.Add($r)
  $foreignRoot=Join-Path $OutDir 'foreign-task-policy';[IO.Directory]::CreateDirectory($foreignRoot)|Out-Null
  $hash=[Security.Cryptography.SHA256]::Create();try{$foreignSuffix=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid+'|'+$foreignRoot.ToUpperInvariant())))).Replace('-','').Substring(0,20)}finally{$hash.Dispose()}
  $foreignName='RooIndustriesOptimizationSuite.ProcessRules.'+$foreignSuffix
  $foreignAction=New-RooIndustriesElevatedTaskAction $hostExe @('policy-run',(Join-Path $foreignRoot 'worker-request.json')) (Split-Path $hostExe -Parent)
  $foreign=Register-OwnedProbeTask $foreignName $foreignAction.Execute $foreignAction.Arguments $foreignAction.WorkingDirectory $sid 3 3;$taskReceipts.Add($foreign)
  $d=$folder.GetTask($foreignName).Definition;$d.RegistrationInfo.Description='Roo Industries process rules | '+$sid+' | '+$foreignRoot;[void]$folder.RegisterTaskDefinition($foreignName,$d,4,$sid,$null,3,$null);$foreign=Get-OwnedTaskReceipt $foreignName;$taskReceipts.Add($foreign)
  $cim=Get-ScheduledTask -TaskName $name -TaskPath '\'
  @{receipt=$r;cim=($cim|Select-Object TaskName,TaskPath,Description,@{n='UserId';e={$_.Principal.UserId}},@{n='WorkingDirectory';e={$_.Actions[0].WorkingDirectory}})}|ConvertTo-Json -Depth 20|Set-Content (Join-Path $OutDir 'scope-real-response.json')
  Assert ($cim.Principal.UserId -notmatch '^S-1-' -and [Security.Principal.NTAccount]::new($cim.Principal.UserId).Translate([Security.Principal.SecurityIdentifier]).Value -ceq $sid) 'Native current account-name principal not reproduced'
  $xml=[xml]$r.xml;$ns=[Xml.XmlNamespaceManager]::new($xml.NameTable);$ns.AddNamespace('t',$xml.DocumentElement.NamespaceURI)
  Assert ($xml.SelectSingleNode('/t:Task/t:Principals/t:Principal/t:UserId',$ns).InnerText -ceq $sid) 'Native XML does not retain current SID'
  Assert (@(Tasks).Count -eq 1) 'Exact GI task selection differs'
  $script:state=[pscustomobject]@{taskVisual=$null};$script:statePath=Join-Path $OutDir 'scope-toggle-state.json'
  Set-GiTaskDisabled;Assert (-not$folder.GetTask($name).Enabled) 'Valid account-name task was not disabled';$taskReceipts.Add($state.taskVisual.after)
  Restore-GiTask;Assert-OwnedTaskUnchanged $r;Assert-OwnedTaskUnchanged $foreign
  $script:scopeTask=[pscustomobject]@{name=$name;before=$r;foreign=$foreign;expected=$expected;foreignAction=$foreignAction}
 }
 Case 'actual-GI-foreigncwd-refuses-toggle-and-preserves-exact-task' {
  Assert ($null -ne $scopeTask) 'Valid account fixture did not complete';$name=$scopeTask.name;$r=$scopeTask.before;$foreign=$scopeTask.foreign;$folder=Get-OwnedTaskFolder '\'
  [IO.Directory]::CreateDirectory((Join-Path $OutDir 'foreign'))|Out-Null
  $d=$folder.GetTask($name).Definition;$d.Actions.Item(1).WorkingDirectory=Join-Path $OutDir 'foreign';[void]$folder.RegisterTaskDefinition($name,$d,4,$sid,$null,3,$null);$changed=Get-OwnedTaskReceipt $name;$taskReceipts.Add($changed)
  Refuses {Set-GiTaskDisabled} 'Governor task action differs'
  Assert-OwnedTaskUnchanged $changed;Assert-OwnedTaskUnchanged $foreign
  Assert ($null -eq $state.taskVisual -and $folder.GetTask($name).Enabled) 'Foreign working directory reached task mutation'
  @{before=$r;after=$changed;foreign=$foreign}|ConvertTo-Json -Depth 15|Set-Content (Join-Path $OutDir 'scope-foreigncwd.json')
 }
 Case 'actual-GI-foreignroot-refuses-toggle-and-preserves-adjacent-root' {
  Assert ($null -ne $scopeTask) 'Valid account fixture did not complete';$name=$scopeTask.name;$r=$scopeTask.before;$foreign=$scopeTask.foreign;$expected=$scopeTask.expected;$foreignAction=$scopeTask.foreignAction;$folder=Get-OwnedTaskFolder '\'
  $d=$folder.GetTask($name).Definition;$d.Actions.Item(1).WorkingDirectory=$expected.WorkingDirectory;$d.Actions.Item(1).Arguments=$foreignAction.Arguments;[void]$folder.RegisterTaskDefinition($name,$d,4,$sid,$null,3,$null);$changed=Get-OwnedTaskReceipt $name;$taskReceipts.Add($changed)
  Refuses {Set-GiTaskDisabled} 'Governor task action differs'
  Assert-OwnedTaskUnchanged $changed;Assert-OwnedTaskUnchanged $foreign
  Assert ($null -eq $state.taskVisual -and $folder.GetTask($name).Enabled) 'Foreign policy root reached task mutation'
  @{before=$r;after=$changed;foreign=$foreign}|ConvertTo-Json -Depth 15|Set-Content (Join-Path $OutDir 'scope-foreignroot.json')
  Remove-OwnedTask $changed;Remove-OwnedTask $foreign
 }
 Case 'actual-GI-guid-damaged-rule-roundtrip-preserves-foreign' {
  Load 'Set-GiDamagedRule';function Assert-GiProductScope {}
  $script:FixtureId=[Guid]::NewGuid().ToString('N');$script:Work=$OutDir;$script:policyRoot=Join-Path $OutDir 'damaged-roundtrip';[IO.Directory]::CreateDirectory((Join-Path $policyRoot 'rules'))|Out-Null
  $foreign=Join-Path $policyRoot 'rules\damaged-foreign.json';[IO.File]::WriteAllText($foreign,'foreign rule');$script:state=[pscustomobject]@{damagedRule=$null};$script:statePath=Join-Path $OutDir 'damaged-roundtrip-state.json'
  Set-GiDamagedRule;Refuses {Set-GiDamagedRule} 'Existing damaged-rule fixture retained';$path=$state.damagedRule.path;Remove-GiDamagedRule
  Assert (-not(Test-Path -LiteralPath $path) -and [IO.File]::ReadAllText($foreign) -ceq 'foreign rule') 'GUID damaged-rule cleanup crossed ownership'
 }
}finally{
 foreach($r in $processes){Stop-OwnedProcess $r;$r.process.Dispose()};foreach($identity in $files){$f=Open-OwnedProbe $identity;try{Remove-OwnedProbe $f}finally{$f.Dispose()}};foreach($r in $taskReceipts){try{Remove-OwnedTask $r}catch{}}
 $software=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software');try{$after=ConvertTo-Json @($software.GetValueNames()|Sort-Object|ForEach-Object {@{name=$_;kind=[int]$software.GetValueKind($_);value=$software.GetValue($_,$null,'DoNotExpandEnvironmentNames')}}) -Depth 20 -Compress}finally{$software.Dispose()};$results|ConvertTo-Json -Depth 15|Set-Content (Join-Path $OutDir 'checks.json');$leftovers=@{registryUnchanged=($before -ceq $after);tasksRemaining=@($taskReceipts|ForEach-Object {Get-ScheduledTask -TaskName $_.name -ErrorAction SilentlyContinue}).Count;processesRemaining=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($OutDir+'\',[StringComparison]::OrdinalIgnoreCase)}).Count};$leftovers|ConvertTo-Json|Set-Content (Join-Path $OutDir 'leftovers.json');Assert $leftovers.registryUnchanged 'HKCU Software root changed';Assert ($leftovers.tasksRemaining -eq 0 -and $leftovers.processesRemaining -eq 0) 'Native fixture task or process remains'
}
if(@($results|Where-Object {-not$_.passed}).Count -or $results.Count -ne 15){exit 1}
