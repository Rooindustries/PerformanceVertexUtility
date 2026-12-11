param([string]$OutDir=(Join-Path $PWD 'artifacts\handoff-process-proof'))
$ErrorActionPreference='Stop'
$Source=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $Source 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
. (Join-Path $Source 'tools\validation\LoadTimes\LoadTimesHandoff.Common.ps1')
. (Join-Path $PSScriptRoot 'HandoffProofTasks.ps1')
. (Join-Path $PSScriptRoot 'ProofGovernor.ps1')
function Get-OwnedTaskFolder([string]$Path){$service=New-Object -ComObject Schedule.Service;$service.Connect();$service.GetFolder($(if($Path -ceq '\'){$Path}else{$Path.TrimEnd('\')}))}
$report=[Management.Automation.Language.Parser]::ParseFile((Join-Path $Source 'tools\validation\LoadTimes\Invoke-LoadTimes.ps1'),[ref]$null,[ref]$null).Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -ceq 'Report-UnownedLoadTimesResources'},$true)
. ([scriptblock]::Create($report.Extent.Text))
$fixed=$null -ne [RooIndustriesValidationOwnership.Native].GetMethod('Arguments')
$failures=0;$folders=[Collections.Generic.List[string]]::new();$sessionTasksBefore=@()
function Line([string]$Text){Write-Host $Text;Add-Content -LiteralPath (Join-Path $OutDir 'proof.log') -Value $Text}
function Check([bool]$Ok,[string]$Name){if($Ok){Line ('PASS '+$Name)}else{$script:failures++;Line ('FAIL '+$Name)}}
function New-ProtectedDirectory([string]$Path) {
    [IO.Directory]::CreateDirectory($Path)|Out-Null
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach($sid in 'S-1-5-32-544','S-1-5-18'){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Find-Governor($Case){@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'"|Where-Object {$_.ExecutablePath -and $_.ExecutablePath.StartsWith($Case.app+'\',[StringComparison]::OrdinalIgnoreCase)})}
function New-Case([string]$Name) {
    $case=Join-Path $OutDir $Name;New-ProtectedDirectory $case
    $epoch=Join-Path $case 'epoch-installed';$scenarios=Join-Path $case 'scenarios';New-ProtectedDirectory $epoch;New-ProtectedDirectory $scenarios
    $lease=Join-Path $epoch 'lease.json'
    Save-HandoffJson $lease @{label='installed';sid=$proofSid;startUtc=[DateTime]::UtcNow.ToString('o');baselineHash=('A'*64)} -Create
    $context=New-HandoffContext $scenarios $lease;Initialize-HandoffLedger $context
    $folder='RooHandoffProof-'+[Guid]::NewGuid().ToString('N');(Get-OwnedTaskFolder '\').CreateFolder($folder)|Out-Null;$script:folders.Add($folder)
    $taskPath='\'+$folder+'\'
    $app=Join-Path $case 'Roo Industries\Optimization Suite';$policy=Join-Path $case ('policy-'+[Guid]::NewGuid().ToString('N'))
    foreach($d in 'backend\bin\optimizer','backend\scripts'){[IO.Directory]::CreateDirectory((Join-Path $app $d))|Out-Null}
    Copy-Item -LiteralPath $script:fakeHost -Destination (Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe')
    Copy-Item -LiteralPath $script:fakeHost -Destination (Join-Path $app 'backend\Optimizer.Host.exe')
    Copy-Item -LiteralPath (Join-Path $Source 'backend\scripts\Start-RooIndustriesHelper.cmd') -Destination (Join-Path $app 'backend\scripts')
    [IO.Directory]::CreateDirectory($policy)|Out-Null
    Register-ProofGovernor $taskPath $app $policy
    Register-ProofTimer $taskPath (Join-Path $app 'backend\scripts\Start-RooIndustriesTimer.ps1') $policy
    $c=[pscustomobject]@{case=$case;context=$context;taskPath=$taskPath;app=$app;policy=$policy;governor=(Get-ProofGovernorName $policy);probe=(Join-Path $case 'probe')}
    [IO.Directory]::CreateDirectory($c.probe)|Out-Null
    Start-ProofGovernor $taskPath $policy
    $deadline=(Get-Date).AddSeconds(30);while(-not(Find-Governor $c).Count -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 200}
    $rows=@(Find-Governor $c);if($rows.Count -ne 1){throw ('Proof producer governor did not start: '+$rows.Count)}
    Line ('LINE producer governor command line '+$rows[0].CommandLine)
    $process=Get-Process -Id $rows[0].ProcessId;try{$identity=(New-OwnedProcess $process).Identity}finally{$process.Dispose()}
    $tasks=@((Get-OwnedTaskReceipt $c.governor $taskPath),(Get-OwnedTaskReceipt (Get-ProofTimerName) $taskPath))
    $producer=Join-Path $scenarios 'migration-before';New-ProtectedDirectory $producer
    $resources=Join-Path $case 'fixture-resources.json';@{scenario='migration-before';tasks=$tasks;processes=@($identity)}|ConvertTo-Json -Depth 12|Set-Content -LiteralPath $resources
    $fixture=Join-Path $case 'fixture-producer.ps1'
    @'
param([string]$OutDir,[string]$ResourcePath)
Copy-Item -LiteralPath $ResourcePath -Destination (Join-Path $OutDir 'persistent-resources.json')
'00:00:00Z PASS proof producer'|Set-Content (Join-Path $OutDir 'migration-before.log')
'00:00:01Z RESULT failures=0'|Add-Content (Join-Path $OutDir 'migration-before.log')
'x'|Set-Content (Join-Path $OutDir 'migration-before.done')
'@|Set-Content -LiteralPath $fixture
    $request=New-HandoffProducerRequest $context 'migration-before' $producer $fixture @{OutDir=$producer;ResourcePath=$resources} $tasks[0]
    $psi=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+(Join-Path $Source 'tools\validation\LoadTimes\Invoke-LoadTimesProducer.ps1')+'" -RequestPath "'+$request+'"'+' -Minutes 2'));$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    $wrapper=[Diagnostics.Process]::Start($psi)
    try{if(-not$wrapper.WaitForExit(180000)){throw 'Proof producer timeout'};if($wrapper.ExitCode -ne 0){throw 'Proof producer failed'}}finally{$wrapper.Dispose()}
    Add-HandoffProducer $context 'migration-before' $producer
    $c
}
function Invoke-FakeSetup($Case,[string]$Out,[string]$Mode) {
    $request=Join-Path $Out 'fake-request.json'
    @{mode=$Mode;taskPath=$Case.taskPath;app=$Case.app;policy=$Case.policy;log=(Join-Path $Out 'setup.log')}|ConvertTo-Json|Set-Content -LiteralPath $request
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+(Join-Path $PSScriptRoot 'Invoke-FakeGovernorInstaller.ps1')+'" -RequestPath "'+$request+'"') -PassThru -WindowStyle Hidden
    $null=$p.Handle;if(-not$p.WaitForExit(180000)){throw 'Fake installer timeout'}
    $clock.Stop()
    [ordered]@{installer='fake';exit=$p.ExitCode;status='done';completed=$true;process=[ordered]@{pid=$p.Id;creationTimeFileTimeUtc=$p.StartTime.ToFileTimeUtc()};elapsedMilliseconds=$clock.ElapsedMilliseconds}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $Out 'setup-temp-acl.json')
    if($p.ExitCode -ne 0){throw ('Fake installer failed with '+$p.ExitCode)}
}
function Step($Case,[string]$Step,[string]$Mode,[scriptblock]$After={}) {
    $out=Join-Path $Case.case ('step-'+$Step);New-ProtectedDirectory $out
    Invoke-HandoffInstallerStep $Case.context $Step $out $Case.app {Invoke-FakeSetup $Case $out $Mode;& $After}
}
function Report($Case) {
    $appDir=$Case.app;$Scenario='modes';$probeDirectory=$Case.probe;$ifeoProbe=Join-Path $Case.case 'no-ifeo'
    $ruleTasksBefore=@(Get-ScheduledTask -ErrorAction SilentlyContinue|Where-Object {$_.TaskPath -cne $Case.taskPath}|ForEach-Object {$_.TaskPath+$_.TaskName})
    $script:HandoffContext=$Case.context;$script:ChildCompleted=$false;$script:PersistentResources=$null
    $rows=@(Report-UnownedLoadTimesResources)
    foreach($row in $rows){Line ('LINE '+$row)}
    $rows
}
function Process-Entries($Case){@((Read-HandoffLedger $Case.context).entries|Where-Object {$_.kind -ceq 'process'})}
try{
    if(Test-Path -LiteralPath $OutDir){throw 'Existing proof output'}
    New-ProtectedDirectory $OutDir
    $script:fakeHost=Join-Path $OutDir 'fake-host.exe'
    Add-Type -TypeDefinition 'public static class RooProofHost{public static void Main(){System.Threading.Thread.Sleep(900000);}}' -OutputAssembly $script:fakeHost -OutputType ConsoleApplication
    Line ('MODE '+$(if($fixed){'installer step re-records the governor process'}else{'no governor process re-record (unfixed)'}))
    $c=New-Case 'chain'
    Check (@(Report $c).Count -eq 0) 'the producer governor process is accepted before any installer step'
    Step $c 'upgrade' 'restart'
    $rows=@(Report $c);$entries=@(Process-Entries $c)
    foreach($e in $entries){Line ('LINE process entry pid='+$e.resource.pid+' step='+$e.source.step+' window='+$e.source.fromUtc+'..'+$e.source.toUtc)}
    Check ($rows.Count -eq 0 -and $entries.Count -eq 1 -and $entries[0].source.step -ceq 'upgrade') 'the governor process the upgrade step restarted under an unchanged task is accepted'
    Step $c 'install-modes-hooks' 'sync'
    $rows=@(Report $c);$entries=@(Process-Entries $c)
    foreach($e in $entries){Line ('LINE process entry pid='+$e.resource.pid+' step='+$e.source.step+' window='+$e.source.fromUtc+'..'+$e.source.toUtc)}
    Check ($rows.Count -eq 0 -and $entries.Count -eq 1 -and $entries[0].source.step -ceq 'install-modes-hooks') 'the governor process a second installer step started with its re-registered task is accepted'
    Stop-ProofGovernors $c.app
    foreach($fault in @(
        @{mode='late';after={Start-Sleep -Seconds 2;Start-ProofGovernor $c.taskPath $c.policy};image='backend\bin\optimizer\Optimizer.Host.exe';text='worker-request.json';name='a governor process started after the installer exits is still reported'},
        @{mode='cmdline';after={};image='backend\bin\optimizer\Optimizer.Host.exe';text='other-request.json';name='a governor process with a different command line is still reported'},
        @{mode='image';after={};image='backend\Optimizer.Host.exe';text='worker-request.json';name='a governor process with a different image is still reported'})){
        $c=New-Case $fault.mode
        Step $c 'upgrade' $fault.mode $fault.after
        Start-Sleep -Milliseconds 500
        $rows=@(Report $c)
        $want='*retained installed process * '+$fault.image+' started * command line *'+$fault.text+'* without a matching completed-child receipt'
        Check ($rows.Count -eq 1 -and $rows[0] -clike $want -and @(Process-Entries $c).Count -eq 0) $fault.name
        Stop-ProofGovernors $c.app
    }
}catch{$failures++;Line ('FAIL '+($_|Out-String).Trim());Line ('STACK '+$_.ScriptStackTrace)}
finally{
    foreach($p in @(Get-Process -ErrorAction SilentlyContinue|Where-Object {$_.Path -and $_.Path.StartsWith($OutDir+'\',[StringComparison]::OrdinalIgnoreCase)})){$p.Kill();$p.WaitForExit(10000)|Out-Null;Line ('CLEANUP stopped proof process '+$p.Id)}
    $root=Get-OwnedTaskFolder '\'
    foreach($folder in $folders){try{$f=$root.GetFolder($folder);foreach($t in @($f.GetTasks(1))){$f.DeleteTask($t.Name,0)};$root.DeleteFolder($folder,0);Line ('CLEANUP removed task folder \'+$folder)}catch{$failures++;Line ('FAIL cleanup '+$folder+': '+$_.Exception.Message)}}
    Line ('RESULT failures='+$failures)
}
if($failures){exit 1}
