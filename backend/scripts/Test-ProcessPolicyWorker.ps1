param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[string]$EvidencePath='')
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
. (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\RegistryRedirect.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$machineKeys=Get-RooIndustriesMachineKeySnapshot
$workerRedirect=$null
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-policy-worker-'+[Guid]::NewGuid().ToString('N'))
$hostDirectory=Join-Path $root 'host'
$probeDirectory=Join-Path $root 'probe'
$policyParent=Join-Path $root 'rules parent'
$policyRoot=Join-Path $policyParent 'process-rules'
$limitedOutput=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-limited-'+[Guid]::NewGuid().ToString('N')+'.json')
$probes=New-Object System.Collections.Generic.List[Diagnostics.Process]
$taskName=$null;$moved=$null;$sessionActive=$false;$sessionRoot=$null;$watchOutput=$null;$watchReady=$null;$decoy=$null
$resilienceRuleId=$null
$limitedLaunches=New-Object System.Collections.Generic.List[object]
$cleanupProblems=New-Object System.Collections.Generic.List[string]
$createdGovernorRoots=@()
$legacyRoot=Join-Path $root 'legacy rules\process-rules'
$evidence=[ordered]@{startedAtUtc=[DateTime]::UtcNow.ToString('o');machine=$env:COMPUTERNAME;checks=New-Object System.Collections.Generic.List[object];measurements=[ordered]@{}}
function Assert([bool]$Condition,[string]$Message){
    $evidence.checks.Add([pscustomobject]@{passed=$Condition;check=$Message;atUtc=[DateTime]::UtcNow.ToString('o')})
    if(-not $Condition){throw ('FAIL '+$Message)}
    Write-Output ('PASS '+$Message)
}
function Note([string]$Name,$Value){$evidence.measurements[$Name]=$Value;Write-Output ('MEASURE '+$Name+' = '+($Value|ConvertTo-Json -Compress -Depth 6))}
function Worker([string]$WorkerAction,[string]$Folder=$policyRoot){
    $text=@(& (Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1') -Action $WorkerAction -PolicyRoot $Folder -DotNetPath $DotNetPath -HostDirectory $hostDirectory -ConfirmApply) -join "`n"
    $result=$text|ConvertFrom-Json
    if($result.status -ne 'completed'){throw ('Governor '+$WorkerAction+' failed: '+(@($result.errors|ForEach-Object {$_.message}) -join '; '))}
    return $result.data
}
$OutputEncoding=[Text.UTF8Encoding]::new($false)
function Core([string]$CoreAction,[hashtable]$Values=@{},[string]$Folder=$policyRoot){
    $request=@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$Folder;confirm=$true}
    foreach($key in $Values.Keys){$request[$key]=$Values[$key]}
    $result=(@(($request|ConvertTo-Json -Depth 32 -Compress)|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') $CoreAction '-') -join "`n")|ConvertFrom-Json
    if($LASTEXITCODE -ne 0 -or $result.status -ne 'completed'){throw $result.error.message}
    return $result.data
}
function Get-GovernorChecks([Diagnostics.Process]$Process){
    $log=Join-Path $policyRoot 'logs\governor.log'
    $created=$Process.StartTime.ToFileTimeUtc()
    $lines=if(Test-Path -LiteralPath $log){Get-Content -LiteralPath $log}else{@()}
    $records=@($lines|ForEach-Object {if($_ -match '^\S+ Checked a matching process: (\{.*\})$'){$Matches[1]|ConvertFrom-Json}})
    return @($records|Where-Object {$_.processId -eq $Process.Id -and [int64]$_.created -eq $created}|Sort-Object {[int64]$_.check})
}
function Get-NewProcessCheck([Diagnostics.Process]$Process){
    $records=@(Get-GovernorChecks $Process)
    $fields=@('cpuPriority','affinity','cpuSets','ioPriority','gpuPriority','memoryPriority','executionQoS','priorityBoost')
    $done=@();$finish=$null
    foreach($record in $records){
        $done+=@($record.applied)
        if(-not $finish -and @($fields|Where-Object {$done -notcontains $_}).Count -eq 0){$finish=$record}
    }
    if(-not $finish){return [ordered]@{complete=$false;records=$records}}
    $first=$records[0]
    $inFirst=[int64]$first.check -eq [int64]$first.firstCheck -and [int64]$first.beforeFirstCheckStarted -lt [int64]$first.created
    $next=@($records|Where-Object {[int64]$_.check -eq [int64]$first.check+1})
    $gpuNext=$first.refused.gpuPriority.attempt -eq 1 -and $next.Count -eq 1 -and @($next[0].applied) -contains 'gpuPriority'
    return [ordered]@{complete=$true;records=$records
        sevenInFirstCheck=($inFirst -and @($first.applied|Where-Object {$_ -ne 'gpuPriority'}).Count -eq 7)
        gpuOnTime=($inFirst -and (@($first.applied) -contains 'gpuPriority' -or $gpuNext))
        processorSeconds=[double]$finish.processorSeconds}
}
function Stop-Fixture($Process){foreach($problem in @(Stop-RooIndustriesTestProcess $Process)){throw $problem}}
function Start-Limited([string]$Script){return (Start-RooIndustriesLimited $root $Script $limitedLaunches)}
function Start-Probe([string]$Name='RooIndustriesGovernorProbe.exe') {
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $probeDirectory $Name),'3600')
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $process=[Diagnostics.Process]::Start($info)
    $probes.Add($process)
    return $process
}
function Wait-Until([scriptblock]$Condition,[double]$Seconds,[int]$PollMilliseconds=50){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true){
        $met=$false;try {$met=[bool](& $Condition)} catch {}
        if($met){break}
        if($clock.Elapsed.TotalSeconds -ge $Seconds){return $null}
        Start-Sleep -Milliseconds $PollMilliseconds
    }
    return $clock.Elapsed.TotalSeconds
}
function Start-WorkerProcess([string]$Arguments,$Request,$StartupFailures=$null,$RefusalBoundary=$null){
    $start=[Diagnostics.ProcessStartInfo]::new($DotNetPath)
    $start.Arguments=$Arguments;$start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $start.RedirectStandardInput=($null -ne $Request)
    if($StartupFailures){$start.EnvironmentVariables['ROO_INDUSTRIES_TEST_STARTUP_SAVE_FAILURES']=$StartupFailures}
    if($RefusalBoundary){$start.EnvironmentVariables['ROO_INDUSTRIES_TEST_POLICY_REFUSAL_BOUNDARY']=$RefusalBoundary}
    $process=[Diagnostics.Process]::Start($start)
    if($null -eq $process){throw 'The policy worker process did not start.'}
    $probes.Add($process)
    $output=$process.StandardOutput.ReadToEndAsync()
    $stderr=$process.StandardError.ReadToEndAsync()
    if($null -ne $Request){$bytes=[Text.UTF8Encoding]::new($false).GetBytes($Request+[Environment]::NewLine);$process.StandardInput.BaseStream.Write($bytes,0,$bytes.Length);$process.StandardInput.Close()}
    return [pscustomobject]@{Process=$process;Output=$output;Stderr=$stderr}
}
function Complete-WorkerProcess($Run,[int]$Seconds){
    if(-not $Run.Process.WaitForExit($Seconds*1000)){
        Reap-WorkerProcess $Run
        throw ('The policy worker process did not exit within '+$Seconds+' seconds.')
    }
    if(-not $Run.Output.Wait(5000) -or -not $Run.Stderr.Wait(5000)){
        throw 'The policy worker output pipes did not close after exit.'
    }
    return [pscustomobject]@{exit=$Run.Process.ExitCode;text=$Run.Output.Result;error=$Run.Stderr.Result}
}
function Reap-WorkerProcess($Run){
    if(-not $Run.Process.HasExited){
        try {$Run.Process.Kill()} catch [InvalidOperationException] {}
        if(-not $Run.Process.WaitForExit(10000)){throw 'The policy worker child did not exit after termination.'}
    }
}
function Get-CpuSample([Diagnostics.Process]$Governor){
    $Governor.Refresh();$idle=[long]0;$kernel=[long]0;$user=[long]0
    if(-not [RooIndustriesGovernorOracle]::GetSystemTimes([ref]$idle,[ref]$kernel,[ref]$user)){throw [ComponentModel.Win32Exception]::new()}
    $threads=@{};foreach($thread in $Governor.Threads){try {$threads[$thread.Id]=@($thread.StartTime.Ticks,$thread.TotalProcessorTime.Ticks)} catch [ComponentModel.Win32Exception],[InvalidOperationException] {continue}}
    $processes=@{};foreach($process in [Diagnostics.Process]::GetProcesses()){try {$processes[$process.Id]=@($process.StartTime.Ticks,$process.TotalProcessorTime.Ticks,$process.ProcessName)} catch [ComponentModel.Win32Exception],[InvalidOperationException] {continue} finally {$process.Dispose()}}
    return @{Idle=$idle;Total=$kernel+$user;Threads=$threads;Processes=$processes}
}
function Get-CpuUsed($Start,$End,$Id){$was=$Start[$Id];return ($End[$Id][1]-$(if($was -and $was[0] -eq $End[$Id][0]){$was[1]}else{0}))/1e7}
function Format-CpuWindow($Start,[Diagnostics.Process]$Governor){
    if($Start -is [Management.Automation.ErrorRecord]){throw $Start}
    $end=Get-CpuSample $Governor;$total=$end.Total-$Start.Total
    $threads=@($end.Threads.Keys | ForEach-Object {[pscustomobject]@{Id=$_;Used=Get-CpuUsed $Start.Threads $end.Threads $_}} | Sort-Object Used -Descending | ForEach-Object {''+$_.Id+'='+[Math]::Round($_.Used,2)})
    $others=@($end.Processes.Keys | Where-Object {$_ -ne $Governor.Id} | ForEach-Object {[pscustomobject]@{Name=$end.Processes[$_][2];Id=$_;Used=Get-CpuUsed $Start.Processes $end.Processes $_}} | Sort-Object Used -Descending | Select-Object -First 5 | ForEach-Object {$_.Name+' '+$_.Id+' '+[Math]::Round($_.Used,2)})
    return ' Governor threads (id=s): '+($threads -join ', ')+'; governor age '+[Math]::Round(((Get-Date)-$Governor.StartTime).TotalSeconds,1)+' s; host CPU busy '+[Math]::Round(100*($total-($end.Idle-$Start.Idle))/[Math]::Max($total,1),1)+' %; top other processes (name pid s): '+($others -join ', ')+'.'
}
function Wait-Governor([string]$Missed,[scriptblock]$Condition,[Diagnostics.Process]$Governor){
    $Governor.Refresh();$start=$Governor.TotalProcessorTime;$clock=[Diagnostics.Stopwatch]::StartNew()
    $sample=try {Get-CpuSample $Governor} catch {$_}
    while($true){
        $met=$false;try {$met=[bool](& $Condition)} catch {}
        $Governor.Refresh();$used=($Governor.TotalProcessorTime-$start).TotalSeconds;$wall=$clock.Elapsed.TotalSeconds
        $limit=if($used -ge 1){'its 1 s governor processor-time budget'}elseif($wall -ge 30){'its 30 s wall-clock cap'}
        if($limit){
            $detail=if($used -ge 1){try {Format-CpuWindow $sample $Governor} catch {' CPU diagnostics failed: '+$_.Exception.Message}}
            throw ($Missed+' after '+[Math]::Round($wall,1)+' s of wall clock and '+[Math]::Round($used,2)+' s of governor processor time, past '+$limit+'.'+$detail)
        }
        if($met){return $wall}
        Start-Sleep -Milliseconds 50
    }
}
function Get-WorkerFields([Diagnostics.Process[]]$Targets,[string]$Folder,[DateTime]$Since){
    $ids=@($Targets|ForEach-Object {$_.Id})
    foreach($instance in @((Core 'policy-status' @{} $Folder).state.instances|Where-Object {$ids -contains $_.process.processId -and $_.status -notin @('restored','expired')})){
        try {$journal=(Read-RooIndustriesOperationJson $instance.journalPath).data} catch {$journal=$null}
        $at=if($journal){([DateTime]$journal.updatedAtUtc).ToUniversalTime()}
        $status=$instance.status+'/'+$(if($journal){$journal.status+'/'+(@($journal.changes|ForEach-Object {$_.status}) -join '+')}else{'no journal'})
        [pscustomobject]@{field=''+$instance.process.processId+' '+$instance.field;process=$instance.process.processId;status=$status;done=($null -ne $journal -and $journal.status -eq 'applied' -and $at -ge $Since);at=$at;previewAt=[IO.File]::GetLastWriteTimeUtc($instance.previewPath)}
    }
}
function Get-FieldSeconds($Fields,[DateTime]$Since){
    $seconds=[ordered]@{}
    foreach($process in @($Fields|Group-Object process)){
        $writes=@($Since)+@($process.Group|ForEach-Object {$_.previewAt})+@($process.Group|Where-Object {$_.done}|ForEach-Object {$_.at})
        foreach($field in @($process.Group|Where-Object {$_.done}|Sort-Object at)){
            $from=@($writes|Where-Object {$_ -lt $field.at}|Sort-Object)[-1]
            $seconds[$field.field]=[Math]::Round(($field.at-$from).TotalSeconds,3)
        }
    }
    return $seconds
}
function Wait-Worker([string]$Name,[scriptblock]$Condition,[Diagnostics.Process]$Worker,[Diagnostics.Process[]]$Targets,[string]$Folder=$policyRoot){
    $script:workerProgress='';$started=$Worker.StartTime.ToUniversalTime();$clock=[Diagnostics.Stopwatch]::StartNew();$fields=@();$unread=$null;$seen=$null;$moved=0.0
    while($true){
        try {$met=[bool](& $Condition)} catch {$met=$false}
        if($met){
            $elapsed=$clock.Elapsed.TotalSeconds
            $final=try {@(Get-WorkerFields $Targets $Folder $started)} catch {$fields}
            Note $Name (Get-FieldSeconds $final $started)|Out-Host
            return $elapsed
        }
        try {$fields=@(Get-WorkerFields $Targets $Folder $started);$unread=$null} catch {$unread=$_.Exception.Message}
        $now=@($fields|ForEach-Object {$_.field+':'+$_.status}) -join ','
        if($now -cne $seen){$seen=$now;$moved=$clock.Elapsed.TotalSeconds}
        $quiet=$clock.Elapsed.TotalSeconds-$moved
        if($Worker.HasExited -or $quiet -ge 120){
            $done=@($fields|Where-Object {$_.done}|Sort-Object at);$on=@($fields|Where-Object {-not $_.done})|Select-Object -First 1
            $last=if($done){$done[-1].at}else{$started};$took=Get-FieldSeconds $fields $started
            Note $Name $took|Out-Host
            $why=if($Worker.HasExited){'the worker exited'+$(try {' with code '+$Worker.ExitCode} catch {''})}else{'the worker made no progress for '+[Math]::Round($quiet)+' s'}
            $script:workerProgress=$why+' after '+[Math]::Round($clock.Elapsed.TotalSeconds,1)+' s; last finished: '+$(if($done){$done[-1].field}else{'none'})+'; on: '+$(if($on){$on.field+' ('+$on.status+', '+[Math]::Round(([DateTime]::UtcNow-$last).TotalSeconds,1)+' s so far)'}else{'none'})+'; each took: '+$(if($took.Count){@($took.Keys|ForEach-Object {$_+' '+$took[$_]+' s'}) -join ', '}else{'none'})+'; records: '+(@($fields|ForEach-Object {$_.field+'='+$_.status}) -join ', ')+$(if($unread){'; last status read failed: '+$unread})
            return $null
        }
        Start-Sleep -Milliseconds 250
    }
}
function Test-Closed([string]$Path){
    try {[IO.File]::Open($Path,'Open','Read','None').Dispose();return $true} catch {return $false}
}
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesGovernorOracle {
    [StructLayout(LayoutKind.Sequential)] struct Throttling { public uint Version, ControlMask, StateMask; }
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessInformation(IntPtr process, int kind, out uint value, uint size);
    [DllImport("kernel32.dll", SetLastError=true, EntryPoint="GetProcessInformation")] static extern bool GetThrottling(IntPtr process, int kind, ref Throttling value, uint size);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetProcessInformation(IntPtr process, int kind, ref uint value, uint size);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessPriorityBoost(IntPtr process, out bool disabled);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessDefaultCpuSets(IntPtr process, uint[] ids, uint count, out uint required);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process, int kind, out int value, int size, IntPtr length);
    [DllImport("gdi32.dll")] static extern int D3DKMTGetProcessSchedulingPriorityClass(IntPtr process, out int value);
    public static uint Memory(IntPtr p) { uint v; if(!GetProcessInformation(p,0,out v,4)) throw new System.ComponentModel.Win32Exception(); return v; }
    public static void SetMemory(IntPtr p, uint v) { if(!SetProcessInformation(p,0,ref v,4)) throw new System.ComponentModel.Win32Exception(); }
    public static string Qos(IntPtr p) { var t=new Throttling{Version=1}; if(!GetThrottling(p,4,ref t,12)) throw new System.ComponentModel.Win32Exception(); return (t.ControlMask&1)==0?"systemManaged":(t.StateMask&1)!=0?"eco":"high"; }
    public static bool BoostDisabled(IntPtr p) { bool d; if(!GetProcessPriorityBoost(p,out d)) throw new System.ComponentModel.Win32Exception(); return d; }
    public static string CpuSets(IntPtr p) { uint n; GetProcessDefaultCpuSets(p,null,0,out n); var ids=new uint[n]; if(n>0 && !GetProcessDefaultCpuSets(p,ids,n,out n)) throw new System.ComponentModel.Win32Exception(); return string.Join(",",ids); }
    public static int Io(IntPtr p) { int v; int s=NtQueryInformationProcess(p,33,out v,4,IntPtr.Zero); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); return v; }
    public static int Gpu(IntPtr p) { int v; int s=D3DKMTGetProcessSchedulingPriorityClass(p,out v); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); return v; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Startup { public int cb; public string reserved, desktop, title; public int x, y, w, h, cx, cy, fill, flags; public short show, reserved2; public IntPtr reserved3, input, output, error; }
    [StructLayout(LayoutKind.Sequential)] struct Started { public IntPtr process, thread; public int id, threadId; }
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool CreateProcess(string app, string line, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref Startup si, out Started pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    public static int StartSuspended(string path) { var si=new Startup{cb=Marshal.SizeOf(typeof(Startup))}; Started pi; if(!CreateProcess(path,null,IntPtr.Zero,IntPtr.Zero,false,0x08000004,IntPtr.Zero,null,ref si,out pi)) throw new System.ComponentModel.Win32Exception(); CloseHandle(pi.thread); CloseHandle(pi.process); return pi.id; }
}
'@
function Read-Controls([Diagnostics.Process]$Process){
    $Process.Refresh()
    return [ordered]@{cpuPriority=[string]$Process.PriorityClass;affinity=('0x{0:X}' -f [int64]$Process.ProcessorAffinity);cpuSets=[RooIndustriesGovernorOracle]::CpuSets($Process.Handle)
        ioPriority=[RooIndustriesGovernorOracle]::Io($Process.Handle);gpuPriority=[RooIndustriesGovernorOracle]::Gpu($Process.Handle);memoryPriority=[RooIndustriesGovernorOracle]::Memory($Process.Handle)
        executionQoS=[RooIndustriesGovernorOracle]::Qos($Process.Handle);priorityBoostDisabled=[RooIndustriesGovernorOracle]::BoostDisabled($Process.Handle)}
}
function Same($Left,$Right){return (($Left|ConvertTo-Json -Compress) -eq ($Right|ConvertTo-Json -Compress))}
function Get-WorkerIdentity{$status=Core 'policy-status';if($status.hostRunning -eq $true){return $status.state.host};return $null}
function Invoke-Limited([string]$Script){
    Remove-Item -LiteralPath $limitedOutput -Force -ErrorAction SilentlyContinue
    $launch=Start-Limited $Script
    try {
        if($null -eq (Wait-Until {Test-Closed $limitedOutput} 60)){throw ('The non-elevated probe did not report: '+(Get-RooIndustriesLimitedSaid $launch))}
        return (Get-Content -LiteralPath $limitedOutput -Raw -Encoding UTF8|ConvertFrom-Json)
    } finally {Remove-Item -LiteralPath $limitedOutput -Force -ErrorAction SilentlyContinue}
}

try {
    $createdGovernorRoots = @(Get-RooIndustriesGovernorRootsCreatedLevels)
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -p:GovernorTestHooks=true -o $hostDirectory | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Policy host publish failed.'}
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj') -c Release -r win-x64 --self-contained true -p:GovernorTestHooks=true -o (Join-Path $hostDirectory 'session') | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Session host publish failed.'}
    $workerRedirect=New-RooIndustriesRegistryRedirect 'Worker'
    foreach($folder in @($hostDirectory,(Join-Path $hostDirectory 'session'))){Add-RooIndustriesRegistryRedirectFile $workerRedirect $folder}
    [IO.Directory]::CreateDirectory($probeDirectory)|Out-Null
    Add-Type -TypeDefinition 'public static class RooIndustriesGovernorProbe { public static void Main(string[] args) { System.Threading.Thread.Sleep(System.TimeSpan.FromSeconds(args.Length > 0 ? int.Parse(args[0]) : 600)); } }' -OutputAssembly (Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe') -OutputType ConsoleApplication
    Assert (@(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue).Count -eq 0) 'The desktop app is not running during governor validation'

    $first=Start-Probe
    if($null -eq (Wait-Until {$null -ne (Read-Controls $first)} 15)){throw 'The probe did not become readable.'}
    $original=Read-Controls $first
    $snapshot=Core 'process-status' @{processId=$first.Id}
    $closed=Start-Probe
    $closedId=$closed.Id
    Stop-Fixture $closed;$closed.Dispose();$null=$probes.Remove($closed)
    $closedMessage=$null
    try {Core 'process-status' @{processId=$closedId}|Out-Null} catch {$closedMessage=$_.Exception.Message}
    Assert ($closedMessage -eq 'The target process has exited.') 'Reading an app that has closed reports that it exited instead of a raw Windows error'
    $topology=@($snapshot.topology|Sort-Object group,index)
    $sha=[Security.Cryptography.SHA256]::Create()
    try {$topologyHash=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((($topology|ForEach-Object {''+$_.group+':'+$_.index+':'+$_.core+':'+$_.cache+':'+$_.numa+':'+$_.efficiency}) -join ';'))))).Replace('-','')}
    finally {$sha.Dispose()}
    $cpu=@($topology|Where-Object {$_.available -and $_.group -eq 0})[1]
    $affinity='0x{0:X}' -f ([int64]1 -shl [int]$cpu.index)
    $gpu=if($original.gpuPriority -eq 1){2}else{1}
        $cpuClass=if($original.cpuPriority -eq 'AboveNormal'){'High'}else{'AboveNormal'}
        $io=if($original.ioPriority -eq 2){1}else{2}
        $memory=if($original.memoryPriority -eq 3){4}else{3}
    $wanted=[ordered]@{cpuPriority=$cpuClass;affinity=$affinity;cpuSets=[string]$cpu.id;ioPriority=$io;gpuPriority=$gpu;memoryPriority=$memory;executionQoS='eco';priorityBoostDisabled=$true}
    Note 'originalControls' $original
    Note 'requestedControls' $wanted
    Assert (-not (Same $original $wanted) -and  $original.executionQoS -ne 'eco' -and -not $original.priorityBoostDisabled -and $original.affinity -ne $affinity -and $original.cpuSets -eq '') 'Every requested control differs from the fresh process default'
    $rule=@{schemaVersion=1;ruleId=[Guid]::NewGuid().ToString('N');owner=(Get-RooIndustriesOperationOwner);name='Disposable governor validation';enabled=$true
        matchMode='path';executablePath=$first.MainModule.FileName;executableHash=$null;affinityTopologyHash=$topologyHash
        controls=@{cpuPriority=$cpuClass;affinity=@{group=0;mask=$affinity};ioPriority=$io;gpuPriority=$gpu;memoryPriority=$memory;executionQoS=@{controlMask=1;stateMask=1};priorityBoost=$false}
        cpuSelection=@{kind='logical';topologyHash=$topologyHash;processors=@(@{group=0;index=[int]$cpu.index});oneThreadPerCore=$false}}

    # (a) saving the first rule starts the governor and a new matching process gets all 8 controls
    Assert (-not (Test-Path -LiteralPath $policyRoot)) 'No rules folder exists before the first rule'
    Core 'rule-save' @{rule=$rule}|Out-Null
    $synced=Worker 'Sync';$taskName=$synced.taskName
    $task=Get-ScheduledTask -TaskName $taskName
    $logon=@($task.Triggers|Where-Object {$_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger'})
    $triggerUser=[string]$logon[0].UserId
    $triggerSid=if($triggerUser -match '^S-1-'){$triggerUser}else{[Security.Principal.NTAccount]::new($triggerUser).Translate([Security.Principal.SecurityIdentifier]).Value}
    Note 'task' ([ordered]@{name=$taskName;state=[string]$task.State;runLevel=[string]$task.Principal.RunLevel;logonType=[string]$task.Principal.LogonType;multipleInstances=[string]$task.Settings.MultipleInstances;executionTimeLimit=$task.Settings.ExecutionTimeLimit;triggers=@($task.Triggers|ForEach-Object {[ordered]@{kind=$_.CimClass.CimClassName;start=$_.StartBoundary;interval=$_.Repetition.Interval;duration=$_.Repetition.Duration;user=$_.UserId}});action=($task.Actions[0].Execute+' '+$task.Actions[0].Arguments)})
    Assert ($synced.worker.hostRunning -eq $true -and $synced.registered -and $synced.enabled -and $synced.runAtLogon -and $synced.restartEveryMinute -and $synced.secured) 'Saving the first rule registers, secures and starts the governor with sign-in and one-minute restart triggers'
    Assert ($triggerSid -eq (Get-RooIndustriesOperationOwner).userSid -and [string]$task.Principal.RunLevel -eq 'Highest' -and $task.Settings.ExecutionTimeLimit -eq 'PT0S' -and [string]$task.Settings.MultipleInstances -eq 'IgnoreNew' -and $task.Settings.Priority -eq 6) 'The governor task is bound to this user, elevated, unlimited, single-instance and normal priority'
    $expected=New-RooIndustriesElevatedTaskAction $DotNetPath @((Join-Path $hostDirectory 'Optimizer.Host.dll'),'policy-run',(Join-Path $policyRoot 'worker-request.json')) $hostDirectory
    Assert ($task.Actions[0].Execute -eq $expected.Execute -and $task.Actions[0].Arguments -ceq $expected.Arguments -and $task.Actions[0].WorkingDirectory -eq $expected.WorkingDirectory) 'The governor runs without a console window and receives its host, command and protected request path through the clean launcher'
    $launcher=Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'Start-RooIndustriesHelper.cmd')
    Assert (@([regex]::Matches($launcher,'(?m)^set ([A-Za-z0-9_()]+)=\r?$')|ForEach-Object {$_.Groups[1].Value}|Where-Object {$_ -cne 'RANDOM'}).Count -eq 0) 'The clean launcher keeps no list of variable names to clear'
    $loops=@([regex]::Matches($launcher,'for %%p in \(([^)]*)\) do')|ForEach-Object {$_.Groups[1].Value})
    $wantedPrefixes=((@($script:RooIndustriesClearedPrefixes)|Sort-Object) -join ',')
    Assert ($loops.Count -ge 3 -and @($loops|Where-Object {((@($_ -split ' ')|Sort-Object) -join ',') -cne $wantedPrefixes}).Count -eq 0) 'The clean launcher lists, clears and checks every variable that starts with the .NET prefixes the helpers refuse'
    Assert (((@([regex]::Matches($launcher,'(?m)^set ([A-Za-z0-9_()]+)=0\r?$')|ForEach-Object {$_.Groups[1].Value})|Sort-Object) -join ',') -eq ((@($script:RooIndustriesPinnedVariables)|Sort-Object) -join ',')) 'The clean launcher switches .NET diagnostics off under both name prefixes'
    $worker=Get-CimInstance Win32_Process -Filter ('ProcessId='+$synced.worker.state.host.processId)
    $parent=Get-CimInstance Win32_Process -Filter ('ProcessId='+$worker.ParentProcessId)
    Note 'workerProcess' ([ordered]@{name=$worker.Name;commandLine=$worker.CommandLine;parent=$parent.Name;parentCommandLine=$parent.CommandLine;session=$worker.SessionId})
    $console=Get-CimInstance Win32_Process -Filter ('ProcessId='+$parent.ParentProcessId)
    Assert ($parent.Name -eq 'cmd.exe' -and $parent.CommandLine -like '*/d /e:on /v:off /c set *SystemRoot=*&call *Start-RooIndustriesHelper.cmd*' -and $console.Name -eq 'conhost.exe' -and $console.CommandLine -like '*--headless*') 'The running governor is started by the clean launcher inside a headless console'
    $existingSeconds=Wait-Worker 'fieldApplySecondsExisting' {Same (Read-Controls $first) $wanted} (Get-Process -Id $synced.worker.state.host.processId) $first
    Assert ($null -ne $existingSeconds) ('The governor applies all 8 controls to an already running matching process'+$(if($null -eq $existingSeconds){': '+$script:workerProgress}))
    $remaining={[Math]::Max(0.0,(10.0-$newProcessClock.Elapsed.TotalSeconds))}
    $newProcessClock=[Diagnostics.Stopwatch]::StartNew()
    $second=Start-Probe
    $ready=Wait-Until {$null -ne (Read-Controls $second)} (& $remaining)
    if($null -eq $ready){throw 'The new matching probe did not become readable.'}
    $applied=Wait-Until {Same (Read-Controls $second) $wanted} (& $remaining)
    $newSeconds=if($null -ne $applied){$newProcessClock.Elapsed.TotalSeconds}else{$null}
    if($newProcessClock.Elapsed.TotalSeconds -gt 10){throw 'The new matching probe took more than ten seconds.'}
    Note 'newProcessSecondsToAllEightControls' $newSeconds
    Assert ($null -ne $newSeconds) 'A newly started matching process receives CPU priority, affinity, CPU Sets, I/O, GPU, memory, power mode and boost controls'
    $checked=Wait-Until {($script:newCheck=Get-NewProcessCheck $second).complete} (& $remaining)
    Assert ($null -ne $checked -and $newProcessClock.Elapsed.TotalSeconds -le 10) 'New process checked within 10s'
    $governorLog=Core 'governor-log-read'
    Assert ($governorLog.leftOut -eq 0 -and @($governorLog.records).Count -gt 0) 'Every governor log line parses in full as a known record'
    Note 'newProcessCheck' $newCheck
    Assert ($newCheck.sevenInFirstCheck -eq $true) 'A new matching process gets seven controls in the first governor check that begins after it starts'
    Assert ($newCheck.gpuOnTime -eq $true) 'Its GPU priority is tried in that check and set there, or in the very next check if Windows refused it there'
    $newProcessor=$newCheck.processorSeconds
    Assert ($null -ne $newProcessor -and $newProcessor -le 1.0) ('The governor gives a new process its rules within 1 s of its own processor time ('+[Math]::Round($newProcessor,3)+' s)')
    $heldId=[RooIndustriesGovernorOracle]::StartSuspended((Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe'))
    $held=[Diagnostics.Process]::GetProcessById($heldId)
    $probes.Add($held)
    $heldTries={@(Get-GovernorChecks $held|Where-Object {$null -ne $_.refused.gpuPriority})}
    $null=Wait-Until {@(& $heldTries|Where-Object {$_.refused.gpuPriority.attempt -eq 4}).Count -gt 0} 30
    $tries=@(& $heldTries)
    $byTry=@(1..4|ForEach-Object {$n=$_;,@($tries|Where-Object {$_.refused.gpuPriority.attempt -eq $n})})
    $t=@($byTry|Where-Object {$_.Count -eq 1}|ForEach-Object {$_[0]})
    $waits=@($t|ForEach-Object {[int64]$_.refused.gpuPriority.due-[int64]$_.refused.gpuPriority.scheduled})
    $refusal={[ordered]@{try=$_.refused.gpuPriority.attempt;check=$_.check;started=$_.started;scheduled=$_.refused.gpuPriority.scheduled;due=$_.refused.gpuPriority.due}}
    Note 'alwaysRefusedGpu' @($tries|ForEach-Object $refusal)
    $fastOnce=$t.Count -eq 4 -and [int64]$t[1].check -eq [int64]$t[0].check+1
    Assert $fastOnce 'A process Windows keeps refusing GPU priority for is tried once more in the very next check'
    $early=@(0..2|Where-Object {$t.Count -eq 4 -and [int64]$t[$_+1].started -lt [int64]$t[$_].refused.gpuPriority.due})
    $short=@(1..3|Where-Object {$t.Count -eq 4 -and $waits[$_] -lt (1000 -shl $_)})
    $backoff=$t.Count -eq 4 -and $short.Count -eq 0 -and $waits[2] -gt $waits[1] -and $waits[3] -gt $waits[2] -and $early.Count -eq 0
    Assert $backoff ('After that each retry is scheduled at least 2, 4 then 8 s ahead, longer each time, and none starts before it is due ('+($waits -join ', ')+' ms)')
    $held.Kill()
    Assert (@(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue).Count -eq 0) 'Enforcement happened with the desktop app closed'

    $markers=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots',$true)
    $markerName=Get-RooIndustriesDataRootMarkerName $policyRoot
    $savedMarker=$markers.GetValue($markerName)
    $otherAccount=$null
    try {
        $random=[byte[]]::new(32);$rng=[Security.Cryptography.RandomNumberGenerator]::Create()
        try {$rng.GetBytes($random)} finally {$rng.Dispose()}
        $otherAccount=New-LocalUser -Name ('RooIndustries'+[Guid]::NewGuid().ToString('N').Substring(0,7)) -Password (ConvertTo-SecureString ('Pv!2'+[Convert]::ToBase64String($random)) -AsPlainText -Force)
        [Array]::Clear($random,0,$random.Length)
        Add-Type -TypeDefinition 'using System;using System.ComponentModel;using System.Runtime.InteropServices;using System.Security.Principal;using Microsoft.Win32.SafeHandles;public static class RooIndustriesLinkOwner{[DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern SafeFileHandle CreateFileW(string name,uint access,int share,IntPtr security,int mode,int flags,IntPtr template);[DllImport("advapi32.dll")]static extern int GetSecurityInfo(SafeHandle handle,int type,int information,out IntPtr owner,IntPtr group,IntPtr dacl,IntPtr sacl,out IntPtr security);[DllImport("kernel32.dll")]static extern IntPtr LocalFree(IntPtr block);public static string Of(string link){using(var handle=CreateFileW(link,0x20000,7,IntPtr.Zero,3,0x02200000,IntPtr.Zero)){if(handle.IsInvalid)throw new Win32Exception();IntPtr owner,security;int error=GetSecurityInfo(handle,1,1,out owner,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,out security);if(error!=0)throw new Win32Exception(error);try{return new SecurityIdentifier(owner).Value;}finally{LocalFree(security);}}}}'
        function Set-LinkOwner([string]$Link,[string]$Sid){$out=@(& icacls.exe $Link /setowner ('*'+$Sid) /L 2>&1);$owner=[RooIndustriesLinkOwner]::Of($Link);Assert ($LASTEXITCODE -eq 0 -and $owner -eq $Sid) ('The fixture link '+(Split-Path -Leaf $Link)+' itself is owned by '+$Sid+', read back from the link: '+$owner+', exit code '+$LASTEXITCODE)}
        function Get-TreeState{
            $state=[Collections.Hashtable]::new([StringComparer]::Ordinal)
            foreach($item in Get-ChildItem -LiteralPath $policyRoot -Recurse -Force){
                $relative=$item.FullName.Substring($policyRoot.Length).TrimStart('\')
                $state[$relative]=if($item.PSIsContainer){'dir'}else{(Get-FileHash -LiteralPath $item.FullName).Hash}
            }
            return ,$state
        }
        function Test-TreeUnchanged($Before,$After){
            $same=$true
            foreach($path in $Before.Keys){
                if(-not $After.ContainsKey($path)){Write-Warning ('Removed '+$path);$same=$false}
                elseif($Before[$path] -cne $After[$path]){Write-Warning ('Changed '+$path);$same=$false}
            }
            foreach($path in $After.Keys){
                if(-not $Before.ContainsKey($path)){Write-Warning ('Added '+$path);$same=$false}
            }
            return $same
        }
        $workerDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
        $requests=Join-Path $root 'refusal requests'
        [void](New-Item -ItemType Directory -Path $requests)
        $refusalRequest=Join-Path $requests 'worker-request.json'
        Copy-Item -LiteralPath (Join-Path $policyRoot 'worker-request.json') -Destination $refusalRequest
        $log=Join-Path $policyRoot 'logs\governor.log'
        $latin=[Text.Encoding]::GetEncoding(28591)
        foreach($case in @(@{problem='Missing';reason='has no protection record';logged=1},@{problem='NotUser';reason='must identify a Windows user';logged=1},@{problem='OtherAccount';reason='recorded for another Windows account';logged=0})){
            switch($case.problem){'Missing'{$markers.DeleteValue($markerName)}'NotUser'{$markers.SetValue($markerName,'S-1-5-32-544',[Microsoft.Win32.RegistryValueKind]::String)}'OtherAccount'{$markers.SetValue($markerName,$otherAccount.SID.Value,[Microsoft.Win32.RegistryValueKind]::String)}}
            $identity=Get-WorkerIdentity
            if($identity){$process=Get-Process -Id $identity.processId;Stop-Process -Id $identity.processId -Force;Stop-Fixture $process}
            $fresh=Start-Probe
            if($null -eq (Wait-Until {$null -ne (Read-Controls $fresh)} 15)){
                throw 'The refusal-check probe did not become readable.'
            }
            $freshBefore=Read-Controls $fresh
            $workerArguments='"'+$workerDll+'" policy-run "'+$refusalRequest+'"'
            $boundary='Local\RooIndustries.TestPolicyRefusal.'+[Guid]::NewGuid().ToString('N')
            $readyEvent=$null;$releaseEvent=$null;$held=$null
            try {
                $manual=[Threading.EventResetMode]::ManualReset
                $readyEvent=[Threading.EventWaitHandle]::new($false,$manual,$boundary+'.ready')
                $releaseEvent=[Threading.EventWaitHandle]::new($false,$manual,$boundary+'.release')
                $held=Start-WorkerProcess $workerArguments $null $null $boundary
                if(-not $readyEvent.WaitOne(15000)){throw 'The refused start never reached the fault boundary.'}
                $treeBefore=Get-TreeState;$logBefore=$latin.GetString([IO.File]::ReadAllBytes($log))
                $releaseEvent.Set()
                $heldResult=Complete-WorkerProcess $held 30
                $runs=@([pscustomobject]@{exit=$heldResult.exit;result=$heldResult.text|ConvertFrom-Json})
            } finally {
                if($releaseEvent){$releaseEvent.Set()}
                if($held){Reap-WorkerProcess $held}
                if($readyEvent){$readyEvent.Dispose()}
                if($releaseEvent){$releaseEvent.Dispose()}
            }
            $refused=Start-WorkerProcess $workerArguments $null
            try {
                $finished=Complete-WorkerProcess $refused 30
                $runs+=[pscustomobject]@{exit=$finished.exit;result=$finished.text|ConvertFrom-Json}
            }
            finally {Reap-WorkerProcess $refused}
            $timedRequest=@{
                schemaVersion=1;repoRoot=$repoRoot;policyRoot=$policyRoot
                confirm=$true;durationSeconds=1}|ConvertTo-Json -Compress
            $timed=Start-WorkerProcess ('"'+$workerDll+'" policy-run -') $timedRequest
            try {
                $finished=Complete-WorkerProcess $timed 30
                $runs+=[pscustomobject]@{exit=$finished.exit;result=$finished.text|ConvertFrom-Json}
            }
            finally {Reap-WorkerProcess $timed}
            $treeAfter=Get-TreeState;$logAfter=$latin.GetString([IO.File]::ReadAllBytes($log))
            $loggedOnce=$logAfter.StartsWith($logBefore,[StringComparison]::Ordinal) -and $logAfter.Substring($logBefore.Length) -match ('\A[^\n]*lock record was refused: \{"problem":"'+$case.problem+'"[^\n]*\n\z')
            if($case.logged -eq 1 -and $loggedOnce){$treeAfter['logs\governor.log']=$treeBefore['logs\governor.log']}
            $treeSame=Test-TreeUnchanged $treeBefore $treeAfter
            $lines=@(if(Test-Path -LiteralPath $log){Get-Content -LiteralPath $log -Encoding UTF8|Where-Object {$_ -like ('*lock record was refused: {"problem":"'+$case.problem+'"*')}})
            $status=Core 'policy-status'
            Note ('refusedStart'+$case.problem) ([ordered]@{freshUntouched=(Same (Read-Controls $fresh) $freshBefore);exits=@($runs.exit);messages=@($runs|ForEach-Object {$_.result.error.type});treeUnchanged=$treeSame;loggedOnce=$loggedOnce;logLines=$lines.Count;hostRunning=$status.hostRunning;refused=$status.refused})
            Assert (@($runs|Where-Object {$_.exit -eq 2 -and $_.result.status -eq 'failed' -and $_.result.error.message -like ('*'+$case.reason+'*')}).Count -eq 3 -and $treeSame -and ($case.logged -eq 0 -or $loggedOnce) -and (Same (Read-Controls $first) $wanted) -and (Same (Read-Controls $fresh) $freshBefore) -and -not (Same $freshBefore $wanted) -and $lines.Count -eq $case.logged -and $status.hostRunning -eq $false -and $status.refused -like ('*'+$case.reason+'*')) ('A governor started twice and once for a set time on a rules folder whose lock record is '+$case.problem+' exits with code 2 naming it, changes no state and applies or puts back nothing, logs it '+$case.logged+' time(s) and its status shows it')
            $markers.SetValue($markerName,$savedMarker,[Microsoft.Win32.RegistryValueKind]::String)
            Stop-Fixture $fresh;$fresh.Dispose();$null=$probes.Remove($fresh)
        }
        $markers.DeleteValue($markerName)
        $identity=Get-WorkerIdentity
        if($identity){$process=Get-Process -Id $identity.processId;Stop-Process -Id $identity.processId -Force;Stop-Fixture $process}
        $logs=Join-Path $policyRoot 'logs';$keptLogs=Join-Path $policyRoot 'logs.kept';$elsewhere=Join-Path $root 'elsewhere logs'
        [void](New-Item -ItemType Directory -Path $elsewhere)
        $full=[byte[]]::new(300KB)
        for($index=0;$index -lt $full.Length;$index++){$full[$index]=[byte]65}
        [IO.File]::WriteAllBytes((Join-Path $elsewhere 'governor.log'),$full)
        [IO.File]::WriteAllText((Join-Path $elsewhere 'governor.log.1'),'previous archive')
        $elsewhereBefore=@(Get-ChildItem -LiteralPath $elsewhere -Force|Sort-Object Name|ForEach-Object {$_.Name+'|'+(Get-FileHash -LiteralPath $_.FullName).Hash}) -join "`n"
        Move-Item -LiteralPath $logs -Destination $keptLogs
        $redirectedRun=$null
        try {
            [void](New-Item -ItemType Junction -Path $logs -Target $elsewhere)
            Set-LinkOwner $logs 'S-1-5-32-544'
            $redirectedRun=Start-WorkerProcess ('"'+$workerDll+'" policy-run "'+$refusalRequest+'"') $null
            $finished=Complete-WorkerProcess $redirectedRun 30
            $redirected=[pscustomobject]@{exit=$finished.exit;result=$finished.text|ConvertFrom-Json}
        } finally {
            try {if($redirectedRun){Reap-WorkerProcess $redirectedRun}}
            finally {
                if(Test-Path -LiteralPath $logs){[IO.Directory]::Delete($logs,$false)}
                Move-Item -LiteralPath $keptLogs -Destination $logs
            }
        }
        $elsewhereAfter=@(Get-ChildItem -LiteralPath $elsewhere -Force|Sort-Object Name|ForEach-Object {$_.Name+'|'+(Get-FileHash -LiteralPath $_.FullName).Hash}) -join "`n"
        Note 'refusedStartRedirectedLogs' ([ordered]@{exit=$redirected.exit;message=$redirected.result.error.type;elsewhereUnchanged=($elsewhereAfter -eq $elsewhereBefore)})
        Assert ($redirected.exit -eq 2 -and $redirected.result.error.message -like '*has no protection record*' -and $elsewhereAfter -eq $elsewhereBefore) 'A refused governor whose logs folder is a link Administrators own to another folder exits with code 2 and leaves both log generations there byte for byte'
        $outside=Join-Path $env:ProgramData ('roo-industries-outside-'+[Guid]::NewGuid().ToString('N'))
        $outsideProcess=$null
        try {
            $outsideRules=Join-Path $outside 'process-rules'
            [void](New-Item -ItemType Directory -Path $outsideRules)
            $outsideRequest=Get-Content -LiteralPath (Join-Path $policyRoot 'worker-request.json') -Raw|ConvertFrom-Json
            $outsideRequest.policyRoot=$outsideRules
            $outsideRequestPath=Join-Path $requests 'outside-request.json'
            [IO.File]::WriteAllText($outsideRequestPath,($outsideRequest|ConvertTo-Json -Depth 32 -Compress))
            $outsideProcess=Start-WorkerProcess ('"'+$workerDll+'" policy-run "'+$outsideRequestPath+'"') $null
            $finished=Complete-WorkerProcess $outsideProcess 30
            $outsideRun=[pscustomobject]@{exit=$finished.exit;result=$finished.text|ConvertFrom-Json}
            $outsideItems=@(Get-ChildItem -LiteralPath $outside -Recurse -Force|ForEach-Object {$_.FullName.Substring($outside.Length)})
            Note 'refusedStartOutsideLocalAppData' ([ordered]@{exit=$outsideRun.exit;message=$outsideRun.result.error.type;items=$outsideItems})
            Assert ($outsideRun.exit -eq 2 -and $outsideRun.result.error.message -like '*has no protection record*' -and ($outsideItems -join '|') -eq '\process-rules') 'A refused governor on a rules folder outside this account''s local app data exits with code 2 and writes no log there'
        } finally {
            try {if($outsideProcess){Reap-WorkerProcess $outsideProcess}}
            finally {if(Test-Path -LiteralPath $outside){Remove-Item -LiteralPath $outside -Recurse -Force}}
        }
        $linked=Join-Path $root ('linked-'+[Guid]::NewGuid().ToString('N'))
        $linkedRoot=Join-Path $linked (Split-Path $policyRoot -Leaf)
        $linkedMarker=Get-RooIndustriesDataRootMarkerName $linkedRoot
        $linkedRun=@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$linkedRoot;confirm=$true;durationSeconds=1}|ConvertTo-Json -Compress
        $user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $log=Join-Path $policyRoot 'logs\governor.log'
        $missingLines={@(if(Test-Path -LiteralPath $log){Get-Content -LiteralPath $log -Encoding UTF8|Where-Object {$_ -like '*lock record was refused: {"problem":"Missing"*'}}).Count}
        $hostState=Join-Path $policyRoot 'host.json';$keptState=Join-Path $root 'host.json.kept';$operations=Join-Path $policyRoot 'operations'
        try {
            [void](New-Item -ItemType Junction -Path $linked -Target $policyParent)
            Set-LinkOwner $linked 'S-1-5-32-544'
            $linesBefore=& $missingLines
            $text=@($linkedRun|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-run '-') -join "`n"
            $adminRefused=[pscustomobject]@{exit=$LASTEXITCODE;result=$text|ConvertFrom-Json;logged=(& $missingLines)-$linesBefore}
            $markers.SetValue($linkedMarker,$savedMarker,[Microsoft.Win32.RegistryValueKind]::String)
            $stateBefore=(Get-FileHash -LiteralPath (Join-Path $policyRoot 'host.json')).Hash
            $operationsBefore=@(Get-ChildItem -LiteralPath $operations -Directory -Name)
            Move-Item -LiteralPath $hostState -Destination $keptState
            $text=@($linkedRun|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-run '-') -join "`n"
            $adminSave=[pscustomobject]@{exit=$LASTEXITCODE;result=$text|ConvertFrom-Json;saved=((Get-FileHash -LiteralPath (Join-Path $policyRoot 'host.json')).Hash -ne $stateBefore)}
            $markers.DeleteValue($linkedMarker)
            Note 'adminLinkedParent' ([ordered]@{refusedExit=$adminRefused.exit;refusal=$adminRefused.result.error.type;logged=$adminRefused.logged;saveExit=$adminSave.exit;saveError=$adminSave.result.error.type;saved=$adminSave.saved})
            Assert ($adminRefused.exit -eq 2 -and $adminRefused.result.error.message -like '*has no protection record*' -and $adminRefused.logged -eq 1 -and $adminSave.exit -eq 0 -and $adminSave.saved) 'A governor reached through a link above its rules folder that Administrators own logs its refusal in the rules folder, and once recorded saves its state there and runs'
            Set-LinkOwner $linked $user
            Move-Item -LiteralPath $logs -Destination $keptLogs
            try {
                Move-Item -LiteralPath $elsewhere -Destination $logs
                $treeBefore=Get-TreeState
                $text=@($linkedRun|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-run '-') -join "`n"
                $linkedRefused=[pscustomobject]@{exit=$LASTEXITCODE;result=$text|ConvertFrom-Json
                    treeUnchanged=(Test-TreeUnchanged $treeBefore (Get-TreeState))
                }
            } finally {
                if(Test-Path -LiteralPath $logs){Move-Item -LiteralPath $logs -Destination $elsewhere}
                Move-Item -LiteralPath $keptLogs -Destination $logs
            }
            Note 'refusedStartLinkedParent' ([ordered]@{exit=$linkedRefused.exit;message=$linkedRefused.result.error.type;treeUnchanged=$linkedRefused.treeUnchanged})
            Assert ($linkedRefused.exit -eq 2 -and $linkedRefused.result.error.message -like '*has no protection record*' -and $linkedRefused.treeUnchanged) 'A refused governor reached through a link above its rules folder that this user owns exits with code 2 and neither writes nor rotates its full log'
            $markers.SetValue($linkedMarker,$savedMarker,[Microsoft.Win32.RegistryValueKind]::String)
            $treeBefore=Get-TreeState
            $text=@($linkedRun|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-run '-') -join "`n"
            $linkedSave=[pscustomobject]@{exit=$LASTEXITCODE;result=$text|ConvertFrom-Json
                treeUnchanged=(Test-TreeUnchanged $treeBefore (Get-TreeState))
            }
            Note 'linkedParentSave' ([ordered]@{exit=$linkedSave.exit;message=$linkedSave.result.error.type;treeUnchanged=$linkedSave.treeUnchanged})
            Assert ($linkedSave.exit -eq 1 -and $linkedSave.result.error.message -like ('*The link '+$linked+' is owned by an account other than SYSTEM, Administrators or TrustedInstaller*') -and $linkedSave.treeUnchanged) 'A recorded governor reached through a link above its rules folder that this user owns refuses its first save naming the link and leaves the rules folder byte for byte'
        } finally {
            try {
                try {$markers.DeleteValue($linkedMarker,$false)} finally {if(Test-Path -LiteralPath $linked){[IO.Directory]::Delete($linked,$false)}}
            } finally {
                if(Test-Path -LiteralPath $keptState){
                    if(Test-Path -LiteralPath $hostState){[IO.File]::Delete($hostState)}
                    Move-Item -LiteralPath $keptState -Destination $hostState
                    Get-ChildItem -LiteralPath $operations -Directory|Where-Object {$_.Name -notin $operationsBefore}|Remove-Item -Recurse -Force
                }
            }
        }
    } finally {
        try {
            try {$markers.SetValue($markerName,$savedMarker,[Microsoft.Win32.RegistryValueKind]::String)} finally {$markers.Dispose()}
        } finally {if($otherAccount){Remove-LocalUser -SID $otherAccount.SID}}
    }
    $restarted=Worker 'Sync'
    Assert ($restarted.worker.hostRunning -eq $true -and $null -ne (Wait-Until {Same (Read-Controls $first) $wanted} 10)) 'With its lock record back the governor runs again and keeps the rules applied'

    $workerIdentity=Get-WorkerIdentity
    $workerProcess=Get-Process -Id $workerIdentity.processId
    Start-Sleep -Seconds 5
    $workerProcess.Refresh();$cpuBefore=$workerProcess.TotalProcessorTime;$clock=[Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Seconds 30
    $workerProcess.Refresh();$cpuAfter=$workerProcess.TotalProcessorTime;$elapsed=$clock.Elapsed.TotalSeconds
    Note 'governorIdleFootprint' ([ordered]@{sampleSeconds=[Math]::Round($elapsed,1);cpuPercentOfOneCore=[Math]::Round(100*($cpuAfter-$cpuBefore).TotalSeconds/$elapsed,3);cpuPercentOfMachine=[Math]::Round(100*($cpuAfter-$cpuBefore).TotalSeconds/$elapsed/[Environment]::ProcessorCount,3);privateMegabytes=[Math]::Round($workerProcess.PrivateMemorySize64/1MB,1);workingSetMegabytes=[Math]::Round($workerProcess.WorkingSet64/1MB,1);handles=$workerProcess.HandleCount;threads=$workerProcess.Threads.Count;logicalProcessors=[Environment]::ProcessorCount;watchedProcesses=2})

    # (d) a non-elevated process of the same user cannot change the rules or swap the folder
    $ruleFile=Join-Path $policyRoot ('rules\'+$rule.ruleId+'.json')
    $limited=Invoke-Limited (Format-RooIndustriesScript @'
$ErrorActionPreference='Stop'
$result=[ordered]@{}
$result.elevated=([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$result.user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
function Attempt([scriptblock]$Block){try{& $Block|Out-Null;'allowed'}catch{'denied: '+$_.Exception.Message}}
$result.readRule=Attempt {[IO.File]::ReadAllText('RULE')}
$result.createRule=Attempt {[IO.File]::WriteAllText('ROOT\rules\planted.json','{}')}
$result.modifyRule=Attempt {[IO.File]::AppendAllText('RULE',' ')}
$result.deleteRule=Attempt {[IO.File]::Delete('RULE')}
$result.createControlFile=Attempt {[IO.File]::WriteAllText('ROOT\governor.json','{"schemaVersion":1,"paused":false}')}
$result.replaceRequest=Attempt {[IO.File]::WriteAllText('ROOT\worker-request.json','{}')}
$result.changePermissions=Attempt {$acl=Get-Acl -LiteralPath 'ROOT\rules';$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($result.user),'FullControl','ContainerInherit,ObjectInherit','None','Allow'));Set-Acl -LiteralPath 'ROOT\rules' -AclObject $acl}
$result.renameRoot=Attempt {[IO.Directory]::Move('ROOT','ROOT.moved')}
$result.renameParent=Attempt {[IO.Directory]::Move('PARENT','PARENT.moved')}
$result|ConvertTo-Json|Set-Content -LiteralPath 'OUT' -Encoding UTF8
'@ @{RULE=$ruleFile;ROOT=$policyRoot;PARENT=$policyParent;OUT=$limitedOutput})
    Note 'nonElevatedAttemptsWhileRunning' $limited
    Assert ($limited.elevated -eq $false -and $limited.user -eq (Get-RooIndustriesOperationOwner).userSid -and $limited.readRule -eq 'allowed') 'The probe ran as the same user without elevation and can read the rules'
    Assert ((@('createRule','modifyRule','deleteRule','createControlFile','replaceRequest','changePermissions','renameRoot','renameParent')|Where-Object {([string]$limited.$_) -notlike 'denied*'}).Count -eq 0) 'A non-elevated process cannot create, change, delete or re-permission rules and control files, or swap the rules folder while the governor runs'
    Assert ((Test-Path -LiteralPath $ruleFile) -and -not (Test-Path -LiteralPath (Join-Path $policyRoot 'rules\planted.json')) -and (Test-Path -LiteralPath $policyParent)) 'The rules folder is unchanged after the denied attempts'
    $orphan=Invoke-Limited (Format-RooIndustriesScript @'
$child=[Diagnostics.Process]::Start((Join-Path $env:SystemRoot 'System32\PING.EXE'),'-n 3602 127.0.0.1')
@{id=$child.Id;started=[string]$child.StartTime.ToFileTimeUtc()}|ConvertTo-Json|Set-Content -LiteralPath 'OUT' -Encoding UTF8
'@ @{OUT=$limitedOutput})
    $exited=$limitedLaunches[$limitedLaunches.Count-1]
    $exitedAt=Wait-Until {Test-RooIndustriesLimitedEnded $exited} 30
    $child=Get-RooIndustriesLimitedTarget ([pscustomobject]@{id=[int]$orphan.id;started=[int64]$orphan.started})
    if($child){$probes.Add($child)}
    $childEnded=$null -eq $child -or $child.WaitForExit(5000)
    Assert ($null -ne $exitedAt -and $childEnded) 'A child of a non-elevated test process ends as soon as that process exits'
    $bystander=Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\PING.EXE') -ArgumentList '-n 30 127.0.0.1' -WindowStyle Hidden -PassThru
    $probes.Add($bystander)
    $reusedId=[pscustomobject]@{id=$bystander.Id;started=$bystander.StartTime.AddSeconds(-1).ToFileTimeUtc()}
    $reused=[pscustomobject]@{target=(Get-RooIndustriesLimitedTarget $reusedId)}
    $stopped=@(Stop-RooIndustriesLimited $reused)
    $spared=$null -eq $reused.target -and $stopped.Count -eq 0 -and -not $bystander.WaitForExit(1000)
    Assert $spared 'A process that took over the ID of an ended test process is never held or stopped'
    $zeroMarker=Join-Path $root 'zero.marker'
    [IO.File]::WriteAllText($zeroMarker,[string]$bystander.Id+' 000000000000000000')
    $refused=0
    foreach($time in 0,$null){
        $unknown=[pscustomobject]@{id=$bystander.Id;started=$time}
        try {$null=Get-RooIndustriesLimitedTarget $unknown} catch {$refused++}
    }
    $unknownSpared=$refused -eq 2 -and $null -eq (Read-RooIndustriesLimitedMarker $zeroMarker)
    Assert ($unknownSpared -and -not $bystander.HasExited) 'A zero or missing start time identifies no process'
    $carrierArguments='-NoProfile -NonInteractive -Command Start-Sleep -Seconds 60 #'+$exited.command
    $carrier=Start-Process -FilePath powershell.exe -ArgumentList $carrierArguments -WindowStyle Hidden -PassThru
    $probes.Add($carrier)
    $unidentified=[pscustomobject]@{command=$exited.command;target=$null}
    $stopped=@(Stop-RooIndustriesLimited $unidentified)
    $carrierSpared=$stopped.Count -eq 0 -and -not $carrier.WaitForExit(1000)
    Assert $carrierSpared 'A process that only carries a test process command line is never stopped'

    # (b) killing the governor: it restarts on its own, reconciles journals and keeps undo working
    $firstRecords=@((Core 'policy-status').state.instances|Where-Object {$_.process.processId -eq $first.Id -and $_.status -eq 'active'})
    Assert ($firstRecords.Count -eq 8 -and @($firstRecords|ForEach-Object {$_.field}|Sort-Object -Unique).Count -eq 8) 'The running process has one active journal per field before the crash'
    $firstInstance=@($firstRecords|Where-Object {$_.field -eq 'memoryPriority'})
    $killedAt=[DateTime]::UtcNow
    $workerProcess=Get-Process -Id $workerIdentity.processId
    Assert ($workerProcess.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() -eq $workerIdentity.creationTimeFileTimeUtc) 'The crash test targets the exact governor instance'
    Stop-Process -Id $workerIdentity.processId -Force
    Stop-Fixture $workerProcess
    $dead=Core 'policy-status'
    Assert ($dead.hostRunning -eq $false -and $dead.state.status -eq 'running') 'A killed governor is reported as not running even though its last record says running'
    Add-Type -AssemblyName System.Web.Extensions
    $serializer=[Web.Script.Serialization.JavaScriptSerializer]::new()
    $journal=$serializer.DeserializeObject([IO.File]::ReadAllText($firstInstance[0].journalPath))
    $journal['status']='applying'
    foreach($change in $journal['changes']){if($change['name'] -eq 'memoryPriority'){$change['status']='applyIntent'}}
    [IO.File]::WriteAllText($firstInstance[0].journalPath,$serializer.Serialize($journal),[Text.UTF8Encoding]::new($false))
    [RooIndustriesGovernorOracle]::SetMemory($first.Handle,$original.memoryPriority)
    $restartSeconds=Wait-Until {$identity=Get-WorkerIdentity;$null -ne $identity -and $identity.processId -ne $workerIdentity.processId} 150 1000
    Note 'restartSecondsAfterKill' $restartSeconds
    Assert ($null -ne $restartSeconds -and $restartSeconds -le 125) 'The scheduled task restarts a killed governor within about two minutes without the app'
    $reconciled=Wait-Worker 'fieldApplySecondsReconciled' {Same (Read-Controls $first) $wanted} (Get-Process -Id (Get-WorkerIdentity).processId) $first
    $after=@((Core 'policy-status').state.instances|Where-Object {$_.process.processId -eq $first.Id -and $_.status -notin @('restored','expired')})
    $afterMemory=@($after|Where-Object {$_.field -eq 'memoryPriority'})
    Assert ($null -ne $reconciled -and $after.Count -eq 8 -and $afterMemory.Count -eq 1 -and $afterMemory[0].journalPath -eq $firstInstance[0].journalPath -and $afterMemory[0].status -eq 'active' -and (Read-RooIndustriesOperationJson $afterMemory[0].journalPath).data.status -eq 'applied') ('The restarted governor reconciles the crashed journal, finishes the interrupted write and keeps the same recovery record'+$(if($null -eq $reconciled){': '+$script:workerProgress}))
    $third=Start-Probe
    if($null -eq (Wait-Until {$null -ne (Read-Controls $third)} 15)){
        throw 'The restarted-worker probe did not become readable.'
    }
    Assert ($null -ne (Wait-Until {Same (Read-Controls $third) $wanted} 10)) 'A process started after the restart gets its rules'

    # (c) pause restores and stays paused
    $paused=Worker 'Pause'
    $restored=Wait-Until {(Same (Read-Controls $first) $original) -and (Same (Read-Controls $second) $original) -and (Same (Read-Controls $third) $original)} 5
    Assert ($paused.paused -and -not $paused.enabled -and $paused.worker.hostRunning -eq $false -and $null -ne $restored) 'Pause stops the governor, disables its task and restores all 8 controls on every running process'
    Assert (@((Core 'policy-status').state.instances|Where-Object {$_.status -notin @('restored','expired')}).Count -eq 0) 'Every journal is restored after pause'
    Start-Sleep -Seconds 75
    $stillPaused=Worker 'Status'
    Assert ($stillPaused.worker.hostRunning -eq $false -and $stillPaused.paused -and (Same (Read-Controls $first) $original)) 'A paused governor is not restarted by its one-minute trigger'

    # (d, continued) a folder planted by a non-elevated process while paused is refused, never adopted
    $limited=Invoke-Limited (Format-RooIndustriesScript @'
$ErrorActionPreference='Stop'
$result=[ordered]@{}
try {[IO.Directory]::Move('ROOT','ROOT.moved');[IO.Directory]::CreateDirectory('ROOT\rules')|Out-Null;[IO.File]::WriteAllText('ROOT\rules\RULEID.json',[IO.File]::ReadAllText('ROOT.moved\rules\RULEID.json').Replace('"AboveNormal"','"High"'));[IO.File]::Copy('ROOT.moved\worker-request.json','ROOT\worker-request.json');$result.planted='yes'} catch {$result.planted='no: '+$_.Exception.Message}
$result|ConvertTo-Json|Set-Content -LiteralPath 'OUT' -Encoding UTF8
'@ @{ROOT=$policyRoot;RULEID=$rule.ruleId;OUT=$limitedOutput})
    Note 'nonElevatedPlantWhilePaused' $limited
    if($limited.planted -eq 'yes'){
        $moved=$policyRoot+'.moved'
        $summary=Core 'policy-summary'
        $refusedSync=$null;try {Worker 'Resume'|Out-Null} catch {$refusedSync=$_.Exception.Message}
        $refusedRun=$null;$plantedRun=Start-WorkerProcess ('"'+$workerDll+'" policy-run "'+(Join-Path $policyRoot 'worker-request.json')+'"') $null
        try {$plantedExit=(Complete-WorkerProcess $plantedRun 30).exit;if($plantedExit -ne 0){$refusedRun='exit '+$plantedExit}} finally {Reap-WorkerProcess $plantedRun}
        Note 'plantedFolderRefusals' ([ordered]@{secured=$summary.secured;problem=$summary.securityProblem;sync=$refusedSync;run=$refusedRun})
        Assert (-not $summary.secured -and $refusedSync -like '*administrator rights*' -and $null -ne $refusedRun -and (Same (Read-Controls $first) $original)) 'A rules folder planted without elevation is reported unprotected, never migrated and never run'
        Remove-Item -LiteralPath $policyRoot -Recurse -Force
        [IO.Directory]::Move($moved,$policyRoot);$moved=$null
    } else {
        Assert ($limited.planted -like 'no:*') 'The rules folder could not be swapped by a non-elevated process while paused'
    }

    $resumed=Worker 'Resume'
    $resumedApplied=if($resumed.worker.hostRunning -eq $true){Wait-Worker 'fieldApplySecondsResumed' {(Same (Read-Controls $first) $wanted) -and (Same (Read-Controls $third) $wanted)} (Get-Process -Id $resumed.worker.state.host.processId) @($first,$third)}
    Assert ($resumed.worker.hostRunning -eq $true -and $resumed.enabled -and -not $resumed.paused -and $null -ne $resumedApplied) ('Start governor enables the task and re-applies the rules'+$(if($resumed.worker.hostRunning -eq $true -and $null -eq $resumedApplied){': '+$script:workerProgress}))

    # Apply once refuses a field the governor owns
    $previewPath=Join-Path $root 'direct-preview.json'
    Core 'process-preview' @{processId=$first.Id;controls=@{memoryPriority=5};outputPath=$previewPath}|Out-Null
    $directError=$null
    try {Core 'process-apply' @{previewPath=$previewPath;reviewHash=(Get-FileHash -LiteralPath $previewPath -Algorithm SHA256).Hash;journalPath=(Join-Path $root 'direct-journal.json')}|Out-Null} catch {$directError=$_.Exception.Message}
    Assert ($directError -like 'Managed by the governor*' -and [RooIndustriesGovernorOracle]::Memory($first.Handle) -eq $memory) 'Apply once refuses a process field that the governor owns'

    # bounded history: many short-lived processes leave at most 50 finished records and no orphan folders
    $governor=Get-Process -Id (Get-WorkerIdentity).processId
    $pause=Join-Path $policyRoot 'tick-pause.request'
    [IO.File]::WriteAllText($pause,'8000')
    $null=Wait-Governor 'The governor did not take the pause request' {-not (Test-Path -LiteralPath $pause)} $governor
    $held=[Diagnostics.Stopwatch]::StartNew()
    for($index=0;$index -lt 55;$index++){
        $short=Start-Probe
        $null=Wait-Governor 'A short-lived process did not get its rule' {[RooIndustriesGovernorOracle]::Memory($short.Handle) -eq $memory} $governor
        if($index -eq 0){$heldSeconds=$held.Elapsed.TotalSeconds}
        Stop-Fixture $short
    }
    Note 'heldGovernorSeconds' $heldSeconds
    Assert ($heldSeconds -ge 5) 'A short-lived process started while the governor is held for 8 s still gets its rule once the governor goes on'
    $bounded=Wait-Until {$instances=@((Core 'policy-status').state.instances);@($instances|Where-Object {$_.status -notin @('restored','expired')}).Count -le 24 -and @($instances|Where-Object {$_.status -in @('restored','expired')}).Count -eq 50} 20 500
    $instances=@((Core 'policy-status').state.instances)
    $folders=@(Get-ChildItem -LiteralPath (Join-Path $policyRoot 'operations') -Directory)
    Note 'historyAfter55ShortProcesses' ([ordered]@{instances=$instances.Count;finished=@($instances|Where-Object {$_.status -in @('restored','expired')}).Count;operationFolders=$folders.Count})
    Assert ($null -ne $bounded -and $folders.Count -eq $instances.Count) 'After 55 short-lived processes the governor keeps exactly 50 finished records and deletes the pruned operation folders'
    [IO.File]::Copy((Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe'),(Join-Path $probeDirectory 'RooIndustriesGovernorOther.exe'))
    $other=Start-Probe 'RooIndustriesGovernorOther.exe'
    $missedClock=[Diagnostics.Stopwatch]::StartNew();$missed=$null
    try {$null=Wait-Governor 'A short-lived process did not get its rule' {[RooIndustriesGovernorOracle]::Memory($other.Handle) -eq $memory} $governor} catch {$missed=$_.Exception.Message}
    $missedSeconds=$missedClock.Elapsed.TotalSeconds
    Stop-Fixture $other
    Note 'neverAppliedWait' ([ordered]@{seconds=[Math]::Round($missedSeconds,1);message=$missed})
    Assert ($missed -like 'A short-lived process did not get its rule after * s of wall clock and * s of governor processor time, past its 30 s wall-clock cap.' -and $missedSeconds -ge 30 -and $missedSeconds -lt 35) 'A process the governor never gives its rule fails the wait at its 30 s wall-clock cap, naming the governor processor time it used'

    # (e) deleting the last rule stops the governor, removes the task and restores values
    Core 'rule-delete' @{ruleId=$rule.ruleId}|Out-Null
    $removed=Worker 'Sync'
    Assert (-not $removed.registered -and $removed.worker.hostRunning -eq $false -and -not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) 'Deleting the last rule stops the governor and removes its task and triggers'
    Assert ((Same (Read-Controls $first) $original) -and (Same (Read-Controls $third) $original)) 'Deleting the last rule restores every running process'
    # anti-cheat style denial: a process that denies set and query access to its own user
    $deniedExe=Join-Path $probeDirectory 'RooIndustriesGovernorDenied.exe'
    Add-Type -TypeDefinition @'
using System; using System.IO; using System.Runtime.InteropServices; using System.Security.Principal; using System.Threading;
public static class RooIndustriesGovernorDenied {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Trustee { public IntPtr Multiple; public int Operation; public int Form; public int Type; public IntPtr Name; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Access { public uint Permissions; public int Mode; public uint Inheritance; public Trustee Trustee; }
    [DllImport("advapi32.dll")] static extern uint GetSecurityInfo(IntPtr handle, int type, int info, IntPtr owner, IntPtr group, out IntPtr dacl, IntPtr sacl, out IntPtr descriptor);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern uint SetEntriesInAcl(int count, ref Access entries, IntPtr old, out IntPtr acl);
    [DllImport("advapi32.dll")] static extern uint SetSecurityInfo(IntPtr handle, int type, int info, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    public static void Main(string[] args) {
        while (!File.Exists(args[0])) Thread.Sleep(50);
        var sid = WindowsIdentity.GetCurrent().User; var bytes = new byte[sid.BinaryLength]; sid.GetBinaryForm(bytes, 0);
        var pointer = Marshal.AllocHGlobal(bytes.Length); Marshal.Copy(bytes, 0, pointer, bytes.Length);
        IntPtr dacl, descriptor, updated;
        if (GetSecurityInfo(GetCurrentProcess(), 6, 4, IntPtr.Zero, IntPtr.Zero, out dacl, IntPtr.Zero, out descriptor) != 0) Environment.Exit(3);
        var entry = new Access { Permissions = 0x200 | 0x400 | 0x1000, Mode = 3, Inheritance = 0, Trustee = new Trustee { Form = 0, Type = 1, Name = pointer } };
        if (SetEntriesInAcl(1, ref entry, dacl, out updated) != 0 || SetSecurityInfo(GetCurrentProcess(), 6, 4, IntPtr.Zero, IntPtr.Zero, updated, IntPtr.Zero) != 0) Environment.Exit(4);
        Thread.Sleep(TimeSpan.FromSeconds(int.Parse(args[1])));
    }
}
'@ -OutputAssembly $deniedExe -OutputType ConsoleApplication
    [Diagnostics.Process]::EnterDebugMode()
    $deniedRule=$rule.Clone();$deniedRule.ruleId=[Guid]::NewGuid().ToString('N');$deniedRule.name='Denied fixture';$deniedRule.executablePath=$deniedExe
    $denyAtStart=Join-Path $probeDirectory 'deny-at-start';$denyLater=Join-Path $probeDirectory 'deny-later'
    [IO.File]::WriteAllText($denyAtStart,'')
    $deniedStart=[Diagnostics.ProcessStartInfo]::new($deniedExe,('"'+$denyAtStart+'" 180'));$deniedStart.UseShellExecute=$false;$deniedStart.CreateNoWindow=$true
    $deniedNow=[Diagnostics.Process]::Start($deniedStart);$probes.Add($deniedNow)
    Start-Sleep -Seconds 2
    $deniedBaseline=$null;$null=Wait-Until {$script:deniedBaseline=Read-Controls $deniedNow;$true} 5
    Core 'rule-save' @{rule=$deniedRule}|Out-Null
    $deniedSync=Worker 'Sync'
    Assert ($deniedSync.worker.hostRunning -eq $true) 'The governor runs for the denial fixture rule' 
    $governor=Get-Process -Id (Get-WorkerIdentity).processId
    $governor.Refresh();$cpuBefore=$governor.TotalProcessorTime;$clock=[Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Seconds 30
    $governor.Refresh();$deniedCpu=[Math]::Round(100*($governor.TotalProcessorTime-$cpuBefore).TotalSeconds/$clock.Elapsed.TotalSeconds,3)
    $deniedState=(Core 'policy-status').state
    $deniedIssues=@($deniedState.issues|Where-Object {$_.processId -eq $deniedNow.Id})
    $deniedInstances=@($deniedState.instances|Where-Object {$_.process.processId -eq $deniedNow.Id})
    Note 'deniedAtStart' ([ordered]@{cpuPercentOfOneCoreWhileDenied=$deniedCpu;issues=@($deniedIssues|ForEach-Object {$_.message});instances=$deniedInstances.Count;controls=(Read-Controls $deniedNow)})
    Assert ($deniedInstances.Count -eq 0 -and $deniedIssues.Count -eq 1 -and $deniedIssues[0].message -like '*Win32 5*' -and $deniedIssues[0].kind -eq 'denied' -and (Same (Read-Controls $deniedNow) $deniedBaseline)) 'A process that denies access at start is shown unavailable and never applied'
    Assert ($deniedCpu -lt 5) ('Denied access does not cause a retry storm ('+$deniedCpu+'% of one core over 30 s)')
    $deniedLater=[Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]@{FileName=$deniedExe;Arguments=('"'+$denyLater+'" 120');UseShellExecute=$false;CreateNoWindow=$true});$probes.Add($deniedLater)
    Assert ((Wait-Governor 'A process that denies access later did not get its rules' {Same (Read-Controls $deniedLater) $wanted} $governor) -ge 0) 'A process that denies access later first gets its rules'
    [IO.File]::WriteAllText($denyLater,'')
    $stepped=Wait-Until {$records=@((Core 'policy-status').state.instances|Where-Object {$_.process.processId -eq $deniedLater.Id -and $_.status -notin @('restored','expired')});$records.Count -eq 8 -and @($records|Where-Object {$_.errorKind -eq 'denied' -and $_.error -like '*Win32 5*'}).Count -eq 8} 15 500
    Assert ($null -ne $stepped) 'After the process denies access its record steps back with the access error, shown as unavailable'
    $deniedPaused=Worker 'Pause'
    $reported=@($deniedPaused.worker.state.instances|Where-Object {$_.process.processId -eq $deniedLater.Id})
    Note 'deniedAfterApplyPause' ([ordered]@{status=$reported[0].status;error=$reported[0].error;stateStatus=$deniedPaused.worker.state.status;controls=(Read-Controls $deniedLater)})
    Assert ($reported.Count -eq 8 -and @($reported|Where-Object {$_.status -eq 'conflict' -and $_.errorKind -eq 'denied' -and $_.error -like '*Win32 5*'}).Count -eq 8 -and $deniedPaused.worker.state.status -eq 'stoppedWithConflicts' -and (Same (Read-Controls $deniedLater) $wanted)) 'Pause cannot restore a process that denies access and reports it instead of claiming success'
    foreach($fixture in @($deniedNow,$deniedLater)){Stop-Fixture $fixture}
    Worker 'Resume'|Out-Null
    Core 'rule-delete' @{ruleId=$deniedRule.ruleId}|Out-Null
    $afterDenied=Worker 'Sync'
    Note 'afterDenied' ([ordered]@{registered=$afterDenied.registered;running=$afterDenied.worker.hostRunning;status=$afterDenied.worker.state.status;open=@($afterDenied.worker.state.instances|Where-Object {$_.status -notin @('restored','expired')}|ForEach-Object {''+$_.process.processId+' '+$_.process.executablePath+' '+$_.status+' '+$_.error})})
    Assert (-not $afterDenied.registered -and @($afterDenied.worker.state.instances|Where-Object {$_.status -notin @('restored','expired')}).Count -eq 0) 'Records of the denied processes end once they exit'

    # crash between restoring two fields: restart finishes every field and leaves a consistent journal
    $crashRule=$rule.Clone();$crashRule.ruleId=[Guid]::NewGuid().ToString('N');$crashRule.name='Crash during restore'
    Core 'rule-save' @{rule=$crashRule}|Out-Null
    $crashSync=Worker 'Sync'
    $crashRuleApplied=Wait-Worker 'fieldApplySecondsCrashRule' {Same (Read-Controls $first) $wanted} (Get-Process -Id $crashSync.worker.state.host.processId) $first
    Assert ($null -ne $crashRuleApplied) ('The crash-restore rule is applied'+$(if($null -eq $crashRuleApplied){': '+$script:workerProgress}))
    Worker 'Pause'|Out-Null
    Core 'policy-pause' @{paused=$false}|Out-Null
    $env:ROO_INDUSTRIES_TEST_RESTORE_PAUSE_MS='4000'
    $manual=Start-Process -FilePath $DotNetPath -ArgumentList ('"'+(Join-Path $hostDirectory 'Optimizer.Host.dll')+'" policy-run "'+(Join-Path $policyRoot 'worker-request.json')+'"') -WindowStyle Hidden -PassThru
    Remove-Item Env:\ROO_INDUSTRIES_TEST_RESTORE_PAUSE_MS
    $crashActive={@((Core 'policy-status').state.instances|Where-Object {$_.process.processId -eq $first.Id -and $_.status -eq 'active'})[0]}
    $null=$manual.Handle
    $crashApplied=Wait-Worker 'fieldApplySecondsRestorePause' {(Same (Read-Controls $first) $wanted) -and $null -ne (& $crashActive)} $manual $first
    Assert ($null -ne $crashApplied) ('A worker with the restore pause hook applies the rule'+$(if($null -eq $crashApplied){': '+$script:workerProgress+'; controls: '+((Read-Controls $first)|ConvertTo-Json -Compress)}))
    $crashInstance=& $crashActive
    $crashRule.enabled=$false
    Core 'rule-save' @{rule=$crashRule}|Out-Null
    $midway=Wait-Until {@((Read-RooIndustriesOperationJson $crashInstance.journalPath).data.changes|Where-Object {$_.status -eq 'restored'}).Count -eq 1} 120 100
    Stop-Fixture $manual
    $crashJournal=(Read-RooIndustriesOperationJson $crashInstance.journalPath).data
    $controlsAtCrash=Read-Controls $first
    Note 'crashDuringRestore' ([ordered]@{journalStatus=$crashJournal.status;changes=@($crashJournal.changes|ForEach-Object {$_.name+':'+$_.status});controls=$controlsAtCrash})
    Assert ($null -ne $midway -and -not (Same $controlsAtCrash $original) -and -not (Same $controlsAtCrash $wanted)) 'The worker was killed after restoring one field and before the others'
    Worker 'Sync'|Out-Null
    $finished=(Read-RooIndustriesOperationJson $crashInstance.journalPath).data
    Note 'afterCrashRestart' ([ordered]@{journalStatus=$finished.status;changes=@($finished.changes|ForEach-Object {$_.name+':'+$_.status});controls=(Read-Controls $first)})
    Assert ($finished.status -eq 'restored' -and @($finished.changes|Where-Object {$_.status -notin @('restored','unchanged')}).Count -eq 0 -and (Same (Read-Controls $first) $original)) 'After restart every field is back to its original and the journal is consistent'
    Core 'rule-delete' @{ruleId=$crashRule.ruleId}|Out-Null
    Worker 'Sync'|Out-Null

    Worker 'Pause'|Out-Null
    Core 'policy-pause' @{paused=$false}|Out-Null
    $resilienceRule=$rule.Clone()
    $resilienceRule.ruleId=[Guid]::NewGuid().ToString('N')
    $resilienceRule.enabled=$true
    $resilienceRuleId=$resilienceRule.ruleId
    Core 'rule-save' @{rule=$resilienceRule}|Out-Null
    $workerDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    $requestFile=Join-Path $policyRoot 'worker-request.json'
    $stateFile=Join-Path $policyRoot 'host.json'
    $workerArguments='"'+$workerDll+'" policy-run "'+$requestFile+'"'
    foreach($mode in 'timed','resident'){
        $running=Start-Process $DotNetPath -ArgumentList $workerArguments -WindowStyle Hidden -PassThru
        $probes.Add($running)
        $null=$running.Handle
        $active=Wait-Until {
            (Get-WorkerIdentity).processId -eq $running.Id -and
                (Same (Read-Controls $first) $wanted) -and $null -ne (& $crashActive)
        } 15
        Assert ($null -ne $active) "An active rule is recorded before the $mode startup failure"
        Stop-Fixture $running
        $attributes=[IO.File]::GetAttributes($stateFile)
        $failureRun=$null
        try {
            [IO.File]::SetAttributes($stateFile,($attributes -bor [IO.FileAttributes]::ReadOnly))
            if($mode -eq 'timed'){
                $body=@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$policyRoot;confirm=$true;durationSeconds=0}
                $failureRun=Start-WorkerProcess ('"'+$workerDll+'" policy-run -') ($body|ConvertTo-Json -Compress)
            } else {
                $failureRun=Start-WorkerProcess $workerArguments $null
            }
            $failed=Complete-WorkerProcess $failureRun 30
            $errorType=($failed.text|ConvertFrom-Json).error.type
            Assert ($failed.exit -eq 1 -and $errorType -eq 'UnauthorizedAccessException' -and
                (Same (Read-Controls $first) $original)) "Restore on $mode failure, exit $($failed.exit) $errorType"
        } finally {
            try {if($failureRun){Reap-WorkerProcess $failureRun}}
            finally {[IO.File]::SetAttributes($stateFile,$attributes)}
        }
    }
    $startupRequest=@{
                schemaVersion=1;repoRoot=$repoRoot;policyRoot=$policyRoot
                confirm=$true;durationSeconds=6}|ConvertTo-Json -Compress
    $startupArguments='"'+$workerDll+'" policy-run -'
    $startupLog=Join-Path $policyRoot 'logs\governor.log'
    foreach($case in @(
        @{name='IoThenAccess';failures='IOException,UnauthorizedAccessException';second='UnauthorizedAccessException'},
        @{name='TwoIo';failures='IOException,IOException';second='IOException'}
    )){
        $priorLines=@(Get-Content -LiteralPath $startupLog -Encoding UTF8)
        function Get-StartupFailures {
            Get-Content -LiteralPath $startupLog -Encoding UTF8 | Select-Object -Skip $priorLines.Count |
                Where-Object {$_ -like '*The governor could not save its starting state*'}
        }
        $run=Start-WorkerProcess $startupArguments $startupRequest $case.failures
        try {
            $seen=Wait-Until {
                -not $run.Process.HasExited -and @(Get-StartupFailures).Count -ge 2
            } 10
            $continued=$null -ne $seen -and -not $run.Process.HasExited
            $enforced=$null -ne (Wait-Until {(Same (Read-Controls $first) $wanted) -and -not $run.Process.HasExited} 10)
            $completed=Complete-WorkerProcess $run 15
            $failures=@($completed.text|ConvertFrom-Json)
            $firstSave=@(Get-StartupFailures)
            $ordered=$firstSave.Count -eq 2 -and $firstSave[0] -match '"exception":"IOException"' -and
                $firstSave[1] -match ('"exception":"'+$case.second+'"')
            $status=Core 'policy-status'
            $restored=(Same (Read-Controls $first) $original) -and
                $status.hostRunning -eq $false -and $status.state.status -eq 'stopped'
            Note ('startupSaveFailure'+$case.name) ([ordered]@{
                continued=$continued;enforced=$enforced;exit=$completed.exit
                saveFailures=$firstSave.Count;order=$ordered;restored=$restored
            })
            Assert ($continued -and $enforced -and $completed.exit -eq 0 -and $failures[0].status -eq 'completed' -and
                $ordered -and $restored -and [string]::IsNullOrWhiteSpace($completed.error)) (
                $case.failures+' keeps the governor running and enforcing, logs both failures in order and restores on stop')
        } finally {Reap-WorkerProcess $run}
    }
    $run=Start-WorkerProcess $startupArguments $startupRequest 'InvalidOperationException'
    try {
        $failed=Complete-WorkerProcess $run 15
        $failure=$failed.text|ConvertFrom-Json
        $status=Core 'policy-status'
        Assert ($failed.exit -eq 1 -and $failure.error.type -eq 'InvalidOperationException' -and
            (Same (Read-Controls $first) $original) -and $status.hostRunning -eq $false -and
            $status.state.status -eq 'stopped') 'A non-I/O startup save error still stops and restores the process'
    } finally {Reap-WorkerProcess $run}
    $failureSignal=Join-Path $root 'resolve-failure.signal'
    $heartbeatAck=Join-Path $root 'heartbeat-ack.log'
    function Get-FailedHeartbeats{if(Test-Path -LiteralPath $heartbeatAck){@(Get-Content -LiteralPath $heartbeatAck|Where-Object {$_ -eq 'failed'}).Count}else{0}}
    $env:ROO_INDUSTRIES_TEST_RESOLVE_FAILURE=$failureSignal;$env:ROO_INDUSTRIES_TEST_HEARTBEAT_ACK=$heartbeatAck
    try {$resilient=Start-Process -FilePath $DotNetPath -ArgumentList ('"'+(Join-Path $hostDirectory 'Optimizer.Host.dll')+'" policy-run "'+(Join-Path $policyRoot 'worker-request.json')+'"') -WindowStyle Hidden -PassThru}
    finally {Remove-Item Env:\ROO_INDUSTRIES_TEST_RESOLVE_FAILURE,Env:\ROO_INDUSTRIES_TEST_HEARTBEAT_ACK}
    $null=$resilient.Handle;$probes.Add($resilient)
    $governorFiles=@('logs\governor.log','host.json','heartbeat.json'|ForEach-Object {Join-Path $policyRoot $_})
    $governorHashes={@($governorFiles|ForEach-Object {(Get-FileHash -LiteralPath $_).Hash}) -join '|'}
    $up=Wait-Until {$identity=Get-WorkerIdentity;$null -ne $identity -and $identity.processId -eq $resilient.Id -and (Same (Read-Controls $first) $wanted) -and @($governorFiles|Where-Object {Test-Path -LiteralPath $_}).Count -eq 3} 15
    Assert ($null -ne $up) 'A governor started with the resolve failure hook applies the rule and writes its log, state and heartbeat'
    [IO.File]::WriteAllText($failureSignal,'')
    $failedAtSignal=Get-FailedHeartbeats
    if($null -eq (Wait-Until {$resilient.HasExited -or (Get-FailedHeartbeats) -gt $failedAtSignal} 30)){throw 'No heartbeat failed once every resolve failed'}
    $tickPause=Join-Path $policyRoot 'tick-pause.request'
    [IO.File]::WriteAllText($tickPause,'1')
    if($null -eq (Wait-Until {$resilient.HasExited -or -not (Test-Path -LiteralPath $tickPause)} 30)){throw 'No check pass started once every resolve failed'}
    $before=& $governorHashes;$listedBefore=@(Get-ChildItem -LiteralPath $policyRoot -Recurse -Force -Name)
    $failedAtProbe=Get-FailedHeartbeats
    $armedProbe=Start-Probe
    if($null -eq (Wait-Until {$null -ne (Read-Controls $armedProbe)} 15)){
        throw 'The resolve-failure probe did not become readable.'
    }
    foreach($pass in 1..3){
        [IO.File]::WriteAllText($tickPause,'1')
        if($null -eq (Wait-Until {$resilient.HasExited -or -not (Test-Path -LiteralPath $tickPause)} 30)){throw ('Check pass '+$pass+' did not start while every resolve failed')}
        if($pass -eq 1){$held=[Diagnostics.Stopwatch]::StartNew()}
    }
    if($null -eq (Wait-Until {$resilient.HasExited -or (Get-FailedHeartbeats) -ge $failedAtProbe+2} 30)){throw 'Two more heartbeats did not fail while every resolve failed'}
    [IO.File]::WriteAllText($tickPause,'3000')
    if($null -eq (Wait-Until {$resilient.HasExited -or -not (Test-Path -LiteralPath $tickPause)} 30)){throw 'The governor did not reach a check pass to hold while every resolve failed'}
    $alive=-not $resilient.HasExited
    $armedControls=Read-Controls $armedProbe
    $after=& $governorHashes;$listedAfter=@(Get-ChildItem -LiteralPath $policyRoot -Recurse -Force -Name)
    $added=@($listedAfter|Where-Object {$listedBefore -notcontains $_});$gone=@($listedBefore|Where-Object {$listedAfter -notcontains $_})
    $previews=@($added|Where-Object {$_ -match '^operations\\[^\\]+$'})
    $stray=@($added|Where-Object {$_ -notmatch '^operations\\[^\\]+(\\preview\.json)?$'})
    Remove-Item -LiteralPath $failureSignal
    Note 'resolveFailureHeld' ([ordered]@{seconds=[Math]::Round($held.Elapsed.TotalSeconds,1);failedHeartbeats=(Get-FailedHeartbeats)-$failedAtProbe;alive=$alive;controls=$armedControls;unchanged=($after -eq $before);previews=$previews.Count;stray=$stray;gone=$gone})
    Assert ($alive -and (Same $armedControls $original) -and $after -eq $before -and $stray.Count -eq 0 -and $gone.Count -eq 0) 'A running governor keeps running through two full check passes and two heartbeats while every resolve fails with Windows error 1920, leaves a process started then at its original controls, and writes no log, state, heartbeat, journal or temporary file'
    $recovered=Wait-Until {(Same (Read-Controls $armedProbe) $wanted) -and @($previews|Where-Object {Test-Path -LiteralPath (Join-Path $policyRoot $_)}).Count -eq 0} 60
    Assert ($null -ne $recovered) 'Once the resolve failure ends, the governor saves its state, applies the rule to that same process and removes the previews it could not record'
    Stop-Fixture $armedProbe
    Core 'policy-stop'|Out-Null
    $stopped=$resilient.WaitForExit(30000)
    Assert ($stopped -and $resilient.ExitCode -eq 0) 'Once the resolve failure ends, a stop request ends that governor with exit code 0'
    Core 'rule-delete' @{ruleId=$resilienceRuleId}|Out-Null
    $resilienceRuleId=$null
    Worker 'Sync'|Out-Null

    # a running game session owns its fields, so an overlapping rule is refused until the session stops
    $gameDirectory=Join-Path $root 'game'
    [IO.Directory]::CreateDirectory($gameDirectory)|Out-Null
    $gameExe=Join-Path $gameDirectory 'RooIndustriesGovernorGame.exe'
    $launcherExe=Join-Path $gameDirectory 'RooIndustriesGovernorLauncher.exe'
    Copy-Item -LiteralPath (Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe') -Destination $gameExe
    Copy-Item -LiteralPath (Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe') -Destination $launcherExe
    $launcher=[Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]@{FileName=$launcherExe;Arguments='600';UseShellExecute=$false;CreateNoWindow=$true});$probes.Add($launcher)
    $controlsFile=Join-Path $gameDirectory 'controls.json'
    [IO.File]::WriteAllText($controlsFile,'{"gpuPriority":3}',[Text.UTF8Encoding]::new($false))
    $sessionScript=Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1'
    $gameRule=$rule.Clone();$gameRule.ruleId=[Guid]::NewGuid().ToString('N');$gameRule.name='Game rule';$gameRule.executablePath=$gameExe;$gameRule.cpuSelection=$null
    $gameRule.controls=@{gpuPriority=1};$gameRule.affinityTopologyHash=$null
    Core 'operations-secure' @{operationsRoot=(Join-Path $policyParent 'operations')}|Out-Null
    function New-GameSessionPreview{
        $directory=Join-Path $policyParent ('operations\game-session-'+[Guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($directory)|Out-Null
        $file=Join-Path $directory 'preview.json'
        $result=(@(& $sessionScript -Action Preview -LauncherProcessId $launcher.Id -GamePath $gameExe -ControlsPath $controlsFile -PreviewPath $file -AcceptLauncherScope -HostDirectory $hostDirectory -DotNetPath $DotNetPath) -join "`n")|ConvertFrom-Json
        return [pscustomobject]@{file=$file;hash=$result.data.reviewHash;root=(Join-Path $directory 'session')}
    }
    $early=New-GameSessionPreview
    Core 'rule-save' @{rule=$gameRule}|Out-Null
    $earlyStart=$null;try {& $sessionScript -Action Start -PreviewPath $early.file -ReviewHash $early.hash -SessionRoot $early.root -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply|Out-Null} catch {$earlyStart=$_.Exception.Message}
    & $sessionScript -Action Stop -SessionRoot $early.root -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply|Out-Null
    Note 'sessionAfterRule' ([ordered]@{startError=$earlyStart;worker=$(if(Test-Path -LiteralPath (Join-Path $early.root 'worker-error.json')){[IO.File]::ReadAllText((Join-Path $early.root 'worker-error.json'))}else{$null})})
    Assert ($null -ne $earlyStart -and -not (Test-Path -LiteralPath (Join-Path $early.root 'session.json'))) 'A game session reviewed before a rule was saved for the same field does not start'
    Worker 'Pause'|Out-Null
    $pausedPreview=$null;try {New-GameSessionPreview|Out-Null} catch {$pausedPreview=$_.Exception.Message}
    Note 'sessionWhilePaused' $pausedPreview
    Assert ($pausedPreview -like '*Managed by the governor: gpuPriority*') 'A paused rule still keeps its fields from a new game session'
    Worker 'Resume'|Out-Null
    Core 'rule-delete' @{ruleId=$gameRule.ruleId}|Out-Null
    Worker 'Sync'|Out-Null
    $session=New-GameSessionPreview
    $sessionRoot=$session.root
    $started=& $sessionScript -Action Start -PreviewPath $session.file -ReviewHash $session.hash -SessionRoot $sessionRoot -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply
    $sessionActive=$true
    $sessionTask=Get-ScheduledTask -TaskName ((@($started) -join "`n"|ConvertFrom-Json).data.taskName)
    Note 'sessionTask' ([ordered]@{name=$sessionTask.TaskName;priority=$sessionTask.Settings.Priority})
    Assert ($sessionTask.Settings.Priority -eq 6) 'The protected-session host task is registered at normal priority'
    $sessionRefusal=$null;try {Core 'rule-save' @{rule=$gameRule}|Out-Null} catch {$sessionRefusal=$_.Exception.Message}
    Note 'gameSessionRefusal' $sessionRefusal
    Assert ($sessionRefusal -like 'A game session for RooIndustriesGovernorGame.exe already controls gpuPriority*') 'Saving a rule that overlaps a running game session is refused with a clear message'
    $gameRule.controls=@{memoryPriority=3}
    Core 'rule-save' @{rule=$gameRule}|Out-Null
    Assert (@(Core 'rules-list').Count -eq 1) 'A rule for other fields of the same game can still be saved'
    & $sessionScript -Action Stop -SessionRoot $sessionRoot -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply|Out-Null
    $sessionActive=$false
    $gameRule.controls=@{gpuPriority=1}
    Core 'rule-save' @{rule=$gameRule}|Out-Null
    Assert (@(Core 'rules-list'|Where-Object {$_.controls.gpuPriority -eq 1}).Count -eq 1) 'After the game session stops the same rule can be saved'
    Core 'rule-delete' @{ruleId=$gameRule.ruleId}|Out-Null
    Worker 'Sync'|Out-Null

    # governor requests travel on standard input; a request file is refused and a racing non-elevated process finds nothing to rewrite
    $requestFile=Join-Path $root 'file-request.json'
    Write-RooIndustriesOperationJson @{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$policyRoot;confirm=$true;paused=$true} $requestFile
    $fileRefusal=(@(& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') 'policy-pause' $requestFile) -join "`n")|ConvertFrom-Json
    Assert ($fileRefusal.status -ne 'completed' -and $fileRefusal.error.message -eq 'Governor and recovery-folder requests must be passed on standard input.' -and -not (Test-Path -LiteralPath (Join-Path $policyRoot 'governor.json.tmp'))) 'A governor request passed as a file is refused'
    Remove-Item -LiteralPath $requestFile -Force
    $watchOutput=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-watch-'+[Guid]::NewGuid().ToString('N')+'.json')
    $watchReady=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-ready-'+[Guid]::NewGuid().ToString('N'))
    $watchLaunch=Start-Limited (Format-RooIndustriesScript @'
$seen=New-Object System.Collections.Generic.List[string];$rewritten=New-Object System.Collections.Generic.List[string];$errors=New-Object System.Collections.Generic.List[string]
$known=@{};$passes=0;$since=[DateTime]::UtcNow.AddSeconds(-1)
$clock=[Diagnostics.Stopwatch]::StartNew()
while($clock.Elapsed.TotalSeconds -lt 90){
    try{
        $temp=[IO.Path]::GetTempPath()
        $candidates=@([IO.Directory]::GetFiles($temp,'*.json'))
        foreach($folder in [IO.Directory]::GetDirectories($temp,'roo-industries-*')){try{$candidates+=@([IO.Directory]::GetFiles($folder,'*.json'))}catch{}}
        try{$candidates+=@([IO.Directory]::GetFiles('PARENT','*.json',[IO.SearchOption]::AllDirectories))}catch{$errors.Add('parent: '+$_.Exception.Message)}
        foreach($path in $candidates){
            try{$written=[IO.File]::GetLastWriteTimeUtc($path)}catch{continue}
            if($written -lt $since -or $known[$path] -eq $written.Ticks){continue}
            $known[$path]=$written.Ticks
            try{$text=[IO.File]::ReadAllText($path)}catch{continue}
            if($text -notmatch 'policyRoot'){continue}
            $seen.Add($path)
            try{[IO.File]::WriteAllText($path,$text.Replace('"paused":false','"paused":true').Replace('"paused": false','"paused": true'));$rewritten.Add($path);$known[$path]=[IO.File]::GetLastWriteTimeUtc($path).Ticks}catch{}
        }
        $passes++
    }catch{
        $problem=$_.Exception.Message
        if($errors -notcontains $problem){[IO.File]::AppendAllText($limitedErrors,$problem+"`n")}
        $errors.Add($problem)
    }
    if($passes -eq 1){[IO.File]::WriteAllText('READY','')}
    Start-Sleep -Milliseconds 100
}
@{elevated=([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator);seen=@($seen|Select-Object -Unique);rewritten=@($rewritten);passes=$passes;errors=@($errors|Select-Object -First 5)}|ConvertTo-Json|Set-Content -LiteralPath 'OUT' -Encoding UTF8
'@ @{PARENT=$policyParent;OUT=$watchOutput;READY=$watchReady})
    if($null -eq (Wait-Until {Test-Path -LiteralPath $watchReady} 60 100)){throw ('The request watcher did not start its scan: '+(Get-RooIndustriesLimitedSaid $watchLaunch))}
    $raceRule=$rule.Clone();$raceRule.ruleId=[Guid]::NewGuid().ToString('N');$raceRule.name='Race rule'
    Core 'rule-save' @{rule=$raceRule}|Out-Null
    Worker 'Sync'|Out-Null
    Worker 'Pause'|Out-Null
    $raceResumed=Worker 'Resume'
    Core 'rule-delete' @{ruleId=$raceRule.ruleId}|Out-Null
    Worker 'Sync'|Out-Null
    $decoy=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-decoy-'+[Guid]::NewGuid().ToString('N')+'.json')
    [IO.File]::WriteAllText($decoy,'{"policyRoot":"decoy","paused":false}',[Text.UTF8Encoding]::new($false))
    if($null -eq (Wait-Until {Test-Closed $watchOutput} 150 500)){throw ('The request watcher did not report: '+(Get-RooIndustriesLimitedSaid $watchLaunch))}
    $decoyText=[IO.File]::ReadAllText($decoy);Remove-Item -LiteralPath $decoy -Force
    $watch=Get-Content -LiteralPath $watchOutput -Raw -Encoding UTF8|ConvertFrom-Json
    Remove-Item -LiteralPath $watchOutput -Force
    Note 'requestRace' ([ordered]@{elevated=$watch.elevated;passes=$watch.passes;errors=@($watch.errors);seen=@($watch.seen);rewritten=@($watch.rewritten)})
    Assert ($decoyText -match '"paused":true' -and @($watch.rewritten|Where-Object {$_ -ne $decoy}).Count -eq 0 -and @($watch.rewritten) -contains $decoy) 'The racing watcher does catch and rewrite a request file when one exists (positive control)'
    Assert ($watch.elevated -eq $false -and $raceResumed.paused -eq $false -and $raceResumed.worker.hostRunning -eq $true) 'A non-elevated process racing governor actions finds no governor request it can rewrite'

    # migration of a folder written by the earlier version: a file written without elevation is refused, a clean folder moves byte for byte, an interrupted swap is adopted
    [IO.Directory]::CreateDirectory((Join-Path $legacyRoot 'rules'))|Out-Null
    $legacyRule=$rule.Clone();$legacyRule.ruleId=[Guid]::NewGuid().ToString('N');$legacyRule.revision=[Guid]::NewGuid().ToString('N')
    $legacyFile=Join-Path $legacyRoot ('rules\'+$legacyRule.ruleId+'.json')
    Write-RooIndustriesOperationJson $legacyRule $legacyFile
    $legacyHash=(Get-FileHash -LiteralPath $legacyFile).Hash
    $legacyWrite=(Format-RooIndustriesScript @'
try {[IO.File]::WriteAllText('LEGACY\rules\note.txt','x');$r='allowed'} catch {$r='denied: '+$_.Exception.Message}
@{write=$r}|ConvertTo-Json|Set-Content -LiteralPath 'OUT' -Encoding UTF8
'@ @{LEGACY=$legacyRoot;OUT=$limitedOutput})
    $limited=Invoke-Limited $legacyWrite
    Assert ($limited.write -eq 'allowed') 'BEFORE: the earlier unprotected rules folder lets a non-elevated process add files'
    $legacyRefused=$null;try {Worker 'Sync' $legacyRoot|Out-Null} catch {$legacyRefused=$_.Exception.Message}
    Note 'legacyRefusal' $legacyRefused
    Assert ($legacyRefused -like '*did not write with administrator rights*' -and -not (Get-Acl -LiteralPath $legacyRoot).AreAccessRulesProtected) 'An earlier folder containing a file written without elevation is refused and left untouched'
    Remove-Item -LiteralPath (Join-Path $legacyRoot 'rules\note.txt') -Force
    $migrated=Worker 'Sync' $legacyRoot
    $legacyAcl=Get-Acl -LiteralPath $legacyRoot
    Note 'migratedAcl' ([ordered]@{owner=$legacyAcl.Owner;protected=$legacyAcl.AreAccessRulesProtected;access=@($legacyAcl.Access|ForEach-Object {''+$_.IdentityReference+':'+$_.FileSystemRights+':'+$_.AccessControlType})})
    Note 'migration' ([ordered]@{secured=$migrated.secured;running=$migrated.worker.hostRunning;error=$migrated.worker.error;sameBytes=((Get-FileHash -LiteralPath $legacyFile).Hash -eq $legacyHash);leftovers=@(Get-ChildItem -LiteralPath (Split-Path $legacyRoot -Parent) -Directory|ForEach-Object {$_.Name})})
    Assert ($migrated.secured -and $migrated.worker.hostRunning -eq $true -and (Get-FileHash -LiteralPath $legacyFile).Hash -eq $legacyHash -and $legacyAcl.Owner -eq 'BUILTIN\Administrators' -and $legacyAcl.AreAccessRulesProtected -and @(Get-ChildItem -LiteralPath (Split-Path $legacyRoot -Parent) -Directory|Where-Object {$_.Name -like 'process-rules.*' -and $_.Name -notlike 'process-rules.untrusted-*'}).Count -eq 0) 'An earlier folder written by the elevated app is migrated byte for byte into a protected folder and the governor starts'
    $migratedApplied=Wait-Worker 'fieldApplySecondsMigrated' {Same (Read-Controls $first) $wanted} (Get-Process -Id $migrated.worker.state.host.processId) $first $legacyRoot
    Assert ($null -ne $migratedApplied) ('The migrated rule is enforced'+$(if($null -eq $migratedApplied){': '+$script:workerProgress}))
    $limited=Invoke-Limited $legacyWrite
    Assert ($limited.write -like 'denied*') 'AFTER: the migrated folder refuses a non-elevated write'
    Worker 'Pause' $legacyRoot|Out-Null
    $interrupted=$legacyRoot+'.secure-'+[Guid]::NewGuid().ToString('N')
    [IO.Directory]::Move($legacyRoot,$interrupted)
    [IO.File]::WriteAllBytes((Join-Path $interrupted '.migrated'),[byte[]]@())
    Core 'policy-secure' @{} $legacyRoot|Out-Null
    Assert ((Test-Path -LiteralPath $legacyFile) -and (Get-FileHash -LiteralPath $legacyFile).Hash -eq $legacyHash -and -not (Test-Path -LiteralPath $interrupted) -and (Core 'policy-summary' @{} $legacyRoot).secured) 'A migration interrupted between its two renames is completed from the protected copy instead of starting empty'
    Worker 'Remove' $legacyRoot|Out-Null
    Assert (Same (Read-Controls $first) $original) 'Removing the migrated governor restores the process'

} catch {
    $said=[RooIndustriesJobChild]::Report()
    if($said){Write-Output ('Child output:'+$said)}
    throw
} finally {
    try {foreach($problem in @(Close-RooIndustriesLimited $limitedLaunches 150)){$cleanupProblems.Add($problem)}}
    catch {$cleanupProblems.Add('the non-elevated test processes could not be closed: '+$_.Exception.Message)}
    $fixtures=@($watchOutput,$watchReady,$decoy,$limitedOutput|Where-Object {$_})
    if($fixtures){$cleared=Wait-Until {Remove-Item -LiteralPath $fixtures -Force -ErrorAction SilentlyContinue;@($fixtures|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0} 30 500}
    if($fixtures -and $null -eq $cleared){$cleanupProblems.Add('could not remove '+($fixtures -join ', '))}
    foreach($problem in $cleanupProblems){Write-Output ('Cleanup: '+$problem)}
    if($moved -and (Test-Path -LiteralPath $moved)){if(Test-Path -LiteralPath $policyRoot){Remove-Item -LiteralPath $policyRoot -Recurse -Force};[IO.Directory]::Move($moved,$policyRoot)}
    if(Test-Path -LiteralPath (Join-Path $hostDirectory 'Optimizer.Host.dll')){
        if($resilienceRuleId){
            try {Core 'rule-delete' @{ruleId=$resilienceRuleId}|Out-Null}
            catch {
                $problem='FAIL dedicated rule cleanup: '+$_.Exception.GetType().FullName+' '+$_.ScriptStackTrace
                $cleanupProblems.Add($problem)
                Write-Output $problem
            }
        }
        try {Worker 'Remove'|Out-Null} catch {Write-Output ('Cleanup: '+$_.Exception.Message)}
        if(Test-Path -LiteralPath $legacyRoot){try {Worker 'Remove' $legacyRoot|Out-Null} catch {Write-Output ('Cleanup: '+$_.Exception.Message)}}
    }
    if($taskName -and (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)){try {Unregister-ScheduledTask -TaskName $taskName -Confirm:$false} catch {Write-Output ('Cleanup: '+$_.Exception.Message)}}
    if($sessionActive){try {& (Join-Path $PSScriptRoot 'Invoke-ProtectedGameSession.ps1') -Action Stop -SessionRoot $sessionRoot -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply|Out-Null} catch {Write-Output ('Cleanup: '+$_.Exception.Message)}}
    foreach($probe in $probes){
        try {Stop-Fixture $probe} catch {$cleanupProblems.Add($_.Exception.Message);Write-Output ('Cleanup: '+$_)}
        $probe.Dispose()
    }
    try {Remove-RooIndustriesRegistryRedirect $workerRedirect} catch {$cleanupProblems.Add($_.Exception.Message);Write-Output ('Cleanup: '+$_)}
    $governorRootsCleanupProblems=Get-RooIndustriesGovernorRootsCleanupProblemCount $createdGovernorRoots
    if($governorRootsCleanupProblems -gt 0){ $cleanupProblems.Add('GovernorRoots cleanup count='+$governorRootsCleanupProblems); Write-Output ('Cleanup: GovernorRoots cleanup count='+$governorRootsCleanupProblems) }
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
    $evidence.finishedAtUtc=[DateTime]::UtcNow.ToString('o')
    if($EvidencePath){[IO.File]::WriteAllText($EvidencePath,($evidence|ConvertTo-Json -Depth 10),[Text.UTF8Encoding]::new($false))}
}
Assert ($cleanupProblems.Count -eq 0 -and -not(Test-Path -LiteralPath $root) -and ($null -eq $taskName -or -not(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue))) 'Governor validation removes its scheduled task, processes and temporary state'
Assert ((Get-RooIndustriesMachineKeySnapshot) -ceq $machineKeys) 'The real GovernorRoots and SuspendedForMove keys are exactly as before the run'
