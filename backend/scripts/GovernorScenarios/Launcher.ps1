function Get-SpecialName([string]$Suffix='') {return 'a (b) & caf'+[char]0xE9+' '+[char]0x65E5+[char]0x672C+$Suffix}

function Use-SpecialFolders {
    $special=Get-SpecialName
    $script:savedHostDirectory=$script:hostDirectory
    $copy=Join-Path $script:scenarioRoot ('h '+$special)
    Copy-Item -LiteralPath $script:savedHostDirectory -Destination $copy -Recurse
    $script:hostDirectory=$copy
    $script:cleanups.Add({$script:hostDirectory=$script:savedHostDirectory})
    $script:policyParent=Join-Path $script:scenarioRoot ('d '+(Get-SpecialName ' 5%'))
    $script:policyRoot=Join-Path $script:policyParent 'process-rules'
    [IO.Directory]::CreateDirectory($script:policyParent)|Out-Null
    return $special
}

function Initialize-EnvironmentOracle {
    if('RooIndustriesGovernorEnvOracle' -as [type]){return}
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class RooIndustriesGovernorEnvOracle {
    [StructLayout(LayoutKind.Sequential)] struct Basic { public IntPtr Exit, Peb, Affinity, Priority, Id, Parent; }
    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr process, int kind, ref Basic info, int size, out int length);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, IntPtr size, out IntPtr read);
    static byte[] Read(IntPtr process, long address, int size) { var buffer=new byte[size]; IntPtr read; if(!ReadProcessMemory(process,(IntPtr)address,buffer,(IntPtr)size,out read)) throw new System.ComponentModel.Win32Exception(); return buffer; }
    [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr process, uint milliseconds);
    public static Action BeforeRead;
    public static string[] Entries(IntPtr process) {
        if(BeforeRead!=null) BeforeRead();
        for(var watch=System.Diagnostics.Stopwatch.StartNew();;System.Threading.Thread.Sleep(50)) {
            try { return Block(process); }
            catch(System.ComponentModel.Win32Exception error) { if(error.NativeErrorCode!=299 || watch.ElapsedMilliseconds>=2000 || WaitForSingleObject(process,0)!=258) throw; }
        }
    }
    static string[] Block(IntPtr process) {
        var basic=new Basic(); int length;
        if(NtQueryInformationProcess(process,0,ref basic,Marshal.SizeOf(basic),out length)!=0) throw new InvalidOperationException("The process block could not be read.");
        var parameters=BitConverter.ToInt64(Read(process,(long)basic.Peb+0x20,8),0);
        var block=BitConverter.ToInt64(Read(process,parameters+0x80,8),0);
        var size=(int)BitConverter.ToInt64(Read(process,parameters+0x3F0,8),0);
        var entries=new List<string>();
        foreach(var entry in Encoding.Unicode.GetString(Read(process,block,size)).Split('\0')) if(entry.Length>1 && entry.IndexOf('=',1)>0) entries.Add(entry);
        return entries.ToArray();
    }
    public static string[] Names(IntPtr process) {
        var names=new List<string>();
        foreach(var entry in Entries(process)) names.Add(entry.Substring(0,entry.IndexOf('=',1)));
        return names.ToArray();
    }
}
'@
}

function Get-OwnEnvironmentNames {
    $self=[Diagnostics.Process]::GetCurrentProcess()
    try {return [RooIndustriesGovernorEnvOracle]::Names($self.Handle)} finally {$self.Dispose()}
}

function Test-ScenarioLauncherSpaces {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    $special=Use-SpecialFolders
    Note 'specialNames' ([ordered]@{host=(Split-Path $hostDirectory -Leaf);data=(Split-Path $script:policyParent -Leaf)})
    $path=Copy-Probe
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Special paths')
    Assert ($synced.worker.hostRunning -eq $true) 'The governor starts when its host folder and rules folder contain spaces, parentheses, an ampersand, a percent sign and non-ASCII letters (in the host folder and the rules folder)'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'The rule is applied to a running process from those folders'
    $second=Start-Probe $path
    $seconds=Wait-Field $second 'cpuPriority' 'AboveNormal'
    Note 'newProcessSecondsFromSpecialFolders' $seconds
    Assert ($null -ne $seconds) 'A process started later gets the rule too'
    $task=Get-ScheduledTask -TaskName $synced.taskName
    $expected=New-RooIndustriesElevatedTaskAction $DotNetPath @((Join-Path $hostDirectory 'Optimizer.Host.dll'),'policy-run',(Join-Path $script:policyRoot 'worker-request.json')) $hostDirectory
    Assert ((Test-SamePath $task.Actions[0].Execute $expected.Execute) -and [string]::Equals($task.Actions[0].Arguments,$expected.Arguments,[StringComparison]::Ordinal) -and (Test-SamePath $task.Actions[0].WorkingDirectory $expected.WorkingDirectory)) 'The task action is the one the clean launcher function builds for those folders'
    $worker=Get-CimInstance Win32_Process -Filter ('ProcessId='+$synced.worker.state.host.processId)
    $parent=Get-CimInstance Win32_Process -Filter ('ProcessId='+$worker.ParentProcessId)
    $console=Get-CimInstance Win32_Process -Filter ('ProcessId='+$parent.ParentProcessId)
    Note 'workerChain' ([ordered]@{worker=$worker.CommandLine;parent=$parent.CommandLine;console=$console.CommandLine;session=$worker.SessionId})
    Assert ((Test-HasText $worker.CommandLine (Join-Path $hostDirectory 'Optimizer.Host.dll')) -and (Test-HasText $worker.CommandLine (Join-Path $script:policyRoot 'worker-request.json'))) 'The governor process received its exact host path and request path'
    Assert ((Test-SameText $parent.Name 'cmd.exe') -and $parent.CommandLine -like '*/d /e:on /v:off /c set *SystemRoot=*&call *Start-RooIndustriesHelper.cmd*' -and (Test-SameText $console.Name 'conhost.exe') -and (Test-HasText $console.CommandLine '--headless')) 'The governor runs under the launcher in a headless console'
    $context=New-GameContext
    $session=New-GameSession $context
    Start-GameSession $session|Out-Null
    $sessionTask=@(Get-ScheduledTask -TaskName 'Roo Industries Protected Session *' -ErrorAction SilentlyContinue|Where-Object {$_.Description.EndsWith(' | '+$session.root,[StringComparison]::OrdinalIgnoreCase)})
    Assert ($sessionTask.Count -eq 1) 'The protected game session registered its task for a session folder with those characters'
    $sessionExpected=New-RooIndustriesElevatedTaskAction (Join-Path $hostDirectory 'session\RooIndustries.SessionHost.exe') @('run',(Join-Path $session.root 'worker-request.json')) (Join-Path $hostDirectory 'session')
    Assert (Test-Exact $sessionTask[0].Actions[0].Arguments $sessionExpected.Arguments) 'The session task action is the one the clean launcher function builds'
    $sessionWorker=@(Get-CimInstance Win32_Process -Filter "Name='RooIndustries.SessionHost.exe'"|Where-Object {Test-HasText $_.CommandLine (Join-Path $session.root 'worker-request.json')})
    Note 'sessionWorker' @($sessionWorker|ForEach-Object {$_.CommandLine})
    Assert ($sessionWorker.Count -eq 1) 'The protected session helper is running with its exact request path'
    $stopped=& (Join-Path $scriptsRoot 'Invoke-ProtectedGameSession.ps1') -Action Stop -SessionRoot $session.root -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply
    Assert ($null -eq (Get-ScheduledTask -TaskName $sessionTask[0].TaskName -ErrorAction SilentlyContinue)) 'Stopping the session removes its task'
}

function Test-ScenarioLauncherCleansEnvironment {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    Initialize-EnvironmentOracle
    $own=@(Get-OwnEnvironmentNames)
    Assert ((Test-Listed $own 'PATH') -and (Test-Listed $own 'SystemRoot')) 'The environment reader sees the names of a known process'
    [RooIndustriesGovernorEnvOracle]::BeforeRead={[GC]::Collect();[GC]::WaitForPendingFinalizers()}
    try {$collected=@(Get-OwnEnvironmentNames)} finally {[RooIndustriesGovernorEnvOracle]::BeforeRead=$null}
    Assert ((Test-Listed $collected 'PATH') -and (Test-Listed $collected 'SystemRoot')) 'The environment reader still sees them when a garbage collection runs between taking the handle and reading it'
    $profiler=Join-Path $script:scenarioRoot 'no-such-profiler.dll'
    Use-UserEnvironment
    $pipe='roo-industries-no-listener-'+[Guid]::NewGuid().ToString('N').Substring(0,8)
    Set-UserEnvironment ([ordered]@{CORECLR_ENABLE_PROFILING='1';CORECLR_PROFILER_PATH=$profiler;DOTNET_DiagnosticPorts=($pipe+',connect,nosuspend')})
    $conhost=Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
    $principal=New-ScheduledTaskPrincipal -UserId (Get-RooIndustriesOperationOwner).userSid -LogonType Interactive -RunLevel Highest
    function Start-ProbeTask([string]$Name,$Action,[string]$Path){
        $task='RooIndustries_GovernorScenarioEnv_'+$Name+'_'+[Guid]::NewGuid().ToString('N').Substring(0,8)
        Register-ScheduledTask -TaskName $task -Action $Action -Principal $principal -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10)) -Force|Out-Null
        $script:tasks.Add($task)
        Start-ScheduledTask -TaskName $task
        $found=$null
        $null=Wait-Until {$script:envProcess=@(Get-Process -ErrorAction SilentlyContinue|Where-Object {Test-SamePath $_.Path $Path})[0];$null -ne $script:envProcess} 20 200
        if($null -eq $script:envProcess){throw ('The '+$Name+' probe did not start.')}
        $script:probes.Add($script:envProcess)
        return $script:envProcess
    }
    $direct=Copy-Probe 'RooIndustriesGovernorEnvDirect.exe' 'env'
    $viaLauncher=Copy-Probe 'RooIndustriesGovernorEnvLauncher.exe' 'env'
    $directProcess=Start-ProbeTask 'direct' (New-ScheduledTaskAction -Execute $conhost -Argument ('--headless "'+$direct+'" 900') -WorkingDirectory (Split-Path $direct -Parent)) $direct
    $directNames=@([RooIndustriesGovernorEnvOracle]::Names($directProcess.Handle))
    Note 'directLaunchEnvironment' @($directNames|Where-Object {Test-ClearedName $_})
    Assert ((Test-Listed $directNames 'CORECLR_ENABLE_PROFILING') -and (Test-Listed $directNames 'CORECLR_PROFILER_PATH') -and (Test-Listed $directNames 'DOTNET_DiagnosticPorts')) 'Without the launcher a task started for this user inherits the profiler and diagnostic port settings'
    $launcherProcess=Start-ProbeTask 'launcher' (New-RooIndustriesElevatedTaskAction $viaLauncher @('900') (Split-Path $viaLauncher -Parent)) $viaLauncher
    $launcherNames=@([RooIndustriesGovernorEnvOracle]::Names($launcherProcess.Handle))
    Note 'launcherEnvironment' @($launcherNames|Where-Object {Test-ClearedName $_})
    $launcherEntries=@([RooIndustriesGovernorEnvOracle]::Entries($launcherProcess.Handle))
    Note 'launcherPinned' @($launcherEntries|Where-Object {Test-HasText $_ 'EnableDiagnostics'})
    Assert (@($launcherNames|Where-Object {Test-ClearedName $_}).Count -eq 0 -and (Test-Listed $launcherNames 'PATH')) 'Through the launcher the same task starts the program with no variable that starts with a .NET prefix (apart from the pinned diagnostics switches), and the rest of its environment is intact'
    Assert (@($script:RooIndustriesPinnedVariables|Where-Object {-not (Test-Listed $launcherEntries ($_+'=0'))}).Count -eq 0) 'Through the launcher diagnostics are switched off for the program under both name prefixes'
    $path=Copy-Probe
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Environment')
    Assert ($synced.worker.hostRunning -eq $true) 'The governor starts while the profiler settings are set for the user'
    $worker=Get-Process -Id $synced.worker.state.host.processId
    $workerNames=@([RooIndustriesGovernorEnvOracle]::Names($worker.Handle))
    Note 'workerEnvironment' @($workerNames|Where-Object {Test-ClearedName $_})
    $workerEntries=@([RooIndustriesGovernorEnvOracle]::Entries($worker.Handle))
    Assert (@($workerNames|Where-Object {Test-ClearedName $_}).Count -eq 0 -and (Test-Listed $workerNames 'PATH')) 'The running governor process has no variable that starts with a .NET prefix in its environment, apart from the pinned diagnostics switches'
    Assert (@($script:RooIndustriesPinnedVariables|Where-Object {-not (Test-Listed $workerEntries ($_+'=0'))}).Count -eq 0) 'The running governor process has diagnostics switched off'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'And it still enforces the rule'
    $env:CORECLR_ENABLE_PROFILING='1'
    try {$text=(@('{"schemaVersion":1,"repoRoot":"'+$repoRoot.Replace('\','\\')+'"}'|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-status '-' 2>&1|ForEach-Object {[string]$_}) -join "`n");$code=$LASTEXITCODE}
    finally {Remove-Item -LiteralPath 'Env:\CORECLR_ENABLE_PROFILING' -ErrorAction SilentlyContinue}
    Note 'hostWithProfilerSetting' ([ordered]@{exit=$code;text=$text})
    Assert ($code -ne 0 -and $text -match 'will not run with these \.NET settings in its environment: CORECLR_ENABLE_PROFILING') 'A helper started with the profiler setting still in its environment refuses to run, so the clearing is what lets the governor start'
    $env:COREHOST_TRACE='0'
    try {$tracing=(@('{"schemaVersion":1,"repoRoot":"'+$repoRoot.Replace('\','\\')+'"}'|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-status '-' 2>&1|ForEach-Object {[string]$_}) -join "`n");$tracingCode=$LASTEXITCODE}
    finally {Remove-Item -LiteralPath 'Env:\COREHOST_TRACE' -ErrorAction SilentlyContinue}
    Assert ($tracingCode -ne 0 -and $tracing -match 'will not run with these \.NET settings in its environment: COREHOST_TRACE\.') 'A helper started with a host tracing switch, which the app clears but no profiler setting, refuses to run too'
    $env:DOTNET_EnableDiagnostics='1'
    try {$diagnostics=(@('{"schemaVersion":1,"repoRoot":"'+$repoRoot.Replace('\','\\')+'"}'|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') policy-status '-' 2>&1|ForEach-Object {[string]$_}) -join "`n");$diagnosticsCode=$LASTEXITCODE}
    finally {Remove-Item -LiteralPath 'Env:\DOTNET_EnableDiagnostics' -ErrorAction SilentlyContinue}
    Assert ($diagnosticsCode -ne 0 -and $diagnostics -match 'DOTNET_EnableDiagnostics') 'A helper started with diagnostics switched on refuses to run, while the value 0 the launcher sets is accepted'
    Assert (-not (Test-Path -LiteralPath $profiler) -and -not (Test-Path -LiteralPath ('\\.\pipe\'+$pipe))) 'The profiler path and the diagnostic pipe used for the check were never created'
}

function Test-ScenarioLauncherRefusals {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    $exe=Join-Path $env:SystemRoot 'System32\whoami.exe'
    $directory=Split-Path $exe -Parent
    function Refusal([string[]]$ArgumentList,[string]$Executable=$exe){
        try {New-RooIndustriesElevatedTaskAction $Executable $ArgumentList $directory|Out-Null;return $null} catch {return $_.Exception.Message}
    }
    Assert ($null -eq (Refusal @('policy-run','C:\Users\Public\100%\worker-request.json'))) 'One percent sign in the paths is passed through'
    $undefined=Refusal @('policy-run','C:\Users\Public\%zzz%\worker-request.json')
    Note 'undefinedPair' $undefined
    Assert ($undefined -like '*more than one % character*') 'A path with a percent pair is refused even when no variable of that name exists yet, because the name could be defined for the user later'
    Assert ($null -ne (Refusal @('policy-run','C:\Users\Public\%TEMP%\worker-request.json'))) 'A percent pair naming a defined variable is refused'
    $across=Refusal @('a%b','c%d')
    Assert ($across -like '*more than one % character*') 'One percent sign in each of two arguments is refused, because together they could name a variable'
    foreach($bad in @('a^b','a?b','a"b','a*b','a<b','a|b')){Assert ($null -ne (Refusal @('policy-run',('C:\x\'+$bad)))) ('The character in '+$bad+' is refused')}
    Assert ($null -ne (Refusal @('a','b','c','d'))) 'More than three arguments are refused'
    Assert ($null -eq (Refusal @('policy-run',('C:\Users\J'+[char]0xFC+'rgen '+[char]0x65E5+[char]0x672C+'\r & s (1)\worker-request.json')))) 'Spaces, parentheses, an ampersand and non-ASCII letters are passed through'
}

function Test-ClearedName([string]$Name) {
    if(Test-Listed $script:RooIndustriesPinnedVariables $Name){return $false}
    foreach($prefix in $script:RooIndustriesClearedPrefixes){if($Name.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){return $true}}
    return $false
}

function Get-UserEnvironmentValue($Key,[string]$Name) {
    $state=[pscustomobject]@{present=(Test-Listed $Key.GetValueNames() $Name);kind=$null;value=$null}
    if($state.present){$state.kind=$Key.GetValueKind($Name);$state.value=$Key.GetValue($Name,$null,'DoNotExpandEnvironmentNames')}
    return $state
}

function Use-UserEnvironment {
    Initialize-EnvironmentOracle
    $shellWindow=[RooIndustriesGovernorEnvOracle]::GetShellWindow()
    $shellProcess=[IntPtr]::Zero
    [uint32]$shellProcessId=0
    $shellEnvironment=@()
    if($shellWindow -ne [IntPtr]::Zero){
        [void][RooIndustriesGovernorEnvOracle]::GetWindowThreadProcessId($shellWindow,[ref]$shellProcessId)
        $shellProcess=[RooIndustriesGovernorEnvOracle]::OpenProcess(0x101010,$false,$shellProcessId)
        if($shellProcess -eq [IntPtr]::Zero){throw [ComponentModel.Win32Exception]::new()}
        try {$shellEnvironment=@([RooIndustriesGovernorEnvOracle]::Entries($shellProcess)|Sort-Object -CaseSensitive)}
        catch {[void][RooIndustriesGovernorEnvOracle]::CloseHandle($shellProcess);throw}
    }else{Note 'desktopShellEnvironment' 'No desktop shell window; comparison skipped for this non-interactive run'}
    $changes=@{}
    $readValue=${function:Get-UserEnvironmentValue}
    $script:userEnvironmentChanges=$changes
    $script:cleanups.Add({
        try {
            $key=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment',$true)
            $drift=New-Object System.Collections.Generic.List[string]
            try {
                foreach($name in $changes.Keys){
                    $entry=$changes[$name]
                    $observed=& $readValue $key $name
                    if(-not (Same $observed $entry.after)){$drift.Add($name);continue}
                    if($entry.before.present){$key.SetValue($name,$entry.before.value,$entry.before.kind)}elseif($observed.present){$key.DeleteValue($name)}
                }
            } finally {$key.Close()}
            if($shellProcess -ne [IntPtr]::Zero){
                [uint32]$currentShellProcessId=0
                [void][RooIndustriesGovernorEnvOracle]::GetWindowThreadProcessId([RooIndustriesGovernorEnvOracle]::GetShellWindow(),[ref]$currentShellProcessId)
                $shellAfter=@([RooIndustriesGovernorEnvOracle]::Entries($shellProcess)|Sort-Object -CaseSensitive)
                Assert ($currentShellProcessId -eq $shellProcessId -and (Same $shellAfter $shellEnvironment)) 'The desktop shell environment is unchanged by this scenario'
            }
            if($drift.Count){throw ('Environment cleanup kept values changed outside this scenario: '+($drift -join ', '))}
        } finally {if($shellProcess -ne [IntPtr]::Zero){[void][RooIndustriesGovernorEnvOracle]::CloseHandle($shellProcess)}}
    }.GetNewClosure())
}

function Set-UserEnvironment([System.Collections.IDictionary]$Values,[string[]]$Remove=@()) {
    if($script:userEnvironmentChanges -isnot [hashtable]){throw 'Capture the fixture environment before changing it.'}
    $key=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment',$true)
    try {
        $names=@{};foreach($name in @($Remove)+@($Values.Keys)){$names[[string]$name]=$true}
        foreach($name in $names.Keys){
            $observed=Get-UserEnvironmentValue $key $name
            if($script:userEnvironmentChanges.ContainsKey($name)){
                $entry=$script:userEnvironmentChanges[$name]
                if(-not (Same $observed $entry.after)){throw ('Environment value changed outside this scenario: '+$name)}
            }else{$script:userEnvironmentChanges[$name]=[pscustomobject]@{before=$observed;after=$observed}}
        }
        foreach($name in $Remove){
            if(Test-Listed $key.GetValueNames() $name){$key.DeleteValue($name)}
            $script:userEnvironmentChanges[$name].after=[pscustomobject]@{present=$false;kind=$null;value=$null}
        }
        foreach($name in $Values.Keys){
            $value=[string]$Values[$name]
            $key.SetValue([string]$name,$value,[Microsoft.Win32.RegistryValueKind]::String)
            $script:userEnvironmentChanges[$name].after=[pscustomobject]@{present=$true;kind=[Microsoft.Win32.RegistryValueKind]::String;value=$value}
        }
    } finally {$key.Close()}
}

function Get-PrefixedUserNames {
    $key=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    $names=@($key.GetValueNames()|Where-Object {Test-ClearedName $_})
    $key.Close()
    return $names
}

function Start-ScenarioTask([string]$Name,$Action) {
    $task='RooIndustries_GovernorScenarioEnv_'+$Name+'_'+[Guid]::NewGuid().ToString('N').Substring(0,8)
    $principal=New-ScheduledTaskPrincipal -UserId (Get-RooIndustriesOperationOwner).userSid -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $task -Action $Action -Principal $principal -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10)) -Force|Out-Null
    $script:tasks.Add($task)
    $script:taskStarted=(Get-ScheduledTaskInfo -TaskName $task).LastRunTime
    Start-ScheduledTask -TaskName $task
    return $task
}

function Wait-ScenarioTaskFinished([string]$Task,[double]$Seconds=90) {
    return Wait-Until {$info=Get-ScheduledTaskInfo -TaskName $Task;(Get-ScheduledTask -TaskName $Task).State -eq 'Ready' -and $info.LastRunTime -ne $script:taskStarted -and $info.LastTaskResult -ne 267009} $Seconds 250
}

function Wait-ProbeProcess([string]$Path,[double]$Seconds=20) {
    $script:foundProbe=$null
    $null=Wait-Until {$script:foundProbe=@(Get-Process -ErrorAction SilentlyContinue|Where-Object {Test-SamePath $_.Path $Path})[0];$null -ne $script:foundProbe} $Seconds 200
    if($null -ne $script:foundProbe){$script:probes.Add($script:foundProbe)}
    return $script:foundProbe
}

function New-ElevatedLauncherAction([string]$Launcher,[string]$Executable,[string[]]$ArgumentList=@()) {
    $saved=$script:RooIndustriesScriptsRoot
    $script:RooIndustriesScriptsRoot=Split-Path $Launcher -Parent
    try {return New-RooIndustriesElevatedTaskAction $Executable $ArgumentList (Split-Path $Executable -Parent)} finally {$script:RooIndustriesScriptsRoot=$saved}
}

function Get-TrapFiles([string]$Folder) {
    return @(Get-ChildItem -LiteralPath $Folder -Force -Recurse -ErrorAction SilentlyContinue|ForEach-Object {$_.FullName.Substring($Folder.Length).TrimStart('\')})
}

function Get-AwkwardEnvironment([string]$Trap) {
    return [ordered]@{
        'DOTNET_GCConfigLogEnabled'='1'
        'DOTNET_GCConfigLogFile'=(Join-Path $Trap 'gc-config.log')
        'COMPlus_JitTimeLogFile'=(Join-Path $Trap 'jit-time.log')
        'DOTNET_JitFuncInfoLogFile'=(Join-Path $Trap 'jit-func-info.log')
        'DOTNET_JitTimeLogCsv'=(Join-Path $Trap 'jit-time.csv')
        'DOTNET_MultiCoreJitProfile'=(Join-Path $Trap 'multicore.profile')
        'DOTNET_ROO_INDUSTRIES_UNKNOWN_KNOB'='1'
        'complus_x'='1'
        'CORECLR_ENABLE_PROFILING'='1'
        'CORECLR_PROFILER_PATH'=(Join-Path $Trap 'no-such-profiler.dll')
        'COR_ENABLE_PROFILING'='1'
        'COREHOST_TRACE'='1'
        'COREHOST_TRACEFILE'=(Join-Path $Trap 'host-trace.log')
        'DOTNET_ROO_INDUSTRIES_VALUE_NEWLINE'=("first line`r`nsecond line`r`nPATH`r`nDOTNET_ROO_INDUSTRIES_FAKE_LINE=1")
        'DOTNET_ROO_INDUSTRIES_VALUE_SPECIAL'='"quoted" & amp | pipe ^ caret % percent ! bang < less > greater'
        'DOTNET_ROO_INDUSTRIES_VALUE_SEMICOLON'=';starts with the end-of-line character'
        'DOTNET_ROO_INDUSTRIES NAME WITH SPACES'='1'
        'DOTNET_ROO_INDUSTRIES&NAME(WITH)SPECIALS'='1'
        'DOTNET_ROO_INDUSTRIES_NAME_WITH_QUOTE"'=(Join-Path $Trap 'quote.txt')
        ('DOTNET_ROO_INDUSTRIES_REDIRECT" >'+(Join-Path $Trap 'injected-by-name.txt')+' &rem "')='1'
        ('COMPlus_ROO_INDUSTRIES_REDIRECT>'+(Join-Path $Trap 'injected-by-second-name.txt'))='1'
        'DOTNET_ROO_INDUSTRIES_LAST_PLAIN'='1'
        'RANDOM'='1'
        'ERRORLEVEL'='0'
    }
}

function Test-ScenarioLauncherClearsByPrefix {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    Initialize-EnvironmentOracle
    $trap=Join-Path $script:scenarioRoot 'trap'
    [IO.Directory]::CreateDirectory($trap)|Out-Null
    Use-UserEnvironment
    $planted=Get-AwkwardEnvironment $trap
    Set-UserEnvironment $planted
    $plantedPrefixed=@($planted.Keys|Where-Object {Test-ClearedName $_})
    Note 'plantedPrefixedCount' $plantedPrefixed.Count
    $conhost=Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
    $direct=Copy-Probe 'RooIndustriesGovernorEnvDirect.exe' 'env'
    $viaLauncher=Copy-Probe 'RooIndustriesGovernorEnvLauncher.exe' 'env'
    $null=Start-ScenarioTask 'direct' (New-ScheduledTaskAction -Execute $conhost -Argument ('--headless "'+$direct+'" 900') -WorkingDirectory (Split-Path $direct -Parent))
    $directProcess=Wait-ProbeProcess $direct
    if($null -eq $directProcess){throw 'The direct probe did not start.'}
    $directNames=@([RooIndustriesGovernorEnvOracle]::Names($directProcess.Handle))
    $missing=@($plantedPrefixed|Where-Object {$directNames -cnotcontains $_})
    Note 'plantedButNotDeliveredWithoutLauncher' @($missing|ForEach-Object {if($_.Length -gt 50){$_.Substring(0,50)+'...'}else{$_}})
    Assert ($missing.Count -eq 0) 'Without the launcher the task hands the program every planted variable that starts with a .NET prefix, so the checks below can fail'
    $null=Start-ScenarioTask 'launcher' (New-RooIndustriesElevatedTaskAction $viaLauncher @('900') (Split-Path $viaLauncher -Parent))
    $launcherProcess=Wait-ProbeProcess $viaLauncher
    if($null -eq $launcherProcess){throw 'The probe did not start through the launcher.'}
    $launcherEntries=@([RooIndustriesGovernorEnvOracle]::Entries($launcherProcess.Handle))
    $launcherNames=@([RooIndustriesGovernorEnvOracle]::Names($launcherProcess.Handle))
    Note 'launcherRemainingPrefixedNames' @($launcherNames|Where-Object {Test-ClearedName $_})
    Assert (@($launcherNames|Where-Object {Test-ClearedName $_}).Count -eq 0) 'Through the launcher the program has no variable whose name starts with DOTNET_, COMPlus_, CORECLR_, COR_ or COREHOST_, whatever the name or value'
    Assert (@($script:RooIndustriesPinnedVariables|Where-Object {-not (Test-Listed $launcherEntries ($_+'=0') -Exact)}).Count -eq 0) 'Through the launcher all eight diagnostics switches are present and hold 0'
    Note 'launcherNamesLostToLineBreakValue' @('PATH','SystemRoot','ComSpec','TEMP'|Where-Object {-not (Test-Listed $launcherNames $_)})
    Assert (-not (Test-Listed $launcherNames 'DOTNET_ROO_INDUSTRIES_FAKE_LINE') -and -not (Test-Listed $launcherNames 'DOTNET_ROO_INDUSTRIES_VALUE_NEWLINE')) 'A value with line breaks cannot make the launcher keep or create a variable'
    $created=@(Get-TrapFiles $trap)
    Note 'filesCreatedByLauncher' $created
    Assert ($created.Count -eq 0) 'The launcher created no file at any path named by a planted variable name or value'
    Assert (@(Get-ChildItem -LiteralPath $scriptsRoot -Filter 'RooIndustriesHelperEnvironment-*' -ErrorAction SilentlyContinue).Count -eq 0) 'The launcher leaves no listing file in its folder'
    $wrapper=Join-Path $script:scenarioRoot 'host-status.cmd'
    $request=Join-Path $script:scenarioRoot 'host-status-request.json'
    $output=Join-Path $script:scenarioRoot 'host-status-output.txt'
    [IO.File]::WriteAllText($request,(@{schemaVersion=1;repoRoot=$repoRoot;policyRoot=$script:policyRoot}|ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($wrapper,("@echo off`r`n`""+$DotNetPath+"`" `""+(Join-Path $hostDirectory 'Optimizer.Host.dll')+"`" policy-status - < `""+$request+"`" > `""+$output+"`" 2>&1`r`nexit /b`r`n"),[Text.Encoding]::ASCII)
    $hostTask=Start-ScenarioTask 'host' (New-RooIndustriesElevatedTaskAction $wrapper @() $script:scenarioRoot)
    Assert ($null -ne (Wait-ScenarioTaskFinished $hostTask 120)) 'The real Host, started through the launcher by Task Scheduler, runs to completion'
    $text=if(Test-Path -LiteralPath $output){[IO.File]::ReadAllText($output)}else{''}
    Note 'hostOutput' $(if($text.Length -gt 300){$text.Substring(0,300)}else{$text})
    Assert ($text -match '"status"\s*:') 'The real Host answered (it printed its JSON status), so it did start'
    $files=@(Get-TrapFiles $trap)
    Note 'filesCreatedByRealHost' $files
    Assert ($files.Count -eq 0) 'The real Host created no file at any path named by a planted runtime setting (GC config log, JIT time log, JIT function log, JIT time CSV, multicore JIT profile, host trace)'
    $path=Copy-Probe
    $probe=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Prefix')
    Assert ($synced.worker.hostRunning -eq $true) 'The governor starts while the awkward variables are set for the user'
    $worker=Get-Process -Id $synced.worker.state.host.processId
    $workerNames=@([RooIndustriesGovernorEnvOracle]::Names($worker.Handle))
    Note 'workerRemainingPrefixedNames' @($workerNames|Where-Object {Test-ClearedName $_})
    Assert (@($workerNames|Where-Object {Test-ClearedName $_}).Count -eq 0) 'The running governor has no variable whose name starts with a .NET prefix'
    Assert ($null -ne (Wait-Field $probe 'cpuPriority' 'AboveNormal')) 'And it still enforces the rule'
    $running=@(Get-TrapFiles $trap)
    Note 'filesCreatedByRunningHost' $running
    Assert ($running.Count -eq 0) 'The running governor Host created no file at any path named by a planted runtime setting'
}

function Test-ScenarioLauncherFailsClosed {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    Use-UserEnvironment
    $folder=Join-Path $script:scenarioRoot 'locked-launcher'
    [IO.Directory]::CreateDirectory($folder)|Out-Null
    $launcher=Join-Path $folder 'Start-RooIndustriesHelper.cmd'
    Copy-Item -LiteralPath (Join-Path $scriptsRoot 'Start-RooIndustriesHelper.cmd') -Destination $launcher
    $dirty=Copy-Probe 'RooIndustriesGovernorEnvClosedDirty.exe' 'env'
    $clean=Copy-Probe 'RooIndustriesGovernorEnvClosedClean.exe' 'env'
    $conhost=Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
    $cmd=Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe'
    function New-WrappedAction([string]$Name,[string]$Probe){
        $code=Join-Path $script:scenarioRoot ($Name+'-exit-code.txt')
        $wrapper=Join-Path $script:scenarioRoot ($Name+'-wrapper.cmd')
        [IO.File]::WriteAllText($wrapper,("@echo off`r`ncall `""+$launcher+"`" `" ?"+$Probe+"?900`"`r`necho %ERRORLEVEL%> `""+$code+"`"`r`n"),[Text.Encoding]::ASCII)
        return [pscustomobject]@{code=$code;action=(New-ScheduledTaskAction -Execute $conhost -Argument ('--headless "'+$cmd+'" /d /v:off /c call "'+$wrapper+'"') -WorkingDirectory $script:scenarioRoot)}
    }
    $user=[Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $folder /deny ($user+':(WD,AD)')|Out-Null
    if($LASTEXITCODE -ne 0){throw 'The launcher folder could not be made unwritable for the check.'}
    $script:cleanups.Add({& icacls.exe $folder /remove:d $user|Out-Null}.GetNewClosure())
    $writable=$true
    try {[IO.File]::WriteAllText((Join-Path $folder 'write-test.txt'),'x')} catch {$writable=$false}
    Assert (-not $writable) 'The launcher folder cannot be written for the check'
    Set-UserEnvironment ([ordered]@{'DOTNET_ROO_INDUSTRIES_UNKNOWN_KNOB'='1'})
    $wrapped=New-WrappedAction 'dirty' $dirty
    $null=Start-ScenarioTask 'closed' $wrapped.action
    $null=Wait-Until {Test-Path -LiteralPath $wrapped.code} 60 250
    Assert (Test-Path -LiteralPath $wrapped.code) 'The launcher returned to its caller with a .NET-prefixed variable set and an unwritable folder'
    $exit=([IO.File]::ReadAllText($wrapped.code)).Trim()
    Note 'failClosedExitCode' $exit
    Assert ($exit -eq '91') 'The launcher exits with its own code 91 when it cannot clear a prefixed variable'
    Assert ($null -eq @(Get-Process -ErrorAction SilentlyContinue|Where-Object {Test-SamePath $_.Path $dirty})[0]) 'The helper was not started'
    Assert (@(Get-ChildItem -LiteralPath $folder -Filter 'RooIndustriesHelperEnvironment-*' -ErrorAction SilentlyContinue).Count -eq 0) 'No listing file is left behind'
    $names=@(Get-PrefixedUserNames)
    Set-UserEnvironment ([ordered]@{}) -Remove $names
    $machine=@([Environment]::GetEnvironmentVariables('Machine').Keys|Where-Object {Test-ClearedName $_})
    Note 'machineLevelPrefixedNames' $machine
    if($machine.Count -eq 0){
        $wrappedClean=New-WrappedAction 'clean' $clean
        $null=Start-ScenarioTask 'closed-clean' $wrappedClean.action
        Assert ($null -ne (Wait-ProbeProcess $clean 30)) 'With no prefixed variable at all the launcher needs no file and starts the helper even though its folder cannot be written'
    }
}

function Test-ScenarioLauncherOwnEnvironment {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    $realRoot=Get-RooIndustriesLocalDataRoot
    $profile=[Environment]::GetFolderPath('UserProfile')
    Initialize-ClaimsRedirect
    $local=$script:claimsLocal
    $marker=Join-Path $script:scenarioRoot 'env-markers'
    [IO.Directory]::CreateDirectory($marker)|Out-Null
    $body=". '"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1'))+"'; @{root=(Get-RooIndustriesLocalDataRoot);profile=`$env:USERPROFILE;local=`$env:LOCALAPPDATA;temp=`$env:TEMP}|ConvertTo-Json -Compress"
    $project=Join-Path $script:scenarioRoot 'launcher-fixture'
    [IO.Directory]::CreateDirectory($project)|Out-Null
    Copy-Item -LiteralPath (Join-Path $scriptsRoot 'GovernorScenarios\Launcher.Fixture.cs') -Destination (Join-Path $project 'Program.cs')
    $coreProject=[Security.SecurityElement]::Escape((Join-Path $repoRoot 'backend\native\Optimizer.Core\Optimizer.Core.csproj'))
    [IO.File]::WriteAllText((Join-Path $project 'LauncherFixture.csproj'),('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net8.0-windows</TargetFramework><ImplicitUsings>enable</ImplicitUsings><Nullable>enable</Nullable></PropertyGroup><ItemGroup><ProjectReference Include="'+$coreProject+'" /><Compile Include="'+[Security.SecurityElement]::Escape((Join-Path $repoRoot 'tools\validation\ChildEnvironment\ChildEnv.cs'))+'" Link="ChildEnv.cs" /><Compile Include="'+[Security.SecurityElement]::Escape((Join-Path $repoRoot 'tools\validation\Shared\JobChild.cs'))+'" Link="JobChild.cs" /><Compile Include="'+[Security.SecurityElement]::Escape((Join-Path $scriptsRoot 'GovernorScenarios\Claims.Hive.cs'))+'" Link="Claims.Hive.cs" /></ItemGroup></Project>'))
    $output=Join-Path $project 'custom-output'
    & $DotNetPath build (Join-Path $project 'LauncherFixture.csproj') -c Debug -p:GovernorTestHooks=true -o $output | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Product environment fixture build failed.'}
    $buildHashes=[ordered]@{}
    foreach($file in @((Join-Path $output 'LauncherFixture.dll'),(Join-Path $output 'Optimizer.Core.dll'),(Join-Path $project 'Program.cs'),(Join-Path $scriptsRoot 'GovernorScenarios\Claims.Hive.cs'),(Join-Path $repoRoot 'tools\validation\ChildEnvironment\ChildEnv.cs'),(Join-Path $repoRoot 'tools\validation\Shared\JobChild.cs'))){$buildHashes[$file]=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash}
    Note 'product-launch-build-hashes' $buildHashes
    $cases=@(
        @{label='bad-nonempty';USERPROFILE=(Join-Path $marker 'no-such-profile');LOCALAPPDATA=(Join-Path $marker 'no-such-local')},
        @{label='empty';USERPROFILE='';LOCALAPPDATA=''},
        @{label='absent';USERPROFILE=$null;LOCALAPPDATA=$null}
    )
    $windows=[Environment]::GetFolderPath('Windows');$system=[Environment]::GetFolderPath('System');$helperTemp=Get-RooIndustriesHelperTemp
    $expected=[ordered]@{windir=$windows;SystemRoot=$windows;ComSpec=(Join-Path $system 'cmd.exe');PATH=($system+';'+$windows+';'+(Join-Path $system 'Wbem')+';'+(Join-Path $system 'WindowsPowerShell\v1.0'));PATHEXT='.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC';USERPROFILE=$profile;LOCALAPPDATA=$local;APPDATA=(Join-Path $profile 'AppData\Roaming');TEMP=$helperTemp;TMP=$helperTemp}
    foreach($poison in $cases){
        if($poison.label -ne 'empty'){
            if($poison.label -eq 'bad-nonempty'){[IO.Directory]::CreateDirectory($poison.USERPROFILE)|Out-Null}
            $info=[Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'),('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))))
            $info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true;$info.CreateNoWindow=$true
            foreach($name in @('USERPROFILE','LOCALAPPDATA')){if($null -eq $poison[$name]){[void]$info.EnvironmentVariables.Remove($name)}else{$info.EnvironmentVariables[$name]=[string]$poison[$name]}}
            $child=[RooIndustriesJobChild]::Start($info);$script:probes.Add($child)
            $child.Finish(120000,'The launcher child');$answer=$child.Output;$problem=$child.Error
            $resolved=if($child.ExitCode -eq 0){$answer|ConvertFrom-Json}else{$null}
            Note ('direct-'+$poison.label) @{exitCode=$child.ExitCode;result=$resolved;error=$problem}
            Assert ($child.ExitCode -eq 0 -and (Test-SamePath $resolved.root $realRoot)) ('A direct script ignores '+$poison.label+' process folder values')
        }
        $productProfile=if($poison.label -eq 'bad-nonempty'){Join-Path $marker 'product-missing-profile'}else{$poison.USERPROFILE}
        $info=[Diagnostics.ProcessStartInfo]::new($DotNetPath,('"'+(Join-Path $output 'LauncherFixture.dll')+'" "'+(Join-Path $script:claimsProfile ('launcher-'+$poison.label+'.hive'))+'" "'+$script:claimsLocal+'" "'+$scenarioRedirect.Key+'"'))
        $info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true;$info.CreateNoWindow=$true
        foreach($name in @('USERPROFILE','LOCALAPPDATA')){$value=if(Test-SameText $name 'USERPROFILE'){$productProfile}else{$poison[$name]};if($null -eq $value){[void]$info.EnvironmentVariables.Remove($name)}else{$info.EnvironmentVariables[$name]=[string]$value}}
        foreach($name in @('windir','SystemRoot','ComSpec','PATH','PATHEXT','APPDATA','TEMP','TMP')){$info.EnvironmentVariables[$name]=Join-Path $marker $name}
        $child=[RooIndustriesJobChild]::Start($info);$script:probes.Add($child)
        $child.Finish(120000,'The launcher child');$answer=$child.Output;$problem=$child.Error
        Assert ($child.ExitCode -eq 0) ('The actual Windows control launcher starts PowerShell with '+$poison.label+' input: '+$problem)
        $result=$answer|ConvertFrom-Json;$values=$result.variables
        Note ('product-launch-'+$poison.label) $result
        $missingPoison=@('windir','SystemRoot','ComSpec','PATH','PATHEXT','APPDATA','TEMP','TMP'|Where-Object {-not (Test-Exact $result.beforeVariables.$_ $info.EnvironmentVariables[$_])})
        Assert ($missingPoison.Count -eq 0) 'Every planted Windows and temp value reaches the native parent before its actual launcher runs'
        Assert (Test-Exact $result.beforeUserProfile $productProfile) ('The native parent received the exact '+$poison.label+' USERPROFILE value')
        $wrong=@($expected.Keys|Where-Object {-not (Test-SameText $values.$_ $expected[$_])})
        Note ('wrong-own-values-'+$poison.label) $wrong
        Assert ($wrong.Count -eq 0) ('The real control helper rebuilds every Windows, user folder and temp value for '+$poison.label+' input')
        Assert (@($values.PSObject.Properties|Where-Object {($_.Name.StartsWith('DOTNET_',[StringComparison]::OrdinalIgnoreCase) -or $_.Name.StartsWith('COMPlus_',[StringComparison]::OrdinalIgnoreCase)) -and -not (Test-SameText $_.Name 'DOTNET_ROOT') -and -not (Test-Listed $script:RooIndustriesPinnedVariables $_.Name)}).Count -eq 0) 'Only the existing development runtime path and disabled diagnostics pins remain among .NET-prefixed names'
        Assert ($result.exitCode -eq 0 -and (Test-SamePath $values.USERPROFILE $profile) -and (Test-SamePath $values.LOCALAPPDATA $local) -and ($result.output|ConvertFrom-Json).address.kind -eq 'filesystem' -and (Test-SamePath $values.TEMP $helperTemp)) ('The product launcher rebuilds folders before PowerShell starts for '+$poison.label+' input')
    }
    Assert (-not (Test-Path -LiteralPath (Join-Path $marker 'product-missing-profile'))) 'The real product launch never creates the missing planted profile'
}

function Test-ScenarioLauncherTaskOwnEnvironment {
    . (Join-Path $scriptsRoot 'BrandCompatibility.Common.ps1')
    Initialize-EnvironmentOracle
    $marker=Join-Path $script:scenarioRoot 'env-markers'
    foreach($folder in @($marker,(Join-Path $marker 'temp'),(Join-Path $marker 'profile'),(Join-Path $marker 'local'),(Join-Path $marker 'roaming'))){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    Use-UserEnvironment
    $userKey=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    $userPath=[string]$userKey.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $userKey.Close()
    $planted=[ordered]@{TEMP=(Join-Path $marker 'temp');TMP=(Join-Path $marker 'temp');windir=$marker;SystemRoot=$marker;Path=($marker+';'+$userPath);ComSpec=(Join-Path $marker 'cmd.exe');PATHEXT='.MARK';USERPROFILE=(Join-Path $marker 'profile');LOCALAPPDATA=(Join-Path $marker 'local');APPDATA=(Join-Path $marker 'roaming')}
    Set-UserEnvironment $planted
    $conhost=Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
    $probePath=Copy-Probe 'RooIndustriesGovernorEnvOwn.exe' 'env'
    $null=Start-ScenarioTask 'own-probe' (New-ScheduledTaskAction -Execute $conhost -Argument ('--headless "'+$probePath+'" 900') -WorkingDirectory (Split-Path $probePath -Parent))
    $probeProcess=Wait-ProbeProcess $probePath
    if($null -eq $probeProcess){
        Note 'ownTaskStartupFailure' @($script:tasks|ForEach-Object {$task=Get-ScheduledTask -TaskName $_;$info=Get-ScheduledTaskInfo -TaskName $_;[ordered]@{name=$task.TaskName;state=[string]$task.State;lastResult=$info.LastTaskResult;lastRun=$info.LastRunTime;action=$task.Actions|Select-Object Execute,Arguments,WorkingDirectory}})
        throw 'The direct scheduler control did not start.'
    }
    $probeEntries=@([RooIndustriesGovernorEnvOracle]::Entries($probeProcess.Handle))
    $probeValues=@{};foreach($entry in $probeEntries){$split=$entry.IndexOf('=',1);$probeValues[$entry.Substring(0,$split)]=$entry.Substring($split+1)}
    $delivered=@($planted.Keys|Where-Object {$probeValues.ContainsKey($_) -and (Test-Exact $probeValues[$_] $planted[$_])})
    Note 'markerNamesTheTaskDelivers' $delivered
    Note 'markerNamesWindowsSetItself' @($planted.Keys|Where-Object {-not (Test-Listed $delivered $_ -Exact)})
    Assert (@('windir','SystemRoot','ComSpec','PATHEXT'|Where-Object {-not (Test-Listed $delivered $_ -Exact)}).Count -eq 0) 'The task hands a program the marker values for windir, SystemRoot, ComSpec and PATHEXT (so the check below can fail)'
    $extensionProbe=Copy-Probe 'RooIndustriesGovernorEnvExtensions.exe' 'env'
    $extensionAction=New-RooIndustriesElevatedTaskAction $extensionProbe @('900') (Split-Path $extensionProbe -Parent)
    $null=Start-ScenarioTask 'extensions' (New-ScheduledTaskAction -Execute $extensionAction.Execute -Argument ($extensionAction.Arguments.Replace('/d ','/d /e:off ')) -WorkingDirectory $extensionAction.WorkingDirectory)
    $extensionProcess=Wait-ProbeProcess $extensionProbe
    Assert ($null -ne $extensionProcess) 'The actual action overrides disabled command extensions and starts under every planted native value'
    $extensionValues=@{};foreach($entry in @([RooIndustriesGovernorEnvOracle]::Entries($extensionProcess.Handle))){$split=$entry.IndexOf('=',1);$extensionValues[$entry.Substring(0,$split)]=$entry.Substring($split+1)}
    Assert (Test-SamePath $extensionValues.SystemRoot ([Environment]::GetFolderPath('Windows'))) 'The native launcher repairs SystemRoot before the program starts'
    $windows=[Environment]::GetFolderPath('Windows')
    $system=[Environment]::GetFolderPath('System')
    $profile=[Environment]::GetFolderPath('UserProfile')
    $expected=[ordered]@{windir=$windows;SystemRoot=$windows;ComSpec=(Join-Path $system 'cmd.exe');PATH=($system+';'+$windows+';'+(Join-Path $system 'Wbem')+';'+(Join-Path $system 'WindowsPowerShell\v1.0'));PATHEXT='.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC';USERPROFILE=$profile;LOCALAPPDATA=(Get-RooIndustriesLocalAppData);APPDATA=(Get-RooIndustriesRoamingAppData)}
    $helperTemp=Get-RooIndustriesHelperTemp
    function Assert-OwnEnvironment([string]$Who,$Process){
        $values=@{};foreach($entry in @([RooIndustriesGovernorEnvOracle]::Entries($Process.Handle))){$split=$entry.IndexOf('=',1);$values[$entry.Substring(0,$split)]=$entry.Substring($split+1)}
        $wrong=@($expected.Keys|Where-Object {-not $values.ContainsKey($_) -or -not (Test-SameText $values[$_] $expected[$_])})
        Note ($Who+'WrongOwnValues') $wrong
        Note ($Who+'Temp') @{TEMP=$values['TEMP'];TMP=$values['TMP']}
        Assert ($wrong.Count -eq 0) ('The '+$Who+' process reports the Windows API values for '+(($expected.Keys) -join ', ')+', not the values the user set')
        $tempOk=@('TEMP','TMP')|Where-Object {$values.ContainsKey($_) -and (Test-SamePath $values[$_] $helperTemp)}
        Assert (@($tempOk).Count -eq 2) ('The '+$Who+' process uses the shared helper temp folder, not the TEMP and TMP the user set')
        $markers=@($values.Keys|Where-Object {Test-HasText $values[$_] $marker})
        Assert ($markers.Count -eq 0) ('No marker value is left anywhere in the '+$Who+' process environment')
        Assert (@($values.Keys|Where-Object {Test-ClearedName $_ }).Count -eq 0) ('The '+$Who+' process has no .NET-prefixed variable')
    }
    $path=Copy-Probe
    $rule=Start-Probe $path
    $synced=Use-Rule (New-Rule $path @{cpuPriority='AboveNormal'} 'Own environment')
    Assert ($synced.worker.hostRunning -eq $true) 'The governor starts while the user environment holds the marker values'
    Assert-OwnEnvironment 'governor Host' (Get-Process -Id $synced.worker.state.host.processId)
    $context=New-GameContext
    $session=New-GameSession $context
    Start-GameSession $session|Out-Null
    $sessionRequest=Join-Path $session.root 'worker-request.json'
    $sessionHost=$null
    $null=Wait-Until {$script:sessionHostProcess=@(Get-CimInstance Win32_Process -Filter "Name='RooIndustries.SessionHost.exe'"|Where-Object {Test-HasText $_.CommandLine $sessionRequest})[0];$null -ne $script:sessionHostProcess} 30 250
    if($null -eq $script:sessionHostProcess){throw 'The protected session helper did not start.'}
    Assert-OwnEnvironment 'protected session helper' (Get-Process -Id $script:sessionHostProcess.ProcessId)
    $stopped=& (Join-Path $scriptsRoot 'Invoke-ProtectedGameSession.ps1') -Action Stop -SessionRoot $session.root -HostDirectory $hostDirectory -DotNetPath $DotNetPath -ConfirmApply
}
