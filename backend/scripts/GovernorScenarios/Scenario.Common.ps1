$OutputEncoding=[Text.UTF8Encoding]::new($false)

function Assert([bool]$Condition,[string]$Message){
    $script:current.checks.Add([pscustomobject]@{passed=$Condition;check=$Message;atUtc=[DateTime]::UtcNow.ToString('o')})
    if(-not $Condition){
        if($script:continueAfterFailure){$script:current.passed=$false;Write-Output ('FAIL '+$Message);return}
        throw ('FAIL '+$Message)
    }
    Write-Output ('PASS '+$Message)
}

function Note([string]$Name,$Value){$script:current.measurements[$Name]=$Value;Write-Output ('MEASURE '+$Name+' = '+($Value|ConvertTo-Json -Compress -Depth 8))}

function Core([string]$CoreAction,[hashtable]$Values=@{},[string]$Folder=$script:policyRoot){
    $request=@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$Folder;confirm=$true}
    foreach($key in $Values.Keys){$request[$key]=$Values[$key]}
    $result=(@(($request|ConvertTo-Json -Depth 32 -Compress)|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') $CoreAction '-') -join "`n")|ConvertFrom-Json
    if($LASTEXITCODE -ne 0 -or $result.status -ne 'completed'){throw $result.error.message}
    return $result.data
}

function Worker([string]$WorkerAction,[string]$Folder=$script:policyRoot){
    $text=@(& (Join-Path $scriptsRoot 'Invoke-ProcessPolicyWorker.ps1') -Action $WorkerAction -PolicyRoot $Folder -DotNetPath $DotNetPath -HostDirectory $hostDirectory -ConfirmApply) -join "`n"
    $result=$text|ConvertFrom-Json
    if($result.status -ne 'completed'){throw ('Governor '+$WorkerAction+' failed: '+(@($result.errors|ForEach-Object {$_.message}) -join '; '))}
    if($result.data.taskName -and -not (Test-Listed $script:tasks $result.data.taskName)){$script:tasks.Add($result.data.taskName)}
    if(-not (Test-Listed $script:roots $Folder)){$script:roots.Add($Folder)}
    return $result.data
}

function Wait-Until([scriptblock]$Condition,[double]$Seconds,[int]$PollMilliseconds=100){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true){
        $met=$false;try {$met=[bool](& $Condition)} catch {}
        if($met){return $clock.Elapsed.TotalSeconds}
        if($clock.Elapsed.TotalSeconds -ge $Seconds){return $null}
        Start-Sleep -Milliseconds $PollMilliseconds
    }
}

function Same($Left,$Right){return Test-Exact ($Left|ConvertTo-Json -Depth 8 -Compress) ($Right|ConvertTo-Json -Depth 8 -Compress)}

function Test-SameText($Left,$Right){
    if($null -eq $Left -or $null -eq $Right){return $null -eq $Left -and $null -eq $Right}
    return [string]::Equals([string]$Left,[string]$Right,[StringComparison]::OrdinalIgnoreCase)
}

function Test-Exact($Left,$Right){
    if($null -eq $Left -or $null -eq $Right){return $null -eq $Left -and $null -eq $Right}
    return [string]::Equals([string]$Left,[string]$Right,[StringComparison]::Ordinal)
}

function Test-FullPath([string]$Path){return $Path -cmatch '^([A-Za-z]:[\\/]|\\\\)'}

function Test-SamePath([string]$Left,[string]$Right){
    return (Test-FullPath $Left) -and (Test-FullPath $Right) -and (Test-SameText $Left $Right)
}

function Test-HasText([string]$Text,[string]$Part){return [bool]$Text -and $Text.IndexOf($Part,[StringComparison]::OrdinalIgnoreCase) -ge 0}

function Test-Listed($List,$Value,[switch]$Exact){
    return @($List|Where-Object {if($Exact){Test-Exact $_ $Value}else{Test-SameText $_ $Value}}).Count -gt 0
}

function Read-GovernorRecords([string]$Folder=$script:policyRoot){
    $read=Core 'governor-log-read' @{} $Folder
    $records=@($read.records|ForEach-Object {if($_ -match '^\S+ ([^:]+): (\{.*\})$'){[pscustomobject]@{kind=$Matches[1];line=$_;data=($Matches[2]|ConvertFrom-Json)}}})
    $raw=@(@('governor.log.1','governor.log')|ForEach-Object {Join-Path $Folder ('logs\'+$_)}|Where-Object {Test-Path -LiteralPath $_}|ForEach-Object {
        $stream=[IO.FileStream]::new($_,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {[IO.StreamReader]::new($stream).ReadToEnd()} finally {$stream.Dispose()}})
    return [pscustomobject]@{leftOut=$read.leftOut;records=$records;text=($raw -join "`n");exceptions=@($read.exceptions);reasons=@($read.reasons);shapes=$read.shapes}
}

function Get-GovernorRecords($Read,[string]$Kind){return @($Read.records|Where-Object {$_.kind -eq $Kind}|ForEach-Object {$_.data})}

function Add-GovernorLogText($Value,$Shape,$Texts,[string]$Path){
    if($Value -is [string]){$fixed=$Shape[$Path];if(-not ($(if($fixed -is [string]){$Value -cmatch '^\d+$'}else{@($fixed) -ccontains $Value}))){$Texts.Add($Value)}}
    elseif($Value -is [Management.Automation.PSCustomObject]){
        $map=$Shape.ContainsKey($Path+'.*')
        foreach($property in $Value.PSObject.Properties){
            $child=if($map){$Path+'.*'}elseif($Path){$Path+'.'+$property.Name}else{$property.Name}
            if(-not ($(if($map){@($Shape[$Path]) -ccontains $property.Name}else{$Shape.ContainsKey($child)}))){$Texts.Add($property.Name)}
            Add-GovernorLogText $property.Value $Shape $Texts $child}}
    elseif($Value -is [array]){foreach($item in $Value){Add-GovernorLogText $item $Shape $Texts $Path}}
}

function Assert-GovernorLogSafe($Read,[string[]]$Private){
    Assert ($Read.leftOut -eq 0 -and @($Read.records).Count -gt 0) 'Every governor log line parses in full as a known record'
    $shapes=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach($kind in $Read.shapes.PSObject.Properties){
        $shapes[$kind.Name]=New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        foreach($field in $kind.Value.PSObject.Properties){$shapes[$kind.Name][$field.Name]=$field.Value}}
    $kinds=@($Read.records|ForEach-Object {$_.kind+': '}|Sort-Object -Unique)
    $texts=New-Object System.Collections.Generic.List[string]
    foreach($line in @($Read.text -split "`r?`n"|Where-Object {$_})){
        $rest=$line -creplace '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{7}Z ',''
        $kind=@($kinds|Where-Object {$rest.StartsWith($_,[StringComparison]::Ordinal)})[0]
        $data=$null
        if($kind){try {$data=$rest.Substring($kind.Length)|ConvertFrom-Json -ErrorAction Stop} catch {}}
        if($data -is [Management.Automation.PSCustomObject]){Add-GovernorLogText $data $shapes[$kind.Substring(0,$kind.Length-2)] $texts '';continue}
        if($kind){$rest=$rest.Substring($kind.Length)}
        $texts.Add($rest)
        $texts.Add([regex]::Replace($rest,'\\u([0-9A-Fa-f]{4})',{param($match) [string][char][Convert]::ToInt32($match.Groups[1].Value,16)}))
    }
    $found=@(@($Private)+@($env:COMPUTERNAME,$env:USERPROFILE,$env:USERNAME)|Where-Object {$_}|Where-Object {$name=[string]$_
        $pattern='(?<![\p{L}\p{N}])('+[regex]::Escape($name)+'|'+[regex]::Escape((ConvertTo-Json $name -Compress).Trim('"'))+')(?![\p{L}\p{N}])'
        @($texts|Where-Object {$_ -match $pattern}).Count -gt 0})
    Assert ($found.Count -eq 0) ('The governor log holds no path, file or rule name, PC name or profile'+$(if($found.Count -gt 0){': '+($found -join ', ')}))
}

function Test-InOneEntry([string]$Text,[string]$First,[string]$Then){
    foreach($entry in @($Text -split "`r?`n")){
        $at=$entry.IndexOf($First,[StringComparison]::OrdinalIgnoreCase)
        if($at -ge 0 -and $entry.IndexOf($Then,$at+$First.Length,[StringComparison]::OrdinalIgnoreCase) -ge 0){return $true}
    }
    return $false
}

function Initialize-ScenarioFixtures {
    [Diagnostics.Process]::EnterDebugMode()
    [IO.Directory]::CreateDirectory($probeDirectory)|Out-Null
    Add-Type -TypeDefinition 'public static class RooIndustriesGovernorScenarioProbe { public static void Main(string[] args) { System.Threading.Thread.Sleep(System.TimeSpan.FromSeconds(args.Length > 0 ? int.Parse(args[0]) : 600)); } }' -OutputAssembly (Join-Path $probeDirectory 'RooIndustriesGovernorProbe.exe') -OutputType ConsoleApplication
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Security.Principal; using System.Threading;
public static class RooIndustriesGovernorScenarioFixture {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Trustee { public IntPtr Multiple; public int Operation; public int Form; public int Type; public IntPtr Name; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Access { public uint Permissions; public int Mode; public uint Inheritance; public Trustee Trustee; }
    [DllImport("advapi32.dll")] static extern uint GetSecurityInfo(IntPtr handle, int type, int info, IntPtr owner, IntPtr group, out IntPtr dacl, IntPtr sacl, out IntPtr descriptor);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern uint SetEntriesInAcl(int count, ref Access entries, IntPtr old, out IntPtr acl);
    [DllImport("advapi32.dll")] static extern uint SetSecurityInfo(IntPtr handle, int type, int info, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    public static void Main(string[] args) {
        Thread.Sleep(TimeSpan.FromSeconds(int.Parse(args[0])));
        var mask = Convert.ToUInt32(args[1], 16); var lift = int.Parse(args[2]); var life = int.Parse(args[3]);
        var sid = WindowsIdentity.GetCurrent().User; var bytes = new byte[sid.BinaryLength]; sid.GetBinaryForm(bytes, 0);
        var pointer = Marshal.AllocHGlobal(bytes.Length); Marshal.Copy(bytes, 0, pointer, bytes.Length);
        IntPtr dacl, descriptor, updated;
        if (GetSecurityInfo(GetCurrentProcess(), 6, 4, IntPtr.Zero, IntPtr.Zero, out dacl, IntPtr.Zero, out descriptor) != 0) Environment.Exit(3);
        var entry = new Access { Permissions = mask, Mode = 3, Inheritance = 0, Trustee = new Trustee { Form = 0, Type = 1, Name = pointer } };
        if (SetEntriesInAcl(1, ref entry, dacl, out updated) != 0 || SetSecurityInfo(GetCurrentProcess(), 6, 4, IntPtr.Zero, IntPtr.Zero, updated, IntPtr.Zero) != 0) Environment.Exit(4);
        var watch = System.Diagnostics.Stopwatch.StartNew();
        if (lift > 0) { Thread.Sleep(TimeSpan.FromSeconds(lift)); if (SetSecurityInfo(GetCurrentProcess(), 6, 4, IntPtr.Zero, IntPtr.Zero, dacl, IntPtr.Zero) != 0) Environment.Exit(5); }
        var rest = TimeSpan.FromSeconds(life) - watch.Elapsed; if (rest > TimeSpan.Zero) Thread.Sleep(rest);
    }
}
'@ -OutputAssembly (Join-Path $probeDirectory 'RooIndustriesGovernorFixture.exe') -OutputType ConsoleApplication
    if(-not ('RooIndustriesGovernorScenarioOracle' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
public static class RooIndustriesGovernorScenarioOracle {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Startup { public int Size; public string Reserved, Desktop, Title; public uint X, Y, XSize, YSize, XCount, YCount, Fill, Flags; public ushort Show, ReservedSize; public IntPtr ReservedData, Input, Output, Error; }
    [StructLayout(LayoutKind.Sequential)] struct CreatedProcess { public IntPtr Process, Thread; public uint ProcessId, ThreadId; }
    [StructLayout(LayoutKind.Sequential)] struct Throttling { public uint Version, ControlMask, StateMask; }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool CreateProcess(string path, StringBuilder command, IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags, IntPtr environment, string directory, ref Startup startup, out CreatedProcess created);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateProcess(IntPtr process, uint exit);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessTimes(IntPtr process, out long created, out long exited, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint GetPriorityClass(IntPtr process);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessInformation(IntPtr process, int kind, out uint value, uint size);
    [DllImport("kernel32.dll", SetLastError=true, EntryPoint="GetProcessInformation")] static extern bool GetThrottling(IntPtr process, int kind, ref Throttling value, uint size);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetProcessInformation(IntPtr process, int kind, ref uint value, uint size);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessPriorityBoost(IntPtr process, out bool disabled);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessDefaultCpuSets(IntPtr process, uint[] ids, uint count, out uint required);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process, int kind, out int value, int size, IntPtr length);
    [DllImport("ntdll.dll")] static extern int NtSetInformationProcess(IntPtr process, int kind, ref int value, int size);
    [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr process);
    [DllImport("gdi32.dll")] static extern int D3DKMTGetProcessSchedulingPriorityClass(IntPtr process, out int value);
    public static Process Start(string path, string arguments) {
        var startup = new Startup { Size = Marshal.SizeOf(typeof(Startup)) };
        CreatedProcess created;
        if (!CreateProcess(path, new StringBuilder("\"" + path + "\" " + arguments), IntPtr.Zero, IntPtr.Zero, false, 0x08000024, IntPtr.Zero, null, ref startup, out created)) throw new System.ComponentModel.Win32Exception();
        Process process = null;
        bool transferred = false;
        try {
            process = Process.GetProcessById((int)created.ProcessId);
            long nativeTime, heldTime, exitTime, kernelTime, userTime;
            if (!GetProcessTimes(created.Process, out nativeTime, out exitTime, out kernelTime, out userTime) || !GetProcessTimes(process.Handle, out heldTime, out exitTime, out kernelTime, out userTime)) throw new System.ComponentModel.Win32Exception();
            if (nativeTime != heldTime) throw new InvalidOperationException("Fixture creation identity changed.");
            SetIo(created.Process, 2);
            SetMemory(created.Process, 5);
            var cpu = GetPriorityClass(created.Process); var io = Io(created.Process); var memory = Memory(created.Process);
            if (cpu != 32 || io != 2 || memory != 5) throw new InvalidOperationException("Fixture baseline could not be confirmed: CPU=" + cpu + ", I/O=" + io + ", memory=" + memory + ".");
            if (ResumeThread(created.Thread) != 1) throw new System.ComponentModel.Win32Exception();
            transferred = true;
            return process;
        } catch {
            if (!TerminateProcess(created.Process, 1) || WaitForSingleObject(created.Process, 10000) != 0) throw new InvalidOperationException("Fixture initialization failed and its exact creation handle could not stop it.");
            throw;
        } finally {
            CloseHandle(created.Thread);
            CloseHandle(created.Process);
            if (!transferred && process != null) process.Dispose();
        }
    }
    public static uint Memory(IntPtr p) { uint v; if(!GetProcessInformation(p,0,out v,4)) throw new System.ComponentModel.Win32Exception(); return v; }
    public static void SetMemory(IntPtr p, uint v) { if(!SetProcessInformation(p,0,ref v,4)) throw new System.ComponentModel.Win32Exception(); }
    public static string Qos(IntPtr p) { var t=new Throttling{Version=1}; if(!GetThrottling(p,4,ref t,12)) throw new System.ComponentModel.Win32Exception(); return (t.ControlMask&1)==0?"systemManaged":(t.StateMask&1)!=0?"eco":"high"; }
    public static bool BoostDisabled(IntPtr p) { bool d; if(!GetProcessPriorityBoost(p,out d)) throw new System.ComponentModel.Win32Exception(); return d; }
    public static string CpuSets(IntPtr p) { uint n; GetProcessDefaultCpuSets(p,null,0,out n); var ids=new uint[n]; if(n>0 && !GetProcessDefaultCpuSets(p,ids,n,out n)) throw new System.ComponentModel.Win32Exception(); return string.Join(",",ids); }
    public static int Io(IntPtr p) { int v; int s=NtQueryInformationProcess(p,33,out v,4,IntPtr.Zero); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); return v; }
    public static void SetIo(IntPtr p, int v) { int s=NtSetInformationProcess(p,33,ref v,4); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); }
    public static int Gpu(IntPtr p) { int v; int s=D3DKMTGetProcessSchedulingPriorityClass(p,out v); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); return v; }
    public static void Suspend(IntPtr p) { int s=NtSuspendProcess(p); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); }
    public static void Resume(IntPtr p) { int s=NtResumeProcess(p); if(s!=0) throw new InvalidOperationException("NTSTATUS "+s); }
    public static long Created(IntPtr p) { long c, e, k, u; if(!GetProcessTimes(p,out c,out e,out k,out u)) throw new System.ComponentModel.Win32Exception(); return c; }
}
'@
    }
}

function Remove-ScenarioTree([string]$Path){
    if(-not (Test-Path -LiteralPath $Path)){return}
    & cmd.exe /d /c ('rd /s /q "\\?\'+$Path+'"') 2>&1|Out-Null
}

function Enter-Scenario([string]$Name){
    $script:claimsProfile=$null;$script:claimsLocal=$null;$script:claimsData=$null;$script:claimsRules=$null
    $script:scenarioRoot=Join-Path $work ($Name+'-'+[Guid]::NewGuid().ToString('N').Substring(0,8))
    $script:policyParent=Join-Path $script:scenarioRoot 'data'
    $script:policyRoot=Join-Path $script:policyParent 'process-rules'
    $script:probes=New-Object System.Collections.Generic.List[object]
    $script:roots=New-Object System.Collections.Generic.List[string]
    $script:tasks=New-Object System.Collections.Generic.List[string]
    $script:cleanups=New-Object System.Collections.Generic.List[scriptblock]
    [IO.Directory]::CreateDirectory($script:scenarioRoot)|Out-Null
    $scenarioAcl=(Get-Item -LiteralPath $script:scenarioRoot).GetAccessControl()
    $scenarioAcl.SetAccessRuleProtection($true,$true)
    $scenarioAcl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $scenarioAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'Modify','ContainerInherit,ObjectInherit','None','Allow'))
    (Get-Item -LiteralPath $script:scenarioRoot).SetAccessControl($scenarioAcl)
    [IO.Directory]::CreateDirectory($script:policyParent)|Out-Null
}

function Exit-Scenario {
    $problems=New-Object System.Collections.Generic.List[string]
    for($index=$script:cleanups.Count-1;$index -ge 0;$index--){try {& $script:cleanups[$index]} catch {$problems.Add($_.Exception.Message)}}
    foreach($variable in @(Get-ChildItem Env: | Where-Object {$_.Name.StartsWith('ROO_INDUSTRIES_TEST_',[StringComparison]::OrdinalIgnoreCase)})){Remove-Item -LiteralPath ('Env:\'+$variable.Name)}
    foreach($folder in $script:roots){
        if(Test-Path -LiteralPath (Join-Path $folder 'rules')){try {Worker 'Remove' $folder|Out-Null} catch {$problems.Add('Remove '+$folder+': '+$_.Exception.Message)}}
    }
    foreach($task in $script:tasks){if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue;Unregister-ScheduledTask -TaskName $task -Confirm:$false}}
    foreach($probe in $script:probes){try {if(-not $probe.HasExited){$probe.Kill()};$probe.WaitForExit(10000)|Out-Null;$probe.Dispose()} catch {}}
    $markerPrefix=[IO.Path]::GetFullPath($script:scenarioRoot).TrimEnd('\').ToUpperInvariant()+'\'
    foreach($process in @(Get-CimInstance Win32_Process|Where-Object {Test-HasText $_.CommandLine $script:scenarioRoot})){
        $owned=$null
        try {
            try {$owned=Get-Process -Id $process.ProcessId -ErrorAction Stop}
            catch {if($_.FullyQualifiedErrorId -cne 'NoProcessFoundForGivenId,Microsoft.PowerShell.Commands.GetProcessCommand'){throw};continue}
            $null=$owned.Handle
            if([Math]::Abs(($owned.StartTime.ToUniversalTime()-$process.CreationDate.ToUniversalTime()).Ticks) -ge 10){throw 'Fixture process creation identity changed; retained'}
            if(-not $owned.HasExited){$owned.Kill();$owned.WaitForExit(10000)|Out-Null}
        } catch {$problems.Add('Fixture process cleanup: '+$_.Exception.Message)}
        finally {if($owned){$owned.Dispose()}}
    }
    Start-Sleep -Milliseconds 500
    $markers=Get-Item -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots' -ErrorAction SilentlyContinue
    if($markers){foreach($name in @($markers.GetValueNames()|Where-Object {$_.StartsWith($markerPrefix,[StringComparison]::Ordinal)})){Remove-ItemProperty -LiteralPath $markers.PSPath -Name $name}}
    for($attempt=0;$attempt -lt 20 -and (Test-Path -LiteralPath $script:scenarioRoot);$attempt++){
        try {Remove-Item -LiteralPath $script:scenarioRoot -Recurse -Force -ErrorAction Stop} catch {Remove-ScenarioTree $script:scenarioRoot;Start-Sleep -Milliseconds 500}
    }
    if(Test-Path -LiteralPath $script:scenarioRoot){$problems.Add('The scenario folder could not be removed: '+$script:scenarioRoot)}
    if($problems.Count -gt 0){throw ($problems -join '; ')}
}

function Copy-Probe([string]$Name='RooIndustriesGovernorProbe.exe',[string]$Folder='probes',[string]$Source='RooIndustriesGovernorProbe.exe'){
    $directory=Join-Path $script:scenarioRoot $Folder
    [IO.Directory]::CreateDirectory($directory)|Out-Null
    $path=Join-Path $directory $Name
    Copy-Item -LiteralPath (Join-Path $probeDirectory $Source) -Destination $path -Force
    return $path
}

function Start-Probe([string]$Path,[string]$Arguments='3600',[switch]$NoWait){
    $process=[RooIndustriesGovernorScenarioOracle]::Start($Path,$Arguments)
    $script:probes.Add($process)
    if(-not $NoWait -and $null -eq (Wait-Until {$null -ne (Read-Controls $process)} 10)){throw 'Fixture controls were not observable within ten seconds.'}
    return $process
}

function Read-Controls([Diagnostics.Process]$Process){
    $Process.Refresh()
    return [ordered]@{cpuPriority=[string]$Process.PriorityClass;affinity=('0x{0:X}' -f [int64]$Process.ProcessorAffinity);cpuSets=[RooIndustriesGovernorScenarioOracle]::CpuSets($Process.Handle)
        ioPriority=[RooIndustriesGovernorScenarioOracle]::Io($Process.Handle);gpuPriority=[RooIndustriesGovernorScenarioOracle]::Gpu($Process.Handle);memoryPriority=[RooIndustriesGovernorScenarioOracle]::Memory($Process.Handle)
        executionQoS=[RooIndustriesGovernorScenarioOracle]::Qos($Process.Handle);priorityBoostDisabled=[RooIndustriesGovernorScenarioOracle]::BoostDisabled($Process.Handle)}
}

function Read-Field([Diagnostics.Process]$Process,[string]$Field){
    $Process.Refresh()
    $handle=$Process.Handle
    switch($Field){
        'cpuPriority' {return [string]$Process.PriorityClass}
        'affinity' {return ('0x{0:X}' -f [int64]$Process.ProcessorAffinity)}
        'cpuSets' {return [RooIndustriesGovernorScenarioOracle]::CpuSets($handle)}
        'ioPriority' {return [RooIndustriesGovernorScenarioOracle]::Io($handle)}
        'gpuPriority' {return [RooIndustriesGovernorScenarioOracle]::Gpu($handle)}
        'memoryPriority' {return [RooIndustriesGovernorScenarioOracle]::Memory($handle)}
        'executionQoS' {return [RooIndustriesGovernorScenarioOracle]::Qos($handle)}
        'priorityBoostDisabled' {return [RooIndustriesGovernorScenarioOracle]::BoostDisabled($handle)}
        default {throw ('Read-Field does not know '+$Field)}
    }
}

function Set-Field([Diagnostics.Process]$Process,[string]$Field,$Value){
    switch($Field){
        'cpuPriority' {$Process.PriorityClass=[Diagnostics.ProcessPriorityClass]$Value}
        'ioPriority' {[RooIndustriesGovernorScenarioOracle]::SetIo($Process.Handle,[int]$Value)}
        'memoryPriority' {[RooIndustriesGovernorScenarioOracle]::SetMemory($Process.Handle,[uint32]$Value)}
        default {throw ('Set-Field does not support '+$Field)}
    }
}

function New-Rule([string]$Path,[hashtable]$Controls,[string]$Name='Scenario rule',[string]$MatchMode='path',$CpuSelection=$null){
    return @{schemaVersion=1;ruleId=[Guid]::NewGuid().ToString('N');owner=(Get-RooIndustriesOperationOwner);name=$Name;enabled=$true
        matchMode=$MatchMode;executablePath=$Path;executableHash=$null;affinityTopologyHash=$null;controls=$Controls;cpuSelection=$CpuSelection}
}

function Get-TopologyChoice([Diagnostics.Process]$Process){
    $snapshot=Core 'process-status' @{processId=$Process.Id}
    $topology=@($snapshot.topology|Sort-Object group,index)
    $sha=[Security.Cryptography.SHA256]::Create()
    try {$hash=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((($topology|ForEach-Object {''+$_.group+':'+$_.index+':'+$_.core+':'+$_.cache+':'+$_.numa+':'+$_.efficiency}) -join ';'))))).Replace('-','')}
    finally {$sha.Dispose()}
    $cpu=@($topology|Where-Object {$_.available -and $_.group -eq 0})[1]
    return [pscustomobject]@{topologyHash=$hash;cpu=$cpu;selection=@{kind='logical';topologyHash=$hash;processors=@(@{group=0;index=[int]$cpu.index});oneThreadPerCore=$false}}
}

function Save-Rule($Rule,[string]$Folder=$script:policyRoot){
    if(-not (Test-Listed $script:roots $Folder)){$script:roots.Add($Folder)}
    return Core 'rule-save' @{rule=$Rule} $Folder
}

function Get-GovernorState([string]$Folder=$script:policyRoot){return (Core 'policy-status' @{} $Folder).state}

function Get-Records([int]$ProcessId,[string]$Folder=$script:policyRoot){
    return @((Get-GovernorState $Folder).instances|Where-Object {$_.process.processId -eq $ProcessId})
}

function Get-Open([int]$ProcessId,[string]$Folder=$script:policyRoot){
    return @(Get-Records $ProcessId $Folder|Where-Object {$_.status -notin @('restored','expired')})
}

function Get-Heartbeat([string]$Folder=$script:policyRoot){
    $path=Join-Path $Folder 'heartbeat.json'
    if(-not (Test-Path -LiteralPath $path)){return $null}
    return (Read-RooIndustriesOperationJson $path).data
}

function Get-WorkerProcess([string]$Folder=$script:policyRoot){
    $status=Core 'policy-status' @{} $Folder
    if($status.hostRunning -ne $true){return $null}
    return Get-Process -Id $status.state.host.processId -ErrorAction SilentlyContinue
}

function Start-ManualWorker([string]$Folder=$script:policyRoot){
    $process=Start-Process -FilePath $DotNetPath -ArgumentList ('"'+(Join-Path $hostDirectory 'Optimizer.Host.dll')+'" policy-run "'+(Join-Path $Folder 'worker-request.json')+'"') -WindowStyle Hidden -PassThru
    $script:probes.Add($process)
    return $process
}

function Hold-File([string]$Path,[int]$Milliseconds){
    $stream=[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
    return [pscustomobject]@{stream=$stream;until=[DateTime]::UtcNow.AddMilliseconds($Milliseconds)}
}

function Start-Limited([string]$Script){
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Script))
    $runas=Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\runas.exe') -ArgumentList ('/trustlevel:0x20000 "'+(Join-Path $env:SystemRoot 'System32\conhost.exe')+' --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '+$encoded+'"') -WindowStyle Hidden -PassThru
    return $runas
}

function Start-SystemProcess([string]$Path,[string]$Arguments='600'){
    $task='RooIndustries_GovernorScenarioSystem_'+[Guid]::NewGuid().ToString('N').Substring(0,8)
    $action=New-ScheduledTaskAction -Execute $Path -Argument $Arguments
    $principal=New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $task -Action $action -Principal $principal -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30)) -Force|Out-Null
    $script:tasks.Add($task)
    Start-ScheduledTask -TaskName $task
    $found=$null
    $null=Wait-Until {$script:systemProcess=@(Get-CimInstance Win32_Process -Filter ("Name='"+(Split-Path $Path -Leaf)+"'")|Where-Object {Test-SamePath $_.ExecutablePath $Path})[0];$null -ne $script:systemProcess} 20 200
    if($null -eq $script:systemProcess){throw 'The SYSTEM probe did not start.'}
    $found=Get-Process -Id $script:systemProcess.ProcessId
    $script:probes.Add($found)
    return $found
}

function Get-ExposedWriters([string]$Path){
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-3-4')
    $writable=[Security.AccessControl.FileSystemRights]'WriteData,AppendData,Delete,DeleteSubdirectoriesAndFiles,WriteAttributes,WriteExtendedAttributes,ChangePermissions,TakeOwnership'
    $found=New-Object System.Collections.Generic.List[string]
    $acl=Get-Acl -LiteralPath $Path
    if(-not (Test-Exact $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value 'S-1-5-32-544')){$found.Add($Path+' owner '+$acl.Owner)}
    foreach($rule in @($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and -not (Test-Listed $trusted $_.IdentityReference.Value -Exact)})){
        if(($rule.FileSystemRights -band $writable) -ne 0){$found.Add($Path+' '+$rule.IdentityReference.Value+' '+$rule.FileSystemRights)}
    }
    return @($found)
}
