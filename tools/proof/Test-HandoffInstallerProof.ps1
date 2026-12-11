param([string]$OutDir=(Join-Path $PWD 'artifacts\handoff-proof'))
$ErrorActionPreference='Stop'
$Source=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
. (Join-Path $Source 'tools\validation\LoadTimes\LoadTimesHandoff.Common.ps1')
. (Join-Path $PSScriptRoot 'HandoffProofTasks.ps1')
function Get-OwnedTaskFolder([string]$Path){$service=New-Object -ComObject Schedule.Service;$service.Connect();$service.GetFolder($(if($Path -ceq '\'){$Path}else{$Path.TrimEnd('\')}))}
$fixed=[bool](Get-Command Invoke-HandoffInstallerStep -ErrorAction SilentlyContinue)
$failures=0;$folders=[Collections.Generic.List[string]]::new()
function Line([string]$Text){$Text;Add-Content -LiteralPath (Join-Path $OutDir 'proof.log') -Value $Text}
function Check([bool]$Ok,[string]$Name){if($Ok){Line ('PASS '+$Name)}else{$script:failures++;Line ('FAIL '+$Name)}}
function Refuses([scriptblock]$Body,[string]$Name,[string]$Expect){try{& $Body|Out-Null;Check $false ($Name+' (accepted)')}catch{$m=$_.Exception.Message;Line ('LINE '+$m);Check ($m -clike ('*'+$Expect+'*')) $Name}}
function New-ProtectedDirectory([string]$Path) {
    [IO.Directory]::CreateDirectory($Path)|Out-Null
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach($sid in 'S-1-5-32-544','S-1-5-18'){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function New-Case([string]$Name) {
    $case=Join-Path $OutDir $Name;New-ProtectedDirectory $case
    $epoch=Join-Path $case 'epoch-installed';$scenarios=Join-Path $case 'scenarios';New-ProtectedDirectory $epoch;New-ProtectedDirectory $scenarios
    $lease=Join-Path $epoch 'lease.json'
    Save-HandoffJson $lease @{label='installed';sid=$proofSid;startUtc=[DateTime]::UtcNow.ToString('o');baselineHash=('A'*64)} -Create
    $context=New-HandoffContext $scenarios $lease;Initialize-HandoffLedger $context
    $folder='RooHandoffProof-'+[Guid]::NewGuid().ToString('N');(Get-OwnedTaskFolder '\').CreateFolder($folder)|Out-Null;$script:folders.Add($folder)
    $taskPath='\'+$folder+'\'
    $app=Join-Path $case 'Roo Industries\Optimization Suite';$policy=Join-Path $case ('policy-'+[Guid]::NewGuid().ToString('N'))
    Register-ProofGovernor $taskPath (Join-Path $case 'Earlier Suite') $policy
    Register-ProofTimer $taskPath (Join-Path $case 'earlier\timer-startup.ps1') $policy
    $tasks=@((Get-OwnedTaskReceipt (Get-ProofGovernorName $policy) $taskPath),(Get-OwnedTaskReceipt (Get-ProofTimerName) $taskPath))
    $producer=Join-Path $scenarios 'migration-before';New-ProtectedDirectory $producer
    $resources=Join-Path $case 'fixture-resources.json';@{scenario='migration-before';tasks=$tasks;processes=@()}|ConvertTo-Json -Depth 12|Set-Content -LiteralPath $resources
    $fixture=Join-Path $case 'fixture-producer.ps1'
    @'
param([string]$OutDir,[string]$ResourcePath)
Copy-Item -LiteralPath $ResourcePath -Destination (Join-Path $OutDir 'persistent-resources.json')
'00:00:00Z PASS proof producer'|Set-Content (Join-Path $OutDir 'migration-before.log')
'00:00:01Z RESULT failures=0'|Add-Content (Join-Path $OutDir 'migration-before.log')
'x'|Set-Content (Join-Path $OutDir 'migration-before.done')
'@|Set-Content -LiteralPath $fixture
    $request=New-HandoffProducerRequest $context 'migration-before' $producer $fixture @{OutDir=$producer;ResourcePath=$resources} $tasks[0]
    $psi=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+(Join-Path $Source 'tools\validation\LoadTimes\Invoke-LoadTimesProducer.ps1')+'" -RequestPath "'+$request+'" -Minutes 2'));$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    $wrapper=[Diagnostics.Process]::Start($psi)
    try{if(-not$wrapper.WaitForExit(180000)){throw 'Proof producer timeout'};if($wrapper.ExitCode -ne 0){throw 'Proof producer failed'}}finally{$wrapper.Dispose()}
    Add-HandoffProducer $context 'migration-before' $producer
    [pscustomobject]@{case=$case;context=$context;taskPath=$taskPath;app=$app;policy=$policy;governor=(Get-ProofGovernorName $policy);timer=(Get-ProofTimerName)}
}
function Get-StepDirectory($Case,[string]$Step){$out=Join-Path $Case.case ('step-'+$Step);New-ProtectedDirectory $out;$out}
function Invoke-FakeSetup($Case,[string]$Out,[string]$Mode) {
    $request=Join-Path $Out 'fake-request.json'
    @{mode=$Mode;taskPath=$Case.taskPath;app=$Case.app;outsideApp=(Join-Path $Case.case 'Elsewhere Suite');policy=$Case.policy;log=(Join-Path $Out 'setup.log')}|ConvertTo-Json|Set-Content -LiteralPath $request
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+(Join-Path $PSScriptRoot 'Invoke-FakeInstaller.ps1')+'" -RequestPath "'+$request+'"') -Wait -PassThru -WindowStyle Hidden
    $clock.Stop()
    [ordered]@{installer='fake';exit=$p.ExitCode;status='done';completed=$true;process=[ordered]@{pid=$p.Id;creationTimeFileTimeUtc=$p.StartTime.ToFileTimeUtc()};elapsedMilliseconds=$clock.ElapsedMilliseconds}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $Out 'setup-temp-acl.json')
    if($p.ExitCode -ne 0){throw ('Fake installer failed with '+$p.ExitCode)}
}
function Step($Case,[string]$Step,[string]$Mode,[scriptblock]$After={}) {
    $out=Get-StepDirectory $Case $Step
    Invoke-HandoffInstallerStep $Case.context $Step $out $Case.app {Invoke-FakeSetup $Case $out $Mode;& $After}
}
function Get-Records([string]$Path) {
    $raw=[IO.File]::ReadAllText($Path);$v=@((Read-HandoffJson $Path).value)
    foreach($x in $v){Line ('LINE record '+$x.task+' step='+$x.step+' '+((@('Settings','Conditions','Triggers','Actions','Principals','RegistrationInfo','securityDescriptor')|ForEach-Object {$_+' '+$x.recorded.$_+' -> '+$x.live.$_}) -join '; '))|Out-Host}
    [pscustomobject]@{records=$v;hashesOnly=(-not$raw.Contains($proofSid) -and -not$raw.Contains('D:') -and -not$raw.Contains($env:COMPUTERNAME))}
}
function Test-RecordHashes($Record){foreach($side in $Record.recorded,$Record.live){foreach($f in 'Settings','Conditions','Triggers','Actions','Principals','RegistrationInfo','securityDescriptor'){if([string]$side.$f -cnotmatch $(if($f -ceq 'Conditions'){'^(?:[0-9A-F]{64})?$'}else{'^[0-9A-F]{64}$'})){return $false}}};$true}
function Ledger-Hash($Case){(Get-FileHash -LiteralPath $Case.context.ledgerPath -Algorithm SHA256).Hash}
try{
    if(Test-Path -LiteralPath $OutDir){throw 'Existing proof output'}
    New-ProtectedDirectory $OutDir
    Line ('MODE '+$(if($fixed){'installer-step update present'}else{'no installer-step update (unfixed)'}))
    $case=New-Case 'sync'
    Check (@((Read-HandoffLedger $case.context).entries).Count -eq 2) 'producer recorded the governor and timer tasks in the ledger'
    if(-not$fixed){
        $out=Get-StepDirectory $case 'upgrade'
        Invoke-FakeSetup $case $out 'sync'
        $before=[xml](Get-OwnedTaskReceipt $case.governor $case.taskPath).xml
        Line ('LINE re-registered governor clock trigger start '+@($before.Task.Triggers.TimeTrigger.StartBoundary)[0])
        try{$null=Read-HandoffLedger $case.context -Prune;Check $true 'report after the upgrade re-registration'}catch{Line ('LINE '+$_.Exception.Message);Check $false 'report after the upgrade re-registration'}
    }else{
        Step $case 'upgrade' 'sync'
        $ledger=Read-HandoffLedger $case.context -Prune
        Check ((Test-HandoffTask $ledger $case.governor $case.taskPath) -and (Test-HandoffTask $ledger $case.timer $case.taskPath)) 'report after the upgrade re-registration accepts both re-recorded tasks'
        foreach($entry in @($ledger.entries)){Line ('LINE re-recorded '+$entry.resource.name+' source step='+$entry.source.step+' window='+$entry.source.fromUtc+'..'+$entry.source.toUtc)}
        $file=Get-Records (Join-Path $case.case 'step-upgrade\handoff-rerecord.json')
        $gov=@($file.records|Where-Object {$_.task -ceq ($case.taskPath+$case.governor)});$tim=@($file.records|Where-Object {$_.task -ceq ($case.taskPath+$case.timer)})
        Check ($file.records.Count -eq 2 -and $gov.Count -eq 1 -and $tim.Count -eq 1 -and @($file.records|Where-Object {$_.step -cne 'upgrade' -or -not(Test-RecordHashes $_)}).Count -eq 0 -and $gov[0].recorded.Actions -cne $gov[0].live.Actions -and $tim[0].recorded.Actions -cne $tim[0].live.Actions) 'the upgrade step writes handoff-rerecord.json with the recorded and live section and security descriptor hashes of both re-recorded tasks'
        Check $file.hashesOnly 'handoff-rerecord.json holds hashes only, no SDDL, user id or machine name'
        Step $case 'install-modes-hooks' 'sync'
        $ledger=Read-HandoffLedger $case.context -Prune
        Check ((@($ledger.entries|Where-Object {$_.resource.name -ceq $case.governor -and $_.source.step -ceq 'install-modes-hooks'}).Count -eq 1) -and (Test-HandoffTask $ledger $case.timer $case.taskPath)) 'a second installer step re-records the changed governor, keeps the unchanged timer, and the report passes'
        Register-ProofGovernor $case.taskPath (Join-Path $case.case 'Elsewhere Suite') $case.policy
        Refuses {Read-HandoffLedger $case.context -Prune} 'a change made after the update still throws in the report' ('Handoff live task '+$case.taskPath+$case.governor+' changed: XML sha256 ')
        foreach($fault in @(@{mode='principal';expect='refused: principal';name='a principal change across the installer step is refused'},@{mode='sddl';expect='refused: security descriptor sha256 ';name='a security descriptor change across the installer step is refused'},@{mode='outside';expect='refused: action is outside the installed app';name='an action outside the installed app is refused'})){
            $c=New-Case $fault.mode;$hash=Ledger-Hash $c
            Refuses {Step $c 'upgrade' $fault.mode} $fault.name $fault.expect
            Check ((Ledger-Hash $c) -ceq $hash) ($fault.mode+' refusal leaves the ledger unchanged')
            $path=Join-Path $c.case 'step-upgrade\handoff-rerecord.json'
            if(Test-Path -LiteralPath $path){$file=Get-Records $path;$gov=@($file.records|Where-Object {$_.task -ceq ($c.taskPath+$c.governor)});Check ($gov.Count -eq 1 -and (Test-RecordHashes $gov[0]) -and $file.hashesOnly) ($fault.mode+' refusal still wrote handoff-rerecord.json with the refused task first')}else{Check $false ($fault.mode+' refusal still wrote handoff-rerecord.json (missing)')}
        }
        $c=New-Case 'late';$hash=Ledger-Hash $c
        Refuses {Step $c 'upgrade' 'sync' {Start-Sleep -Seconds 3;Register-ProofGovernor $c.taskPath $c.app $c.policy}} 'a change made after the installer exits, before the re-record, is refused' 'refused: trigger start boundary is not between the installer start and its Resume sync line'
        Check ((Ledger-Hash $c) -ceq $hash) 'late change refusal leaves the ledger unchanged'
        $c=New-Case 'failed';$hash=Ledger-Hash $c
        Step $c 'upgrade' 'sync' {$p=Join-Path $c.case 'step-upgrade\setup-temp-acl.json';$j=Get-Content -LiteralPath $p -Raw|ConvertFrom-Json;$j.exit=1;$j|ConvertTo-Json|Set-Content -LiteralPath $p}
        Check ((Ledger-Hash $c) -ceq $hash) 'a failed installer run re-records nothing'
        Refuses {Read-HandoffLedger $c.context -Prune} 'the report after a failed installer run still throws' ('Handoff live task '+$c.taskPath+$c.governor+' changed: XML sha256 ')
        $c=New-Case 'before'
        Register-ProofGovernor $c.taskPath $c.app $c.policy
        Refuses {Step $c 'upgrade' 'sync'} 'a change made before the installer step throws before the installer runs' ('Handoff live task '+$c.taskPath+$c.governor+' changed: XML sha256 ')
        Check (-not(Test-Path -LiteralPath (Join-Path $c.case 'step-upgrade\setup.log'))) 'the installer did not run after the pre-step refusal'
    }
}catch{$failures++;Line ('FAIL '+($_|Out-String).Trim());Line ('STACK '+$_.ScriptStackTrace)}
finally{
    $root=Get-OwnedTaskFolder '\'
    foreach($folder in $folders){try{$f=$root.GetFolder($folder);foreach($t in @($f.GetTasks(1))){$f.DeleteTask($t.Name,0)};$root.DeleteFolder($folder,0);Line ('CLEANUP removed task folder \'+$folder+'\')}catch{$failures++;Line ('FAIL cleanup '+$folder+': '+$_.Exception.Message)}}
    Line ('RESULT failures='+$failures)
}
if($failures){exit 1}
