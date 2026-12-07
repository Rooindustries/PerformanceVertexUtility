param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
. (Join-Path $Source 'tools\validation\Update\Harness.Common.ps1')
$nonce=Initialize-HarnessInvocation 'trace-ownership' $OutRoot
Ensure-HarnessOutputDirectory $OutRoot
$directory=New-HarnessEvidenceDirectory $OutRoot 'trace-ownership'
$main=$script:Harness;$rows=[Collections.Generic.List[object]]::new();$status='fail';$foreign=$null;$leak=$null;$failure=$null
function Wait-Trace([scriptblock]$Action,[string]$Name){$until=[DateTime]::UtcNow.AddSeconds(20);do{$value=& $Action;if($value){return $value};Start-Sleep -Milliseconds 50}while([DateTime]::UtcNow -lt $until);throw ('Trace fixture timed out: '+$Name)}
function New-TraceFolder([string]$Path,[string]$Dacl){New-HarnessDirectory $Path 'trace-fixture'|Out-Null;$plain=Get-HarnessPlainPath $Path;$security=[IO.Directory]::GetAccessControl($plain,'Access');$security.SetSecurityDescriptorSddlForm($Dacl,'Access');[IO.Directory]::SetAccessControl($plain,$security)}
function ExplorerDialogs([string]$Image){Add-Type -AssemblyName UIAutomationClient;@(Get-Process explorer|ForEach-Object {[RooIndustriesHarnessWindow]::VisibleWindows($_.Id)}|ForEach-Object {[Windows.Automation.AutomationElement]::FromHandle($_)}|Where-Object {$_.Current.Name -ieq $Image})}
$userRead='D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)';$adminOnly='D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
function Trigger($Root,[string]$Gate){
 $ready=Wait-Trace {try{[Threading.EventWaitHandle]::OpenExisting($Gate)}catch [Threading.WaitHandleCannotBeOpenedException]{$null}} 'root ready event'
 $locked=$null
 try{
  $until=[DateTime]::UtcNow.AddSeconds(5)
  while(-not$locked){try{$locked=[IO.FileStream]::new((Get-HarnessLongPath ($script:Harness.LedgerPath+'.lock')),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}catch [IO.IOException]{if(($_.Exception.HResult -band 0xffff) -notin 32,33 -or [DateTime]::UtcNow -ge $until){throw};Start-Sleep -Milliseconds 50}}
  $ready.Set()|Out-Null;Start-Sleep -Milliseconds 800
 }
 finally{if($locked){$locked.Dispose()};$ready.Dispose()}
 if(-not$Root.process.WaitForExit(10000)){throw 'Fixture root did not exit'}
}
function ChildPid([string]$Image){
 Wait-Trace {$matches=@(Get-CimInstance Win32_Process|Where-Object ExecutablePath -IEQ $Image);if($matches.Count -gt 1){throw 'Fixture child is ambiguous'};if($matches.Count){[int]$matches[0].ProcessId}} 'unique child'
}
function Birth([int]$ProcessId){$p=Get-Process -Id $ProcessId;try{[RooIndustriesValidationOwnership.Native]::Created($p.Handle)}finally{$p.Dispose()}}
function TraceEntry([int]$ProcessId,[long]$NativeBirth){
 Wait-Trace {Receive-ProcessTrace;$match=Get-HarnessBirthMatch @(Get-HarnessEntries|Where-Object {$_.kind -eq 'trace' -and $_.nonce -ceq $script:Harness.Nonce}) $ProcessId $NativeBirth;if($match.matches.Count -gt 1){throw 'Fixture trace event is ambiguous'};if($match.unique){$match.matches[0]}} 'process-start event'
}
try{
 $launcher=Join-Path $directory 'RooTraceParent.exe'
 New-HarnessConsoleAssembly -Path $launcher -Code @'
using System;
using System.Diagnostics;
using System.Threading;
public static class RooTraceParent {
 public static void Main(string[] args) {
  if(args[0]=="child"){Thread.Sleep(120000);return;}
  if(args[0]=="middle"){Process.Start(new ProcessStartInfo(args[1],"child"){UseShellExecute=false,CreateNoWindow=true});Thread.Sleep(25);return;}
  using(var ready=new EventWaitHandle(false,EventResetMode.ManualReset,args[2]))ready.WaitOne();
  var middle=Process.Start(new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName,"middle \""+args[1]+"\""){UseShellExecute=false,CreateNoWindow=true});middle.WaitForExit();
 }
}
'@
 Register-HarnessFile $launcher 'trace-fixture'|Out-Null
 $open=Join-Path $directory 'open';New-TraceFolder $open $userRead
 $image=Join-Path $open 'RooTraceSharedChild.exe';Copy-HarnessFile $launcher $image|Out-Null
 $gate='Local\RooTrace-'+$nonce+'-owned'
 $root=Start-OwnedProcess -FilePath $launcher -ArgumentList ('root "'+$image+'" "'+$gate+'"') -Purpose trace-fixture
 Trigger $root $gate;$childId=ChildPid $image;$event=TraceEntry $childId (Birth $childId)
 $child=Wait-Trace {Test-TracedDescendant $childId -PassThru -Ancestor $root} 'trace adoption after parent exit'
 if($child.OwnershipProof.kind -cne 'trace' -or $child.OwnershipProof.eventIds.Count -lt 2 -or -not$root.process.HasExited){throw 'Dead-parent case did not use the recorded trace chain'}
 $rows.Add(@{check='i 25 ms parent during 800 ms ledger lock';status='pass';observed=@{proof=$child.OwnershipProof;root=$root.Identity;child=$child.Identity;rootExited=$root.process.HasExited;middleLifetimeMs=25;ledgerLockedMs=800}})
 Stop-HarnessProcess $root
 $retained=Test-TracedDescendant $childId -PassThru -Ancestor $root
 if(-not$retained -or -not$retained.RetainedOwnershipProof -or $retained.Identity.creationTimeFileTimeUtc -cne $child.Identity.creationTimeFileTimeUtc -or $retained.OwnershipProof.kind -cne 'trace'){throw 'An accepted trace proof was lost after its owned root exited.'}
 $rows.Add(@{check='accepted trace proof survives owned root receipt retirement';status='pass';observed=@{root=$root.Identity;rootExited=$root.process.HasExited;child=$retained.Identity;proof=$retained.OwnershipProof;retained=$retained.RetainedOwnershipProof}})
 Stop-HarnessProcess $child

 $foreignRoot='C:\RooBuild\roo-industries-trace-foreign-'+[Guid]::NewGuid().ToString('N')
 $foreignFolder=New-HarnessDirectory $foreignRoot 'foreign-trace-fixture'
 $foreignId=$foreignRoot.Substring($foreignRoot.Length-32);$foreignNonce=[Guid]::NewGuid().ToString('N');$foreignManifest='0'*64
 $ledger=@{protocol='roo-harness-ledger/v1';machine=$env:COMPUTERNAME;frameId=$foreignId;manifestSha256=$foreignManifest;entries=@();invocations=@(@{nonce=$foreignNonce;scenario='foreign-trace-fixture';startedAtUtc=[DateTime]::UtcNow.ToString('o');status='running';cleanupErrors=@()})}
 $stream=[IO.FileStream]::new((Get-HarnessLongPath (Join-Path $foreignRoot 'ledger.json')),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
 try{$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($ledger|ConvertTo-Json -Depth 20));$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
 Open-HarnessRun $foreignRoot $foreignId $foreignManifest $foreignNonce
 $foreign=$script:Harness;Start-ProcessTrace|Out-Null
 $foreignOpen=Join-Path $foreignRoot 'open';New-TraceFolder $foreignOpen $userRead
 $foreignLauncher=Join-Path $foreignOpen 'RooTraceParent.exe';Copy-HarnessFile $launcher $foreignLauncher|Out-Null
 $gate='Local\RooTrace-'+$nonce+'-foreign'
 $foreignParent=Start-HarnessExplorerProcess $foreignLauncher ('root "'+$image+'" "'+$gate+'"') 'foreign-trace-parent'
 $script:Harness=$main;Trigger $foreignParent $gate;$childId=ChildPid $image;$event=TraceEntry $childId (Birth $childId)
 if(Test-TracedDescendant $childId){throw 'Same-image child of a non-owned parent was adopted'}
 if(@(Get-HarnessEntries|Where-Object {$_.kind -eq 'process' -and $_.identity.pid -eq $childId -and $_.state -eq 'active'}).Count){throw 'Refusal wrote a process ownership entry'}
 $rows.Add(@{check='ii same image from non-owned parent';status='pass';observed=@{image=$image;parent=$foreignParent.Identity;childPid=$childId;event=$event.identity;adopted=$false}})
 $script:Harness=$foreign;$foreignChild=Wait-Trace {Test-TracedDescendant $childId -PassThru -Ancestor $foreignParent} 'foreign owner cleanup proof';Stop-HarnessProcess $foreignChild
 Complete-HarnessInvocation 'pass' -Cleanup|Out-Null;$script:Harness=$main
 Remove-HarnessEntry $foreignFolder;$foreign=$null

 $gate='Local\RooTrace-'+$nonce+'-reuse'
 $root=Start-OwnedProcess -FilePath $launcher -ArgumentList ('root "'+$image+'" "'+$gate+'"') -Purpose trace-fixture
 Trigger $root $gate;$childId=ChildPid $image;$native=Birth $childId;$event=TraceEntry $childId $native
 $original=$event.identity.timeCreatedFileTimeUtc;$wrong=($native+150000000).ToString()
 Start-Sleep -Seconds 16
 Invoke-HarnessLedger {param($l) (@($l.entries|Where-Object id -CEQ $event.id)[0]).identity.timeCreatedFileTimeUtc=$wrong}|Out-Null
 try{
  if(Test-TracedDescendant $childId){throw 'Native/event creation mismatch was accepted'}
  $inside=[long]$wrong -ge $main.Trace.Start.ToFileTimeUtc() -and [long]$wrong -le [DateTime]::UtcNow.ToFileTimeUtc()
  if(-not$inside){throw 'Reuse fixture accidentally tested an out-of-window event'}
  $rows.Add(@{check='iii simulated PID reuse native/event mismatch';status='pass';observed=@{childPid=$childId;nativeBirth=$native.ToString();eventTime=$wrong;differenceSeconds=15;insideInvocationWindow=$inside;adopted=$false}})
 }finally{Invoke-HarnessLedger {param($l) (@($l.entries|Where-Object id -CEQ $event.id)[0]).identity.timeCreatedFileTimeUtc=$original}|Out-Null}
 $rootEvent=TraceEntry ([int]$root.Identity.pid) ([long]$root.Identity.creationTimeFileTimeUtc);$rootName=$rootEvent.identity.processName
 Invoke-HarnessLedger {param($l) (@($l.entries|Where-Object id -CEQ $rootEvent.id)[0]).identity.processName='RooTraceForeignParent.exe'}|Out-Null
 try{
  if(Test-TracedDescendant $childId -Ancestor $root){throw 'A different root start identity was accepted'}
  $rows[$rows.Count-1].observed.rootEventMismatchRefused=$true
 }finally{Invoke-HarnessLedger {param($l) (@($l.entries|Where-Object id -CEQ $rootEvent.id)[0]).identity.processName=$rootName}|Out-Null}
 $child=Wait-Trace {Test-TracedDescendant $childId -PassThru -Ancestor $root} 'cleanup after correct event restored';Stop-HarnessProcess $child
 $birth=[DateTime]::UtcNow.ToFileTimeUtc()
 $synthetic=@(@{identity=@{processId=123;timeCreatedFileTimeUtc=($birth+1000000).ToString()}},@{identity=@{processId=123;timeCreatedFileTimeUtc=($birth+2000000).ToString()}})
 $match=Get-HarnessBirthMatch $synthetic 123 $birth
 if($match.unique -or $match.matches.Count -ne 2){throw 'Ambiguous synthetic birth events were accepted'}
 $rows.Add(@{check='CR9 two same-PID start events in birth window refuse';status='pass';observed=@{standIn=$true;pid=123;events=2;refused=$true}})
 $leakRoot='C:\RooBuild\roo-industries-trace-leak-'+[Guid]::NewGuid().ToString('N')
 $leakFolder=New-HarnessDirectory $leakRoot 'leak-trace-fixture'
 $leakId=$leakRoot.Substring($leakRoot.Length-32);$leakNonce=[Guid]::NewGuid().ToString('N');$leakManifest='0'*64
 $ledger=@{protocol='roo-harness-ledger/v1';machine=$env:COMPUTERNAME;frameId=$leakId;manifestSha256=$leakManifest;entries=@();invocations=@(@{nonce=$leakNonce;scenario='leak-trace-fixture';startedAtUtc=[DateTime]::UtcNow.ToString('o');status='running';cleanupErrors=@()})}
 $stream=[IO.FileStream]::new((Get-HarnessLongPath (Join-Path $leakRoot 'ledger.json')),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
 try{$bytes=[Text.UTF8Encoding]::new($false).GetBytes(($ledger|ConvertTo-Json -Depth 20));$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
 $ownerScript=Join-Path $directory 'trace-owner.ps1'
 [IO.File]::WriteAllText((Get-HarnessLongPath $ownerScript),"param(`$Common,`$Root,`$Id,`$Manifest,`$Nonce)`n`$ErrorActionPreference='Stop'`n. `$Common`nOpen-HarnessRun `$Root `$Id `$Manifest `$Nonce`nStart-ProcessTrace|Out-Null`n")
 Register-HarnessFile $ownerScript 'trace-fixture'|Out-Null
 Open-HarnessRun $leakRoot $leakId $leakManifest $leakNonce;$leak=$script:Harness;$script:Harness=$main
 $owner=Start-OwnedProcess -FilePath (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$ownerScript+'" "'+(Join-Path $Source 'tools\validation\Update\Harness.Common.ps1')+'" "'+$leakRoot+'" '+$leakId+' '+$leakManifest+' '+$leakNonce) -Purpose trace-fixture
 if(-not$owner.process.WaitForExit(60000) -or $owner.process.ExitCode -ne 0){throw 'Trace owner fixture did not start its trace and exit'}
 $script:Harness=$leak
 $session='RooIndustriesHarnessTrace-'+(Invoke-HarnessLedger {param($l) (@($l.invocations|Where-Object nonce -CEQ $leakNonce)[0]).trace.nonce} -NoWrite)
 $left=[bool](logman query -ets|Select-String -SimpleMatch $session)
 Complete-HarnessInvocation 'pass' -Cleanup|Out-Null;$script:Harness=$main;$leak=$null
 $after=[bool](logman query -ets|Select-String -SimpleMatch $session)
 if(-not$left -or $after){throw ('Invocation cleanup did not stop the trace session its exited owner left running: left='+$left+' after='+$after)}
 $rows.Add(@{check='iv invocation cleanup stops the trace session of an owner that exited without stopping it';status='pass';observed=@{session=$session;leftByOwner=$left;afterCleanup=$after;owner=$owner.Identity}})
 Remove-HarnessEntry $leakFolder
 $closed=Join-Path $directory 'closed';New-TraceFolder $closed $adminOnly
 $closedImage=Join-Path $closed 'RooTraceParent.exe';Copy-HarnessFile $launcher $closedImage|Out-Null
 $timer=[Diagnostics.Stopwatch]::StartNew();$opened=$null;$refusal=$null
 try{$opened=Start-HarnessExplorerProcess $closedImage 'child' 'unreadable-trace-parent'}catch{$refusal=$_.Exception.Message}
 $seconds=[int]$timer.Elapsed.TotalSeconds;$left=(ExplorerDialogs $closedImage).Count
 if($opened){Stop-HarnessProcess $opened;throw 'Explorer started an image its user cannot open'}
 if($refusal -cne 'Explorer did not start the fixture and its launch call did not return; error dialogs closed: 1; call returned after close: True' -or $seconds -gt 60 -or $left){throw ('Explorer launch of an unreadable image did not fail cleanly: '+$refusal+' seconds='+$seconds+' dialogsLeft='+$left)}
 $rows.Add(@{check='v Explorer launch of an image its user cannot open fails within the deadline and leaves no dialog';status='pass';observed=@{image=$closedImage;refusal=$refusal;seconds=$seconds;dialogsLeft=$left}})
 $status='pass'
}catch{$failure=$_}finally{
 if($foreign){$script:Harness=$foreign;try{Complete-HarnessInvocation 'fail' -Cleanup|Out-Null}catch{if(-not$failure){$failure=$_}}finally{$script:Harness=$main}}
 if($leak){
  try{$script:Harness=$main;Stop-HarnessProcess $owner}catch{if(-not$failure){$failure=$_}}
  $script:Harness=$leak;try{Complete-HarnessInvocation 'fail' -Cleanup|Out-Null}catch{if(-not$failure){$failure=$_}}finally{$script:Harness=$main}
 }
 if($failure){$status='fail'}
 try{$status=Complete-HarnessInvocation $status -Cleanup}catch{if(-not$failure){$failure=$_};$status='fail'}
 try{Write-HarnessResult $directory 'receipt.json' @{status=$status;checks=@($rows)}|Out-Null}catch{if(-not$failure){$failure=$_}}
 if($failure){throw $failure}
}
