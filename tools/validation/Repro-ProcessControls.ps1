param(
    [string]$ReportPath = ''
)
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repoRoot 'backend\scripts\ProcessProfile.Common.ps1')
. (Join-Path $repoRoot 'backend\scripts\ProcessPolicy.Common.ps1')
. (Join-Path $repoRoot 'backend\scripts\ProcessGovernor.Common.ps1')

$selfProc = [System.Diagnostics.Process]::GetCurrentProcess()
try { $selfProc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal } catch { }
try { Set-RooIndustriesProcessIoPriority $selfProc 'Normal' } catch { }
try { Set-RooIndustriesProcessMemoryPriority $selfProc 5 } catch { }

$workRoot = Join-Path ([IO.Path]::GetTempPath()) ('pvu-pc-repro-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workRoot -Force | Out-Null
$script:trackedProcs = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$script:trackedWatchers = New-Object System.Collections.Generic.List[object]
$script:results = [ordered]@{}

function Add-Section([string]$Name, [object]$Data) {
    $script:results[$Name] = $Data
    Write-Host ("=== " + $Name + " ===")
    Write-Host ($Data | ConvertTo-Json -Depth 12)
}

Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Threading;

public static class ReproNativeHelper {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint GetPriorityClass(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool TerminateProcess(IntPtr handle, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool SetKernelObjectSecurity(IntPtr handle, int securityInformation, byte[] securityDescriptor);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValue(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, int length, IntPtr previous, IntPtr returned);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr information, int length, out int needed);

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokenPrivilege {
        public int count;
        public long luid;
        public int attributes;
    }

    public static int DebugPrivilegeAttributes() {
        IntPtr token;
        if (!OpenProcessToken(new IntPtr(-1), 0x8, out token)) throw new Win32Exception();
        try {
            long luid;
            if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out luid)) throw new Win32Exception();
            int needed;
            GetTokenInformation(token, 3, IntPtr.Zero, 0, out needed);
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try {
                if (!GetTokenInformation(token, 3, buffer, needed, out needed)) throw new Win32Exception();
                int count = Marshal.ReadInt32(buffer);
                for (int i = 0; i < count; i++) {
                    if (Marshal.ReadInt64(buffer, 4 + i * 12) == luid) {
                        return Marshal.ReadInt32(buffer, 12 + i * 12);
                    }
                }
                return -1;
            } finally {
                Marshal.FreeHGlobal(buffer);
            }
        } finally {
            CloseHandle(token);
        }
    }

    public static void SetDebugPrivilege(int attributes) {
        IntPtr token;
        if (!OpenProcessToken(new IntPtr(-1), 0x28, out token)) throw new Win32Exception();
        try {
            TokenPrivilege privilege = new TokenPrivilege { count = 1, attributes = attributes };
            if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out privilege.luid)) throw new Win32Exception();
            if (!AdjustTokenPrivileges(token, false, ref privilege, 0, IntPtr.Zero, IntPtr.Zero)) throw new Win32Exception();
        } finally {
            CloseHandle(token);
        }
    }

    public static uint ReadPriorityClassByPid(int pid) {
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            return GetPriorityClass(h);
        } finally {
            CloseHandle(h);
        }
    }

    public static void ApplySddl(IntPtr processHandle, string sddl) {
        RawSecurityDescriptor sd = new RawSecurityDescriptor(sddl);
        byte[] bytes = new byte[sd.BinaryLength];
        sd.GetBinaryForm(bytes, 0);
        if (!SetKernelObjectSecurity(processHandle, 4, bytes)) {
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }

    public static void KillAndClose(ref IntPtr handle) {
        if (handle == IntPtr.Zero) return;
        try {
            TerminateProcess(handle, 0);
            WaitForSingleObject(handle, 5000);
        } finally {
            CloseHandle(handle);
            handle = IntPtr.Zero;
        }
    }

    public sealed class PriorityKillWatcher : IDisposable {
        private IntPtr handle;
        private readonly uint expectedInitial;
        private volatile bool stopRequested;
        private readonly Thread worker;
        public volatile bool Triggered;
        public volatile uint ObservedPriority;
        public volatile int TerminateError;

        public PriorityKillWatcher(int pid, uint initialPriorityClass) {
            expectedInitial = initialPriorityClass;
            handle = OpenProcess(0x101401, false, pid);
            if (handle == IntPtr.Zero) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            worker = new Thread(Run);
            worker.IsBackground = true;
            worker.Start();
        }

        private void Run() {
            while (!stopRequested) {
                IntPtr h = handle;
                if (h == IntPtr.Zero) return;
                uint current = GetPriorityClass(h);
                if (current != 0 && current != expectedInitial) {
                    ObservedPriority = current;
                    Triggered = true;
                    if (!TerminateProcess(h, 0)) {
                        TerminateError = Marshal.GetLastWin32Error();
                    }
                    WaitForSingleObject(h, 5000);
                    CloseHandle(h);
                    handle = IntPtr.Zero;
                    return;
                }
                Thread.SpinWait(200);
            }
        }

        public void Dispose() {
            stopRequested = true;
            if (worker != null && worker.IsAlive) {
                worker.Join(5000);
            }
            IntPtr h = handle;
            if (h != IntPtr.Zero) {
                KillAndClose(ref h);
                handle = IntPtr.Zero;
            }
        }
    }

    public sealed class PriorityDenyWatcher : IDisposable {
        private IntPtr watchHandle;
        private readonly IntPtr denyHandle;
        private readonly string sddl;
        private readonly uint expectedInitial;
        private volatile bool stopRequested;
        private readonly Thread worker;
        public volatile bool Triggered;
        public volatile int ApplyError;

        public PriorityDenyWatcher(int watchPid, uint initialPriorityClass, IntPtr targetDenyHandle, string targetSddl) {
            expectedInitial = initialPriorityClass;
            denyHandle = targetDenyHandle;
            sddl = targetSddl;
            watchHandle = OpenProcess(0x1000, false, watchPid);
            if (watchHandle == IntPtr.Zero) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            worker = new Thread(Run);
            worker.IsBackground = true;
            worker.Start();
        }

        private void Run() {
            while (!stopRequested) {
                IntPtr h = watchHandle;
                if (h == IntPtr.Zero) return;
                uint current = GetPriorityClass(h);
                if (current != 0 && current != expectedInitial) {
                    Triggered = true;
                    try {
                        ApplySddl(denyHandle, sddl);
                    } catch (Win32Exception ex) {
                        ApplyError = ex.NativeErrorCode;
                    } catch {
                        ApplyError = -1;
                    }
                    return;
                }
                Thread.SpinWait(200);
            }
        }

        public void Dispose() {
            stopRequested = true;
            if (worker != null && worker.IsAlive) {
                worker.Join(5000);
            }
            IntPtr h = watchHandle;
            if (h != IntPtr.Zero) {
                CloseHandle(h);
                watchHandle = IntPtr.Zero;
            }
        }
    }

    public sealed class PoolSwapper : IDisposable {
        private readonly string eventName;
        private readonly int delayMs;
        private readonly string newExePath;
        private readonly string newArgs;
        private readonly int newCount;
        private readonly Thread worker;
        public readonly List<int> SpawnedPids = new List<int>();
        public volatile int ElapsedToSwapMs;

        public PoolSwapper(string exitEventName, int waitMs, string replacementExe, string replacementArgs, int count) {
            eventName = exitEventName;
            delayMs = waitMs;
            newExePath = replacementExe;
            newArgs = replacementArgs;
            newCount = count;
            worker = new Thread(Run);
            worker.IsBackground = true;
            worker.Start();
        }

        private void Run() {
            Stopwatch sw = Stopwatch.StartNew();
            if (delayMs > 0) Thread.Sleep(delayMs);
            try {
                using (EventWaitHandle ev = EventWaitHandle.OpenExisting(eventName)) {
                    ev.Set();
                }
            } catch { }
            ElapsedToSwapMs = (int)sw.ElapsedMilliseconds;
            Thread.Sleep(12);
            for (int i = 0; i < newCount; i++) {
                try {
                    ProcessStartInfo psi = new ProcessStartInfo(newExePath, newArgs);
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    Process p = Process.Start(psi);
                    SpawnedPids.Add(p.Id);
                    p.Dispose();
                } catch { }
            }
        }

        public void Wait(int timeoutMs) {
            if (worker != null && worker.IsAlive) worker.Join(timeoutMs);
        }

        public void Dispose() {
            Wait(10000);
        }
    }

    public sealed class PidReuseResult {
        public int ReusedPid;
        public string OldStartTimeUtc;
        public string NewStartTimeUtc;
        public int SpawnedOldCount;
        public int SpawnedNewCount;
        public Process LiveNewProcess;
    }

    public static PidReuseResult ForcePidReuse(string oldExePath, string oldArgs, string newExePath, string newArgs, int oldPoolSize, int maxNewSpawns) {
        Dictionary<int, string> freed = new Dictionary<int, string>();
        List<Process> olds = new List<Process>();
        try {
            for (int i = 0; i < oldPoolSize; i++) {
                ProcessStartInfo psi = new ProcessStartInfo(oldExePath, oldArgs);
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                Process p = Process.Start(psi);
                olds.Add(p);
                try {
                    freed[p.Id] = p.StartTime.ToUniversalTime().ToString("o");
                } catch {
                    freed[p.Id] = "";
                }
            }
        } finally {
            for (int i = 0; i < olds.Count; i++) {
                try {
                    if (!olds[i].HasExited) olds[i].Kill();
                    olds[i].WaitForExit(5000);
                } catch { }
                olds[i].Dispose();
            }
        }

        int spawned = 0;
        List<Process> batch = new List<Process>();
        try {
            while (spawned < maxNewSpawns) {
                batch.Clear();
                for (int i = 0; i < 40 && spawned < maxNewSpawns; i++) {
                    ProcessStartInfo psi = new ProcessStartInfo(newExePath, newArgs);
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    Process p = Process.Start(psi);
                    spawned++;
                    if (freed.ContainsKey(p.Id)) {
                        string newStart = "";
                        try { newStart = p.StartTime.ToUniversalTime().ToString("o"); } catch { }
                        for (int j = 0; j < batch.Count; j++) {
                            try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                            batch[j].Dispose();
                        }
                        batch.Clear();
                        return new PidReuseResult {
                            ReusedPid = p.Id,
                            OldStartTimeUtc = freed[p.Id],
                            NewStartTimeUtc = newStart,
                            SpawnedOldCount = freed.Count,
                            SpawnedNewCount = spawned,
                            LiveNewProcess = p
                        };
                    }
                    batch.Add(p);
                }
                for (int j = 0; j < batch.Count; j++) {
                    try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                    batch[j].Dispose();
                }
                batch.Clear();
            }
        } catch {
            for (int j = 0; j < batch.Count; j++) {
                try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                batch[j].Dispose();
            }
            throw;
        }
        return null;
    }

    public static Process SpawnUntilPidInSet(string exePath, string args, int[] targetPids, int maxSpawns, out int attempts) {
        HashSet<int> targets = new HashSet<int>(targetPids);
        attempts = 0;
        List<Process> batch = new List<Process>();
        try {
            while (attempts < maxSpawns) {
                batch.Clear();
                for (int i = 0; i < 40 && attempts < maxSpawns; i++) {
                    ProcessStartInfo psi = new ProcessStartInfo(exePath, args);
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    Process p = Process.Start(psi);
                    attempts++;
                    if (targets.Contains(p.Id)) {
                        for (int j = 0; j < batch.Count; j++) {
                            try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                            batch[j].Dispose();
                        }
                        batch.Clear();
                        return p;
                    }
                    batch.Add(p);
                }
                for (int j = 0; j < batch.Count; j++) {
                    try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                    batch[j].Dispose();
                }
                batch.Clear();
            }
        } catch {
            for (int j = 0; j < batch.Count; j++) {
                try { if (!batch[j].HasExited) batch[j].Kill(); batch[j].WaitForExit(5000); } catch { }
                batch[j].Dispose();
            }
            throw;
        }
        return null;
    }
}
"@

function Build-FixtureExecutable([string]$Path) {
    $source = @"
using System;
using System.Threading;
public static class ReproFixtureProgram {
    public static int Main(string[] args) {
        int ms = 60000;
        if (args.Length > 0) {
            int parsed;
            if (int.TryParse(args[0], out parsed) && parsed > 0) ms = parsed;
        }
        if (args.Length > 1 && !string.IsNullOrEmpty(args[1]) && args[1] != "-") {
            bool created;
            using (EventWaitHandle ev = new EventWaitHandle(false, EventResetMode.ManualReset, args[1], out created)) {
                ev.WaitOne(ms);
            }
            return 0;
        }
        Thread.Sleep(ms);
        return 0;
    }
}
"@
    $params = New-Object System.CodeDom.Compiler.CompilerParameters
    $params.GenerateExecutable = $true
    $params.OutputAssembly = $Path
    $params.ReferencedAssemblies.Add('System.dll') | Out-Null
    $provider = New-Object Microsoft.CSharp.CSharpCodeProvider
    try {
        $compiled = $provider.CompileAssemblyFromSource($params, $source)
        $errs = @($compiled.Errors | Where-Object { -not $_.IsWarning })
        if ($errs.Count -gt 0) { throw ('Fixture compile failed: ' + ($errs -join '; ')) }
    } finally {
        $provider.Dispose()
    }
}

function Start-Fixture([string]$ExePath, [string]$Arguments = '120000 -') {
    $psi = New-Object System.Diagnostics.ProcessStartInfo($ExePath, $Arguments)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $script:trackedProcs.Add($p) | Out-Null
    Start-Sleep -Milliseconds 100
    try { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal } catch { }
    try { Set-RooIndustriesProcessIoPriority $p 'Normal' } catch { }
    try { Set-RooIndustriesProcessMemoryPriority $p 5 } catch { }
    return $p
}

function Stop-TrackedProcess([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
        [void]$Process.WaitForExit(5000)
    } catch { }
    try { $Process.Dispose() } catch { }
}

function Invoke-ScriptCapture([string]$ScriptRelative, [string[]]$ScriptArgs) {
    $scriptPath = Join-Path $repoRoot $ScriptRelative
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $allArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath) + $ScriptArgs
    $psi.Arguments = Join-RooIndustriesWindowsArguments $allArgs
    $psi.WorkingDirectory = $repoRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(120000)) {
            try { $proc.Kill() } catch { }
            throw ('Timed out running ' + $ScriptRelative)
        }
        $proc.WaitForExit()
        $stdout = $outTask.Result
        $stderr = $errTask.Result
        $parsed = $null
        try { if (-not [string]::IsNullOrWhiteSpace($stdout)) { $parsed = $stdout | ConvertFrom-Json } } catch { }
        return [pscustomobject]@{
            exitCode = $proc.ExitCode
            stdout = $stdout
            stderr = $stderr
            json = $parsed
        }
    } finally {
        $proc.Dispose()
    }
}

function Invoke-OptimizerHost([string]$Action, [hashtable]$Request) {
    $dotnet = (Get-Command dotnet.exe -ErrorAction Stop).Source
    $hostDll = Join-Path $repoRoot 'backend\bin\optimizer\Optimizer.Host.dll'
    $Request['schemaVersion'] = 1
    $Request['repoRoot'] = $repoRoot
    $payload = $Request | ConvertTo-Json -Depth 16 -Compress
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $dotnet
    $psi.Arguments = Join-RooIndustriesWindowsArguments @($hostDll, $Action, '-')
    $psi.WorkingDirectory = $repoRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.StandardInput.Write($payload)
        $proc.StandardInput.Close()
        if (-not $proc.WaitForExit(60000)) {
            try { $proc.Kill() } catch { }
            throw ('Timed out running Optimizer.Host ' + $Action)
        }
        $proc.WaitForExit()
        $stdout = $outTask.Result
        $stderr = $errTask.Result
        $parsed = $null
        try { if (-not [string]::IsNullOrWhiteSpace($stdout)) { $parsed = $stdout | ConvertFrom-Json } } catch { }
        return [pscustomobject]@{
            exitCode = $proc.ExitCode
            stdout = $stdout
            stderr = $stderr
            json = $parsed
        }
    } finally {
        $proc.Dispose()
    }
}

function Capture-Call([scriptblock]$Block) {
    try {
        $val = & $Block
        return [pscustomobject]@{ threw = $false; result = $val; exceptionType = $null; nativeErrorCode = $null; message = $null }
    } catch {
        $ex = $_.Exception
        while ($ex -is [System.Management.Automation.MethodInvocationException] -and $ex.InnerException) { $ex = $ex.InnerException }
        $code = if ($ex -is [System.ComponentModel.Win32Exception]) { $ex.NativeErrorCode } else { $null }
        return [pscustomobject]@{ threw = $true; result = $null; exceptionType = $ex.GetType().FullName; nativeErrorCode = $code; message = $ex.Message }
    }
}

function Write-JsonUtf8([string]$Path, [object]$Value) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Value | ConvertTo-Json -Depth 20
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

$initialDebugPriv = [ReproNativeHelper]::DebugPrivilegeAttributes()

try {
    $baseExe = Join-Path $workRoot 'ReproProbe.exe'
    Build-FixtureExecutable $baseExe
    $exes = @{}
    foreach ($name in @('FixtureGame.exe','FixtureBg.exe','FixtureDenied.exe','FixturePolicyA.exe','FixturePolicyB.exe','FixturePolicyGpu.exe','FixturePolicyIo.exe','FixtureOld.exe','FixtureInnocent.exe','FixtureWorker.exe','FixtureCore.exe','FixtureCpuSet.exe')) {
        $dest = Join-Path $workRoot $name
        Copy-Item -LiteralPath $baseExe -Destination $dest
        $exes[$name] = $dest
    }

    $selfState = Get-RooIndustriesProcessControlState $PID $null
    Add-Section 'Env_Baseline' ([ordered]@{
        initialDebugPrivilegeAttributes = $initialDebugPriv
        selfPriorityClass = $selfState.priorityClass
        selfIoPriority = $selfState.ioPriority
        selfMemoryPriority = $selfState.memoryPriority
    })

    $deadSource = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $deadId = $deadSource.Id
    $deadView = Get-Process -Id $deadId
    Stop-TrackedProcess $deadSource
    $waitDead = [Diagnostics.Stopwatch]::StartNew()
    while ($null -ne (Get-Process -Id $deadId -ErrorAction SilentlyContinue) -and $waitDead.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 20 }

    $deniedProc = Start-Fixture $exes['FixtureDenied.exe'] '120000 -'
    $deniedView = Get-Process -Id $deniedProc.Id
    $denySddlAll = 'D:(D;;0x1600;;;WD)(A;;0x1FFFFF;;;OW)(A;;0x1FFFFF;;;SY)(A;;0x1FFFFF;;;BA)'
    [ReproNativeHelper]::ApplySddl($deniedProc.Handle, $denySddlAll)
    try {
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege(0) }
        $test11 = [ordered]@{
            exitedPid = $deadId
            exitedDirectOpen = Capture-Call { $h = Open-RooIndustriesProcessControlHandle $deadView 0x200; [RooIndustriesNativeProcessControl]::CloseHandle($h) | Out-Null }
            exitedSetMemory = Capture-Call { Set-RooIndustriesProcessMemoryPriority $deadView 2 }
            exitedGetIo = Capture-Call { Get-RooIndustriesProcessIoPriority $deadView }
            exitedSetIo = Capture-Call { Set-RooIndustriesProcessIoPriority $deadView 'Low' }
            exitedGetGpu = Capture-Call { Get-RooIndustriesProcessGpuPriority $deadView -ForControl }
            exitedSetGpu = Capture-Call { Set-RooIndustriesProcessGpuPriority $deadView 'BelowNormal' }
            exitedQuerySnapshot = Capture-Call { Get-RooIndustriesProcessQuerySnapshot $deadView }
            exitedGetMemory = Capture-Call { Get-RooIndustriesProcessMemoryPriority $deadView }
            exitedControlState = Get-RooIndustriesProcessControlState $deadId $null
            deniedPid = $deniedProc.Id
            deniedDirectOpenSet = Capture-Call { $h = Open-RooIndustriesProcessControlHandle $deniedView 0x200; [RooIndustriesNativeProcessControl]::CloseHandle($h) | Out-Null }
            deniedDirectOpenQuery = Capture-Call { $h = Open-RooIndustriesProcessControlHandle $deniedView 0x1000; [RooIndustriesNativeProcessControl]::CloseHandle($h) | Out-Null }
            deniedSetMemory = Capture-Call { Set-RooIndustriesProcessMemoryPriority $deniedView 2 }
            deniedGetIo = Capture-Call { Get-RooIndustriesProcessIoPriority $deniedView }
            deniedSetIo = Capture-Call { Set-RooIndustriesProcessIoPriority $deniedView 'Low' }
            deniedGetGpu = Capture-Call { Get-RooIndustriesProcessGpuPriority $deniedView -ForControl }
            deniedSetGpu = Capture-Call { Set-RooIndustriesProcessGpuPriority $deniedView 'BelowNormal' }
            deniedQuerySnapshot = Capture-Call { Get-RooIndustriesProcessQuerySnapshot $deniedView }
            deniedGetMemory = Capture-Call { Get-RooIndustriesProcessMemoryPriority $deniedView }
        }
    } finally {
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege($initialDebugPriv -band 2) }
    }
    $deadView.Dispose()
    $deniedView.Dispose()
    Stop-TrackedProcess $deniedProc
    Add-Section 'Test1_1_DirectOpenAndCallers' $test11

    $profilePath12 = Join-Path $workRoot 'profile-12.json'
    $protectedPath = Join-Path $repoRoot 'backend\profiles\protected-processes.json'
    $profile12 = [ordered]@{
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        profileId = 'repro-game-profile'
        name = 'Repro Game Profile'
        profileKind = 'process-controls'
        risk = 'medium'
        protectedCatalogPath = $protectedPath
        foregroundGame = [ordered]@{
            ruleId = 'boost-repro-game'
            processNames = @('FixtureGame.exe')
            priorityClass = 'AboveNormal'
            ioPriority = 'Normal'
            memoryPriority = 5
            affinityMask = 1
            reason = 'Repro game boost'
            reasonCodes = @('REPRO_GAME_BOOST')
        }
        targetGames = @([ordered]@{ gameId = 'repro'; displayName = 'FixtureGame'; processNames = @('FixtureGame.exe'); priorityClass = 'AboveNormal' })
        protectedCompanions = @()
        protectedPreviewProcessNames = @()
        safeCandidates = @()
        rules = @(
            [ordered]@{
                ruleId = 'demote-repro-bg'
                enabled = $true
                match = [ordered]@{ processNames = @('FixtureBg.exe') }
                action = [ordered]@{ actionType = 'setPriority'; priorityClass = 'BelowNormal'; memoryPriority = 2; reason = 'Repro background demote' }
                risk = 'low'
            }
        )
    }
    Write-JsonUtf8 $profilePath12 $profile12

    $state12a = Join-Path $workRoot 'state-12a'
    $bg12a = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $bg12aInitial = Get-RooIndustriesProcessControlState $bg12a.Id $null
    $game12a = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $game12a.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Set-RooIndustriesProcessIoPriority $game12a 'Low'
    Set-RooIndustriesProcessMemoryPriority $game12a 2
    $game12aId = $game12a.Id
    $game12aInitPrio = [ReproNativeHelper]::ReadPriorityClassByPid($game12aId)
    $watcher12a = New-Object ReproNativeHelper+PriorityKillWatcher($game12aId, $game12aInitPrio)
    $script:trackedWatchers.Add($watcher12a) | Out-Null
    $game12a.Dispose()

    $apply12a = Invoke-ScriptCapture 'backend\scripts\Apply-ProcessProfile.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-StateRoot', $state12a, '-ConfirmApply')
    $watcher12a.Dispose()
    $bgAfterApply12a = Get-RooIndustriesProcessControlState $bg12a.Id $null
    $backup12aPath = if ($apply12a.json -and $apply12a.json.backup) { [string]$apply12a.json.backup.location } else { $null }
    $restore12a = if ($backup12aPath -and (Test-Path -LiteralPath $backup12aPath)) {
        Invoke-ScriptCapture 'backend\scripts\Restore-ProcessProfileBackup.ps1' @('-BackupPath', $backup12aPath, '-ConfirmApply')
    } else { $null }
    $bgAfterRestore12a = Get-RooIndustriesProcessControlState $bg12a.Id $null
    Stop-TrackedProcess $bg12a
    Add-Section 'Test1_2a_ApplyProcessProfile_MidApplyExit' ([ordered]@{
        watcherTriggered = $watcher12a.Triggered
        observedPriority = $watcher12a.ObservedPriority
        exitCode = $apply12a.exitCode
        status = if ($apply12a.json) { $apply12a.json.status } else { $null }
        resultStatus = if ($apply12a.json -and $apply12a.json.result) { $apply12a.json.result.status } else { $null }
        resultSummary = if ($apply12a.json -and $apply12a.json.result) { $apply12a.json.result.summary } else { $null }
        changedItems = if ($apply12a.json -and $apply12a.json.result) { @($apply12a.json.result.changedItems | ForEach-Object { @{ processName=$_.processName; appliedControls=@($_.appliedControls | ForEach-Object { $_.control }) } }) } else { @() }
        skippedItems = if ($apply12a.json -and $apply12a.json.result) { @($apply12a.json.result.skippedItems | ForEach-Object { @{ processName=$_.processName; category=$_.category; reason=$_.reason } }) } else { @() }
        backupLocation = $backup12aPath
        bgInitial = @{ priorityClass=$bg12aInitial.priorityClass; memoryPriority=$bg12aInitial.memoryPriority }
        bgAfterApply = @{ priorityClass=$bgAfterApply12a.priorityClass; memoryPriority=$bgAfterApply12a.memoryPriority }
        restoreStatus = if ($restore12a -and $restore12a.json) { $restore12a.json.status } else { $null }
        restoreSummary = if ($restore12a -and $restore12a.json -and $restore12a.json.result) { $restore12a.json.result.summary } else { $null }
        bgAfterRestore = @{ priorityClass=$bgAfterRestore12a.priorityClass; memoryPriority=$bgAfterRestore12a.memoryPriority }
    })

    $state12b = Join-Path $workRoot 'state-12b'
    $bg12b = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $game12b = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $game12b.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Set-RooIndustriesProcessIoPriority $game12b 'Low'
    Set-RooIndustriesProcessMemoryPriority $game12b 2
    $prev12b = Invoke-ScriptCapture 'backend\scripts\Preview-ProcessProfile.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe')
    $prevOrder12b = @($prev12b.json.preview | Where-Object { $_.requiresConfirmation -eq $true } | ForEach-Object { [string]$_.processName })
    $firstName12b = if ($prevOrder12b.Count -ge 2) { $prevOrder12b[0] } else { 'FixtureBg.exe' }
    $firstProc12b = if ($firstName12b -ieq 'FixtureGame.exe') { $game12b } else { $bg12b }
    $secondProc12b = if ($firstName12b -ieq 'FixtureGame.exe') { $bg12b } else { $game12b }
    $firstInitPrio12b = [ReproNativeHelper]::ReadPriorityClassByPid($firstProc12b.Id)
    $firstInitialState12b = Get-RooIndustriesProcessControlState $firstProc12b.Id $null
    $denyWatcher12b = New-Object ReproNativeHelper+PriorityDenyWatcher($firstProc12b.Id, $firstInitPrio12b, $secondProc12b.Handle, $denySddlAll)
    $script:trackedWatchers.Add($denyWatcher12b) | Out-Null
    try {
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege(0) }
        $apply12b = Invoke-ScriptCapture 'backend\scripts\Apply-ProcessProfile.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-StateRoot', $state12b, '-ConfirmApply')
    } finally {
        $denyWatcher12b.Dispose()
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege($initialDebugPriv -band 2) }
    }
    $firstAfterApply12b = Get-RooIndustriesProcessControlState $firstProc12b.Id $null
    $diskBackup12b = Get-ChildItem -LiteralPath $state12b -Filter 'backup.json' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
    $restore12b = if ($diskBackup12b) {
        Invoke-ScriptCapture 'backend\scripts\Restore-ProcessProfileBackup.ps1' @('-BackupPath', $diskBackup12b.FullName, '-ConfirmApply')
    } else { $null }
    $firstAfterRestore12b = Get-RooIndustriesProcessControlState $firstProc12b.Id $null
    Stop-TrackedProcess $game12b
    Stop-TrackedProcess $bg12b
    Add-Section 'Test1_2b_ApplyProcessProfile_Line48ThrowAfterFirstChanged' ([ordered]@{
        previewOrder = $prevOrder12b
        firstProcessName = $firstName12b
        denyWatcherTriggered = $denyWatcher12b.Triggered
        denyWatcherError = $denyWatcher12b.ApplyError
        exitCode = $apply12b.exitCode
        envelopeStatus = if ($apply12b.json) { $apply12b.json.status } else { $null }
        envelopeBackupIsNull = ($null -eq $apply12b.json -or $null -eq $apply12b.json.backup)
        envelopeErrors = if ($apply12b.json) { @($apply12b.json.errors | ForEach-Object { @{ code=$_.code; message=$_.message } }) } else { @() }
        diskBackupExists = ($null -ne $diskBackup12b)
        firstInitial = @{ priorityClass=$firstInitialState12b.priorityClass; memoryPriority=$firstInitialState12b.memoryPriority }
        firstAfterApply = @{ priorityClass=$firstAfterApply12b.priorityClass; memoryPriority=$firstAfterApply12b.memoryPriority }
        restoreFromDiskBackupStatus = if ($restore12b -and $restore12b.json) { $restore12b.json.status } else { $null }
        firstAfterRestore = @{ priorityClass=$firstAfterRestore12b.priorityClass; memoryPriority=$firstAfterRestore12b.memoryPriority }
    })

    $state13 = Join-Path $workRoot 'state-13'
    $bg13 = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $bg13Initial = Get-RooIndustriesProcessControlState $bg13.Id $null
    $game13 = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $game13.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Set-RooIndustriesProcessIoPriority $game13 'Low'
    Set-RooIndustriesProcessMemoryPriority $game13 2
    $gtPreview13 = Invoke-ScriptCapture 'backend\scripts\Start-GameTuneSession.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1')
    $reviewPath13 = Join-Path $workRoot 'gt-review-13.json'
    Write-JsonUtf8 $reviewPath13 $gtPreview13.json.review
    $reviewHash13 = (Get-FileHash -LiteralPath $reviewPath13 -Algorithm SHA256).Hash.ToLowerInvariant()
    $game13Id = $game13.Id
    $game13InitPrio = [ReproNativeHelper]::ReadPriorityClassByPid($game13Id)
    $watcher13 = New-Object ReproNativeHelper+PriorityKillWatcher($game13Id, $game13InitPrio)
    $script:trackedWatchers.Add($watcher13) | Out-Null
    $game13.Dispose()
    $gtApply13 = Invoke-ScriptCapture 'backend\scripts\Start-GameTuneSession.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-ReviewPath', $reviewPath13, '-ReviewSha256', $reviewHash13, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state13, '-ConfirmApply')
    $watcher13.Dispose()
    $bgAfterGt13 = Get-RooIndustriesProcessControlState $bg13.Id $null
    $gtStop13 = if ($gtApply13.json -and $gtApply13.json.sessionPath) {
        Invoke-ScriptCapture 'backend\scripts\Stop-GameTuneSession.ps1' @('-SessionPath', [string]$gtApply13.json.sessionPath, '-ConfirmApply')
    } else { $null }
    $bgAfterGtStop13 = Get-RooIndustriesProcessControlState $bg13.Id $null
    Stop-TrackedProcess $bg13
    Add-Section 'Test1_3_GameTune_MidApplyExit' ([ordered]@{
        watcherTriggered = $watcher13.Triggered
        exitCode = $gtApply13.exitCode
        status = if ($gtApply13.json) { $gtApply13.json.status } else { $null }
        resultStatus = if ($gtApply13.json -and $gtApply13.json.result) { $gtApply13.json.result.status } else { $null }
        resultSummary = if ($gtApply13.json -and $gtApply13.json.result) { $gtApply13.json.result.summary } else { $null }
        errors = if ($gtApply13.json) { @($gtApply13.json.errors | ForEach-Object { @{ code=$_.code; message=$_.message } }) } else { @() }
        restorable = if ($gtApply13.json) { $gtApply13.json.restorable } else { $null }
        changedItems = if ($gtApply13.json) { @($gtApply13.json.changedItems | ForEach-Object { @{ processName=$_.processName; appliedControls=@($_.appliedControls | ForEach-Object { $_.control }) } }) } else { @() }
        skippedItems = if ($gtApply13.json) { @($gtApply13.json.skippedItems | ForEach-Object { @{ processName=$_.processName; reason=$_.reason } }) } else { @() }
        bgInitial = @{ priorityClass=$bg13Initial.priorityClass; memoryPriority=$bg13Initial.memoryPriority }
        bgAfterApply = @{ priorityClass=$bgAfterGt13.priorityClass; memoryPriority=$bgAfterGt13.memoryPriority }
        stopStatus = if ($gtStop13 -and $gtStop13.json) { $gtStop13.json.status } else { $null }
        stopSummary = if ($gtStop13 -and $gtStop13.json -and $gtStop13.json.result) { $gtStop13.json.result.summary } else { $null }
        bgAfterStop = @{ priorityClass=$bgAfterGtStop13.priorityClass; memoryPriority=$bgAfterGtStop13.memoryPriority }
    })

    $state13b = Join-Path $workRoot 'state-13b'
    $bg13b = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $game13b = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $game13b.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Set-RooIndustriesProcessIoPriority $game13b 'Low'
    Set-RooIndustriesProcessMemoryPriority $game13b 2
    $game13bId = $game13b.Id
    $game13bInitPrio = [ReproNativeHelper]::ReadPriorityClassByPid($game13bId)
    $watcher13b = New-Object ReproNativeHelper+PriorityKillWatcher($game13bId, $game13bInitPrio)
    $script:trackedWatchers.Add($watcher13b) | Out-Null
    $game13b.Dispose()
    $gtApply13b = Invoke-ScriptCapture 'backend\scripts\Start-GameTuneSession.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state13b, '-ConfirmApply')
    $watcher13b.Dispose()
    $bgAfterGt13b = Get-RooIndustriesProcessControlState $bg13b.Id $null
    $gtStop13b = if ($gtApply13b.json -and $gtApply13b.json.sessionPath) {
        Invoke-ScriptCapture 'backend\scripts\Stop-GameTuneSession.ps1' @('-SessionPath', [string]$gtApply13b.json.sessionPath, '-ConfirmApply')
    } else { $null }
    $bgAfterGtStop13b = Get-RooIndustriesProcessControlState $bg13b.Id $null
    Stop-TrackedProcess $bg13b
    Add-Section 'Test1_3b_GameTune_NoReviewMidApplyExit' ([ordered]@{
        watcherTriggered = $watcher13b.Triggered
        status = if ($gtApply13b.json) { $gtApply13b.json.status } else { $null }
        changedItems = if ($gtApply13b.json) { @($gtApply13b.json.changedItems | ForEach-Object { @{ processName=$_.processName; appliedControls=@($_.appliedControls | ForEach-Object { $_.control }) } }) } else { @() }
        skippedItems = if ($gtApply13b.json) { @($gtApply13b.json.skippedItems | ForEach-Object { @{ processName=$_.processName; reason=$_.reason } }) } else { @() }
        bgAfterApply = @{ priorityClass=$bgAfterGt13b.priorityClass; memoryPriority=$bgAfterGt13b.memoryPriority }
        stopStatus = if ($gtStop13b -and $gtStop13b.json) { $gtStop13b.json.status } else { $null }
        bgAfterStop = @{ priorityClass=$bgAfterGtStop13b.priorityClass; memoryPriority=$bgAfterGtStop13b.memoryPriority }
    })

    $state14 = Join-Path $workRoot 'state-14'
    $policyProfile14Path = Join-Path $workRoot 'policy-14.json'
    $policyProfile14 = [ordered]@{
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        profileId = 'repro-policy-14'
        name = 'Repro Policy 14'
        profileKind = 'persistent-process-policy'
        risk = 'low'
        protectedCatalogPath = $protectedPath
        policy = [ordered]@{
            session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
            safety = [ordered]@{
                confirmedApplyRequiresRuleAllow = $true
                confirmedApplyRequiresPathRoot = $true
                confirmedApplyPathRoots = @($workRoot)
            }
            protectedProcesses = @()
            rules = @(
                [ordered]@{
                    ruleId = 'repro-policy-a'
                    enabled = $true
                    allowConfirmedApply = $true
                    match = [ordered]@{ processNames = @('FixturePolicyA.exe') }
                    controls = [ordered]@{ priorityClass = 'BelowNormal'; ioPriority = 'Low'; affinityMask = 1 }
                    reason = 'Repro policy A'
                    risk = 'low'
                },
                [ordered]@{
                    ruleId = 'repro-policy-b'
                    enabled = $true
                    allowConfirmedApply = $true
                    match = [ordered]@{ processNames = @('FixturePolicyB.exe') }
                    controls = [ordered]@{ priorityClass = 'BelowNormal'; ioPriority = 'Low' }
                    reason = 'Repro policy B'
                    risk = 'low'
                }
            )
        }
    }
    Write-JsonUtf8 $policyProfile14Path $policyProfile14
    $polA14 = Start-Fixture $exes['FixturePolicyA.exe'] '120000 -'
    $polB14 = Start-Fixture $exes['FixturePolicyB.exe'] '120000 -'
    $polB14Initial = Get-RooIndustriesProcessControlState $polB14.Id $null
    $polA14Id = $polA14.Id
    $polA14InitPrio = [ReproNativeHelper]::ReadPriorityClassByPid($polA14Id)
    $watcher14 = New-Object ReproNativeHelper+PriorityKillWatcher($polA14Id, $polA14InitPrio)
    $script:trackedWatchers.Add($watcher14) | Out-Null
    $polA14.Dispose()
    $polApply14 = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $policyProfile14Path, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state14, '-ConfirmApply')
    $watcher14.Dispose()
    $polB14AfterApply = Get-RooIndustriesProcessControlState $polB14.Id $null
    $polStop14 = if ($polApply14.json -and $polApply14.json.sessionPath) {
        Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$polApply14.json.sessionPath, '-ConfirmApply')
    } else { $null }
    $polB14AfterStop = Get-RooIndustriesProcessControlState $polB14.Id $null
    Stop-TrackedProcess $polB14
    Add-Section 'Test1_4_ProcessPolicy_MidApplyExit' ([ordered]@{
        watcherTriggered = $watcher14.Triggered
        exitCode = $polApply14.exitCode
        status = if ($polApply14.json) { $polApply14.json.status } else { $null }
        changedItems = if ($polApply14.json) { @($polApply14.json.changedItems | ForEach-Object { @{ processName=$_.processName; appliedControls=@($_.appliedControls | ForEach-Object { $_.control }) } }) } else { @() }
        skippedItems = if ($polApply14.json) { @($polApply14.json.skippedItems | ForEach-Object { @{ processName=$_.processName; reason=$_.reason } }) } else { @() }
        polBInitial = @{ priorityClass=$polB14Initial.priorityClass; ioPriority=$polB14Initial.ioPriority }
        polBAfterApply = @{ priorityClass=$polB14AfterApply.priorityClass; ioPriority=$polB14AfterApply.ioPriority }
        stopStatus = if ($polStop14 -and $polStop14.json) { $polStop14.json.status } else { $null }
        polBAfterStop = @{ priorityClass=$polB14AfterStop.priorityClass; ioPriority=$polB14AfterStop.ioPriority }
    })

    $state15 = Join-Path $workRoot 'state-15'
    $bg15 = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $game15 = Start-Fixture $exes['FixtureGame.exe'] '120000 -'
    $game15.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Set-RooIndustriesProcessIoPriority $game15 'Low'
    Set-RooIndustriesProcessMemoryPriority $game15 2
    $apply15 = Invoke-ScriptCapture 'backend\scripts\Apply-ProcessProfile.ps1' @('-ProfilePath', $profilePath12, '-TargetGameProcessName', 'FixtureGame.exe', '-StateRoot', $state15, '-ConfirmApply')
    $backup15Path = [string]$apply15.json.backup.location
    $game15Id = $game15.Id
    $game15AfterApplyPrio = [ReproNativeHelper]::ReadPriorityClassByPid($game15Id)
    $watcher15 = New-Object ReproNativeHelper+PriorityKillWatcher($game15Id, $game15AfterApplyPrio)
    $script:trackedWatchers.Add($watcher15) | Out-Null
    $game15.Dispose()
    $restore15First = Invoke-ScriptCapture 'backend\scripts\Restore-ProcessProfileBackup.ps1' @('-BackupPath', $backup15Path, '-ConfirmApply')
    $watcher15.Dispose()
    $bgAfterRestore15First = Get-RooIndustriesProcessControlState $bg15.Id $null
    $restore15Second = Invoke-ScriptCapture 'backend\scripts\Restore-ProcessProfileBackup.ps1' @('-BackupPath', $backup15Path, '-ConfirmApply')
    $bgAfterRestore15Second = Get-RooIndustriesProcessControlState $bg15.Id $null
    Stop-TrackedProcess $bg15
    Add-Section 'Test1_5_RestoreProcessProfile_MidRestoreExit' ([ordered]@{
        watcherTriggered = $watcher15.Triggered
        firstRestoreStatus = if ($restore15First.json) { $restore15First.json.status } else { $null }
        firstRestorePendingCount = if ($restore15First.json -and $restore15First.json.result) { $restore15First.json.result.restorePendingCount } else { $null }
        firstRestoreSummary = if ($restore15First.json -and $restore15First.json.result) { $restore15First.json.result.summary } else { $null }
        firstRestoreSkipped = if ($restore15First.json -and $restore15First.json.result) { @($restore15First.json.result.skippedItems | ForEach-Object { @{ processName=$_.processName; category=$_.category; reason=$_.reason } }) } else { @() }
        bgAfterFirstRestore = @{ priorityClass=$bgAfterRestore15First.priorityClass; memoryPriority=$bgAfterRestore15First.memoryPriority }
        secondRestoreStatus = if ($restore15Second.json) { $restore15Second.json.status } else { $null }
        secondRestorePendingCount = if ($restore15Second.json -and $restore15Second.json.result) { $restore15Second.json.result.restorePendingCount } else { $null }
        secondRestoreSummary = if ($restore15Second.json -and $restore15Second.json.result) { $restore15Second.json.result.summary } else { $null }
        bgAfterSecondRestore = @{ priorityClass=$bgAfterRestore15Second.priorityClass; memoryPriority=$bgAfterRestore15Second.memoryPriority }
    })

    $coreOps = Join-Path $workRoot 'core-ops'
    New-Item -ItemType Directory -Path $coreOps -Force | Out-Null
    $corePolicyRoot = Join-Path $coreOps 'policy-root'
    New-Item -ItemType Directory -Path $corePolicyRoot -Force | Out-Null

    $coreA = Start-Fixture $exes['FixtureCore.exe'] '120000 -'
    $coreAPreviewPath = Join-Path $coreOps 'preview-a.json'
    $coreAJournalPath = Join-Path $coreOps 'journal-a.json'
    $coreAPreview = Invoke-OptimizerHost 'process-preview' @{
        processId = $coreA.Id
        controls = @{ cpuPriority = 'AboveNormal'; ioPriority = 1 }
        outputPath = $coreAPreviewPath
    }
    $coreAHash = (Get-FileHash -LiteralPath $coreAPreviewPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Stop-TrackedProcess $coreA
    $coreAApply = Invoke-OptimizerHost 'process-apply' @{
        previewPath = $coreAPreviewPath
        reviewHash = $coreAHash
        journalPath = $coreAJournalPath
        policyRoot = $corePolicyRoot
        confirm = $true
    }

    $coreB = Start-Fixture $exes['FixtureCore.exe'] '120000 -'
    $coreBPreviewPath = Join-Path $coreOps 'preview-b.json'
    $coreBJournalPath = Join-Path $coreOps 'journal-b.json'
    $coreBPreview = Invoke-OptimizerHost 'process-preview' @{
        processId = $coreB.Id
        controls = @{ cpuPriority = 'AboveNormal'; ioPriority = 1; memoryPriority = 2 }
        outputPath = $coreBPreviewPath
    }
    $coreBHash = (Get-FileHash -LiteralPath $coreBPreviewPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $coreBId = $coreB.Id
    $coreBInitPrio = [ReproNativeHelper]::ReadPriorityClassByPid($coreBId)
    $watcherCoreB = New-Object ReproNativeHelper+PriorityKillWatcher($coreBId, $coreBInitPrio)
    $script:trackedWatchers.Add($watcherCoreB) | Out-Null
    $coreB.Dispose()
    $coreBApply = Invoke-OptimizerHost 'process-apply' @{
        previewPath = $coreBPreviewPath
        reviewHash = $coreBHash
        journalPath = $coreBJournalPath
        policyRoot = $corePolicyRoot
        confirm = $true
    }
    $watcherCoreB.Dispose()
    $coreBJournalDisk = if (Test-Path -LiteralPath $coreBJournalPath) { Get-Content -LiteralPath $coreBJournalPath -Raw | ConvertFrom-Json } else { $null }

    $cpuSetProc = Start-Fixture $exes['FixtureCpuSet.exe'] '120000 -'
    $cpuSetPreviewPath = Join-Path $coreOps 'cpusets-preview.json'
    $cpuSetJournalPath = Join-Path $coreOps 'cpusets-journal.json'
    $cpuSetStatus = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Status', '-TargetProcessId', [string]$cpuSetProc.Id)
    $firstCpuSetId = if ($cpuSetStatus.json -and $cpuSetStatus.json.data -and $cpuSetStatus.json.data.topology.Count -gt 0) { [uint32]$cpuSetStatus.json.data.topology[0].id } else { [uint32]256 }
    $cpuSetPrev = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Preview', '-TargetProcessId', [string]$cpuSetProc.Id, '-CpuSetId', [string]$firstCpuSetId, '-OutputPath', $cpuSetPreviewPath)
    $cpuSetHash = (Get-FileHash -LiteralPath $cpuSetPreviewPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Stop-TrackedProcess $cpuSetProc
    $cpuSetApplyExited = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Apply', '-InputPath', $cpuSetPreviewPath, '-ReviewSha256', $cpuSetHash, '-JournalPath', $cpuSetJournalPath, '-ConfirmApply')

    $cpuSetProc2 = Start-Fixture $exes['FixtureCpuSet.exe'] '120000 -'
    $cpuSetPreview2Path = Join-Path $coreOps 'cpusets-preview-2.json'
    $cpuSetJournal2Path = Join-Path $coreOps 'cpusets-journal-2.json'
    $cpuSetPrev2 = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Preview', '-TargetProcessId', [string]$cpuSetProc2.Id, '-CpuSetId', [string]$firstCpuSetId, '-OutputPath', $cpuSetPreview2Path)
    $cpuSetHash2 = (Get-FileHash -LiteralPath $cpuSetPreview2Path -Algorithm SHA256).Hash.ToLowerInvariant()
    $cpuSetApply2 = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Apply', '-InputPath', $cpuSetPreview2Path, '-ReviewSha256', $cpuSetHash2, '-JournalPath', $cpuSetJournal2Path, '-ConfirmApply')
    Stop-TrackedProcess $cpuSetProc2
    $cpuSetRestoreExited = Invoke-ScriptCapture 'backend\scripts\Invoke-ProcessCpuSets.ps1' @('-Action', 'Restore', '-JournalPath', $cpuSetJournal2Path, '-ConfirmApply')

    Add-Section 'Test1_6_NativeEngineAndCpuSets' ([ordered]@{
        engineExitBeforeApply = @{ exitCode=$coreAApply.exitCode; status=if($coreAApply.json){$coreAApply.json.status}else{$null}; error=if($coreAApply.json){$coreAApply.json.error}else{$coreAApply.stderr}; journalExists=(Test-Path -LiteralPath $coreAJournalPath) }
        engineMidApplyExit = @{ watcherTriggered=$watcherCoreB.Triggered; observedPriority=$watcherCoreB.ObservedPriority; exitCode=$coreBApply.exitCode; hostStatus=if($coreBApply.json){$coreBApply.json.status}else{$null}; error=if($coreBApply.json){$coreBApply.json.error}else{$coreBApply.stderr}; journalStatus=if($coreBJournalDisk){$coreBJournalDisk.status}else{$null}; changes=if($coreBJournalDisk){@($coreBJournalDisk.changes | ForEach-Object { @{ name=$_.name; status=$_.status; error=$_.error } })}else{@()} }
        cpuSetsExitBeforeApply = @{ exitCode=$cpuSetApplyExited.exitCode; status=if($cpuSetApplyExited.json){$cpuSetApplyExited.json.status}else{$null}; errors=if($cpuSetApplyExited.json){$cpuSetApplyExited.json.errors}else{$null} }
        cpuSetsApply2Status = if($cpuSetApply2.json){$cpuSetApply2.json.status}else{$null}
        cpuSetsExitBeforeRestore = @{ exitCode=$cpuSetRestoreExited.exitCode; status=if($cpuSetRestoreExited.json){$cpuSetRestoreExited.json.status}else{$null}; restoreAvailable=if($cpuSetRestoreExited.json){$cpuSetRestoreExited.json.restoreAvailable}else{$null}; errors=if($cpuSetRestoreExited.json){$cpuSetRestoreExited.json.errors}else{$null} }
    })

    $gpuProc = Start-Fixture $exes['FixturePolicyGpu.exe'] '120000 -'
    $gpuReadNoControl = Capture-Call { Get-RooIndustriesProcessGpuPriority $gpuProc }
    $gpuReadForControl = Capture-Call { Get-RooIndustriesProcessGpuPriority $gpuProc -ForControl }
    $gpuTestResult = [ordered]@{
        probeWithoutForControl = $gpuReadNoControl
        probeWithForControl = $gpuReadForControl
    }
    if (-not $gpuReadForControl.threw -and $gpuReadForControl.result.available) {
        $origGpu = [string]$gpuReadForControl.result.name
        $targetGpu = if ($origGpu -eq 'BelowNormal') { 'Normal' } else { 'BelowNormal' }
        $state21 = Join-Path $workRoot 'state-21'
        $policy21Path = Join-Path $workRoot 'policy-21.json'
        Write-JsonUtf8 $policy21Path ([ordered]@{
            schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = 'repro-policy-gpu'; name = 'Repro Policy GPU'; profileKind = 'persistent-process-policy'; risk = 'low'; protectedCatalogPath = $protectedPath
            policy = [ordered]@{
                session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
                safety = [ordered]@{ confirmedApplyRequiresRuleAllow = $true; confirmedApplyRequiresPathRoot = $true; confirmedApplyPathRoots = @($workRoot) }
                protectedProcesses = @()
                rules = @([ordered]@{
                    ruleId = 'repro-gpu-rule'; enabled = $true; allowConfirmedApply = $true
                    match = [ordered]@{ processNames = @('FixturePolicyGpu.exe') }
                    controls = [ordered]@{ gpuPriority = $targetGpu }
                    reason = 'Repro GPU priority'; risk = 'low'
                })
            }
        })
        $gpuApply = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $policy21Path, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state21, '-ConfirmApply')
        $gpuLiveAfterApply = (Get-RooIndustriesProcessGpuPriority $gpuProc -ForControl).name
        $gpuBackupPath = if ($gpuApply.json) { [string]$gpuApply.json.backupManifestPath } else { $null }
        $gpuBackupJson = if ($gpuBackupPath -and (Test-Path -LiteralPath $gpuBackupPath)) { Get-Content -LiteralPath $gpuBackupPath -Raw | ConvertFrom-Json } else { $null }
        $gpuStop1 = if ($gpuApply.json -and $gpuApply.json.sessionPath) { Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$gpuApply.json.sessionPath, '-ConfirmApply') } else { $null }
        $gpuLiveAfterStop1 = (Get-RooIndustriesProcessGpuPriority $gpuProc -ForControl).name
        $gpuStop2 = if ($gpuBackupPath) { Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-BackupPath', $gpuBackupPath, '-ConfirmApply') } else { $null }
        $gpuLiveAfterStop2 = (Get-RooIndustriesProcessGpuPriority $gpuProc -ForControl).name
        try { Set-RooIndustriesProcessGpuPriority $gpuProc $origGpu } catch { }
        $gpuTestResult['initialGpu'] = $origGpu
        $gpuTestResult['targetGpu'] = $targetGpu
        $gpuTestResult['applyStatus'] = if ($gpuApply.json) { $gpuApply.json.status } else { $null }
        $gpuTestResult['backupOriginalGpuPriority'] = if ($gpuBackupJson -and $gpuBackupJson.snapshots.Count -gt 0) { $gpuBackupJson.snapshots[0].originalGpuPriority } else { 'no-snapshot' }
        $gpuTestResult['liveAfterApply'] = $gpuLiveAfterApply
        $gpuTestResult['stop1Status'] = if ($gpuStop1 -and $gpuStop1.json) { $gpuStop1.json.status } else { $null }
        $gpuTestResult['stop1Restorable'] = if ($gpuStop1 -and $gpuStop1.json) { $gpuStop1.json.restorable } else { $null }
        $gpuTestResult['stop1RestoredCount'] = if ($gpuStop1 -and $gpuStop1.json) { @($gpuStop1.json.restoredItems).Count } else { $null }
        $gpuTestResult['stop1PreviewReason'] = if ($gpuStop1 -and $gpuStop1.json -and $gpuStop1.json.preview.Count -gt 0) { $gpuStop1.json.preview[0].reason } else { $null }
        $gpuTestResult['liveAfterStop1'] = $gpuLiveAfterStop1
        $gpuTestResult['stop2RestoredCount'] = if ($gpuStop2 -and $gpuStop2.json) { @($gpuStop2.json.restoredItems).Count } else { $null }
        $gpuTestResult['liveAfterStop2'] = $gpuLiveAfterStop2
    }
    Stop-TrackedProcess $gpuProc
    Add-Section 'Test2_1_ProcessPolicy_GpuPriorityNoWayBack' $gpuTestResult

    $ioProc = Start-Fixture $exes['FixturePolicyIo.exe'] '120000 -'
    $ioSetHigh = Capture-Call { Set-RooIndustriesProcessIoPriority $ioProc 'High' -Restoring }
    $ioInitial = (Get-RooIndustriesProcessIoPriority $ioProc).name
    $ioTestResult = [ordered]@{ setHighResult = $ioSetHigh; initialIo = $ioInitial }
    if ($ioInitial -eq 'High') {
        $state22a = Join-Path $workRoot 'state-22a'
        $policy22aPath = Join-Path $workRoot 'policy-22a.json'
        Write-JsonUtf8 $policy22aPath ([ordered]@{
            schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = 'repro-policy-io'; name = 'Repro Policy IO'; profileKind = 'persistent-process-policy'; risk = 'low'; protectedCatalogPath = $protectedPath
            policy = [ordered]@{
                session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
                safety = [ordered]@{ confirmedApplyRequiresRuleAllow = $true; confirmedApplyRequiresPathRoot = $true; confirmedApplyPathRoots = @($workRoot) }
                protectedProcesses = @()
                rules = @([ordered]@{
                    ruleId = 'repro-io-rule'; enabled = $true; allowConfirmedApply = $true
                    match = [ordered]@{ processNames = @('FixturePolicyIo.exe') }
                    controls = [ordered]@{ ioPriority = 'Low' }
                    reason = 'Repro IO priority'; risk = 'low'
                })
            }
        })
        $ioApply = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $policy22aPath, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state22a, '-ConfirmApply')
        $ioAfterApply = (Get-RooIndustriesProcessIoPriority $ioProc).name
        $ioBackupPath = if ($ioApply.json) { [string]$ioApply.json.backupManifestPath } else { $null }
        $ioBackupJson = if ($ioBackupPath -and (Test-Path -LiteralPath $ioBackupPath)) { Get-Content -LiteralPath $ioBackupPath -Raw | ConvertFrom-Json } else { $null }
        $ioStop1 = Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$ioApply.json.sessionPath, '-ConfirmApply')
        $ioAfterStop1 = (Get-RooIndustriesProcessIoPriority $ioProc).name
        $ioStop2 = Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-BackupPath', $ioBackupPath, '-ConfirmApply')
        $ioAfterStop2 = (Get-RooIndustriesProcessIoPriority $ioProc).name
        try { Set-RooIndustriesProcessIoPriority $ioProc 'Normal' } catch { }
        $ioTestResult['backupOriginalIoPriority'] = if ($ioBackupJson -and $ioBackupJson.snapshots.Count -gt 0) { $ioBackupJson.snapshots[0].originalIoPriority } else { $null }
        $ioTestResult['liveAfterApply'] = $ioAfterApply
        $ioTestResult['stop1Status'] = if ($ioStop1.json) { $ioStop1.json.status } else { $null }
        $ioTestResult['stop1Restorable'] = if ($ioStop1.json) { $ioStop1.json.restorable } else { $null }
        $ioTestResult['stop1RestoredCount'] = if ($ioStop1.json) { @($ioStop1.json.restoredItems).Count } else { $null }
        $ioTestResult['stop1PreviewReason'] = if ($ioStop1.json -and $ioStop1.json.preview.Count -gt 0) { $ioStop1.json.preview[0].reason } else { $null }
        $ioTestResult['liveAfterStop1'] = $ioAfterStop1
        $ioTestResult['stop2RestoredCount'] = if ($ioStop2.json) { @($ioStop2.json.restoredItems).Count } else { $null }
        $ioTestResult['liveAfterStop2'] = $ioAfterStop2
    }
    Stop-TrackedProcess $ioProc
    Add-Section 'Test2_2a_ProcessPolicy_HighIoNoWayBack' $ioTestResult

    $state22b = Join-Path $workRoot 'state-22b'
    $polA22b = Start-Fixture $exes['FixturePolicyA.exe'] '120000 -'
    $polB22b = Start-Fixture $exes['FixturePolicyB.exe'] '120000 -'
    $polApply22b = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $policyProfile14Path, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state22b, '-ConfirmApply')
    $polB22bAfterApply = Get-RooIndustriesProcessControlState $polB22b.Id $null
    $denySetOnlySddl = 'D:(D;;0x0200;;;WD)(A;;0x1FFFFF;;;OW)(A;;0x1FFFFF;;;SY)(A;;0x1FFFFF;;;BA)'
    [ReproNativeHelper]::ApplySddl($polB22b.Handle, $denySetOnlySddl)
    try {
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege(0) }
        $polStop22b = Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-SessionPath', [string]$polApply22b.json.sessionPath, '-ConfirmApply')
        $polStatus22b = Invoke-ScriptCapture 'backend\scripts\Get-ProcessPolicySessionStatus.ps1' @('-SessionPath', [string]$polApply22b.json.sessionPath)
    } finally {
        if ($initialDebugPriv -ge 0) { [ReproNativeHelper]::SetDebugPrivilege($initialDebugPriv -band 2) }
    }
    $polB22bLiveAfterStop = Get-RooIndustriesProcessControlState $polB22b.Id $null
    $polA22bLiveAfterStop = Get-RooIndustriesProcessControlState $polA22b.Id $null
    Stop-TrackedProcess $polA22b
    Stop-TrackedProcess $polB22b
    Add-Section 'Test2_2b_ProcessPolicy_PartialRestoreClearsRestorable' ([ordered]@{
        applyChangedCount = if ($polApply22b.json) { @($polApply22b.json.changedItems).Count } else { $null }
        polBAfterApply = @{ priorityClass=$polB22bAfterApply.priorityClass; ioPriority=$polB22bAfterApply.ioPriority }
        stopStatus = if ($polStop22b.json) { $polStop22b.json.status } else { $null }
        stopSessionStatus = if ($polStop22b.json) { $polStop22b.json.sessionStatus } else { $null }
        stopRestorable = if ($polStop22b.json) { $polStop22b.json.restorable } else { $null }
        stopRestoredCount = if ($polStop22b.json) { @($polStop22b.json.restoredItems).Count } else { $null }
        stopSkipped = if ($polStop22b.json) { @($polStop22b.json.skippedItems | ForEach-Object { @{ processName=$_.processName; reason=$_.reason } }) } else { @() }
        statusAfterStop = if ($polStatus22b.json) { @{ status=$polStatus22b.json.status; sessionStatus=$polStatus22b.json.sessionStatus; restorable=$polStatus22b.json.restorable; activeCount=$polStatus22b.json.summary.activeApplicationCount } } else { $null }
        polALiveAfterStop = @{ priorityClass=$polA22bLiveAfterStop.priorityClass; ioPriority=$polA22bLiveAfterStop.ioPriority }
        polBLiveAfterStop = @{ priorityClass=$polB22bLiveAfterStop.priorityClass; ioPriority=$polB22bLiveAfterStop.ioPriority }
    })

    $govProc = Start-Fixture $exes['FixtureBg.exe'] '120000 -'
    $govProc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    $govStartUtc = Get-RooIndustriesProcessStartTimeUtc $govProc
    $govSnap = [pscustomobject]@{
        processId = $govProc.Id
        processName = 'FixtureBg.exe'
        executablePath = $exes['FixtureBg.exe']
        processStartTimeUtc = $govStartUtc
        originalPriorityClass = 'Normal'
        proposedPriorityClass = 'BelowNormal'
        controlChanges = @([pscustomobject]@{
            control = 'priorityClass'
            currentValue = 'Normal'
            proposedValue = 'BelowNormal'
            action = 'setPriority'
            outcome = 'failed'
            blocked = $false
        })
    }
    $govRestoreCandidates = @([pscustomobject]@{
        control = 'priorityClass'
        currentValue = 'BelowNormal'
        proposedValue = 'Normal'
        action = 'restorePriority'
        blocked = $false
        blockedReason = $null
    })
    $govSelected = @(Select-RooIndustriesGovernorOwnedRestoreChanges $govSnap $govRestoreCandidates)
    $govCurrentState = Get-RooIndustriesProcessControlState $govProc.Id $null
    $profileSplit = Split-RooIndustriesLeftAsSetRestoreChanges $govSnap $govRestoreCandidates $govCurrentState 'Profile'
    Stop-TrackedProcess $govProc
    Add-Section 'Test2_2c_ProcessGovernor_FailedOutcomeDropsRestore' ([ordered]@{
        livePriorityClass = $govCurrentState.priorityClass
        governorSelectedRestoreCount = $govSelected.Count
        profileSplitRestoreCount = @($profileSplit.changes).Count
        profileSplitBlocked = if (@($profileSplit.changes).Count -gt 0) { $profileSplit.changes[0].blocked } else { $null }
    })

    $reuse3A = [ReproNativeHelper]::ForcePidReuse($exes['FixtureOld.exe'], '15000 - --repro-old-game-marker', $exes['FixtureInnocent.exe'], '120000 - --repro-innocent-unrelated-arg', 80, 2000)
    $test3A = [ordered]@{ reuseAchieved = ($null -ne $reuse3A) }
    if ($null -ne $reuse3A) {
        $script:trackedProcs.Add($reuse3A.LiveNewProcess) | Out-Null
        Ensure-RooIndustriesProcessPolicyCommandLineReader
        $readDirect = [RooIndustriesProcessPolicyCommandLineReader]::TryGetCommandLine($reuse3A.ReusedPid)
        $readFallback = Get-RooIndustriesProcessPolicyCommandLineFallback $reuse3A.ReusedPid
        $test3A['reusedPid'] = $reuse3A.ReusedPid
        $test3A['oldStartTimeUtc'] = $reuse3A.OldStartTimeUtc
        $test3A['newStartTimeUtc'] = $reuse3A.NewStartTimeUtc
        $test3A['spawnedOldCount'] = $reuse3A.SpawnedOldCount
        $test3A['spawnedNewCount'] = $reuse3A.SpawnedNewCount
        $test3A['tryGetCommandLineOutput'] = $readDirect
        $test3A['fallbackOutput'] = $readFallback
        $test3A['readWrongProcessCommandLine'] = ($readDirect -like '*--repro-innocent-unrelated-arg*')
        Stop-TrackedProcess $reuse3A.LiveNewProcess
    }
    Add-Section 'Test3A_DirectTryGetCommandLinePidReuse' $test3A

    $null = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $swCim = [Diagnostics.Stopwatch]::StartNew()
    $null = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $swCim.Stop()
    $cimMs = [Math]::Max(30, [int]$swCim.ElapsedMilliseconds)

    $cimRaceTries = 30
    $cimRaceHits = 0
    $fallbackRaceHits = 0
    $cimRaceSample = $null
    $fallbackRaceSample = $null
    $delayFactors = @(0.5, 0.7, 0.85, 0.95, 1.05, 1.15)
    for ($try = 1; $try -le $cimRaceTries; $try++) {
        $evName = 'Local\ReproRace-' + [guid]::NewGuid().ToString('N')
        $ev = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, $evName)
        $swapper = $null
        try {
            for ($i = 0; $i -lt 40; $i++) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo($exes['FixtureOld.exe'], ('30000 ' + $evName + ' --repro-secret-old-target'))
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                $p.Dispose()
            }
            $factor = $delayFactors[($try - 1) % $delayFactors.Count]
            $delayMs = [Math]::Max(10, [int]($cimMs * $factor))
            $swapper = New-Object ReproNativeHelper+PoolSwapper($evName, $delayMs, $exes['FixtureInnocent.exe'], '15000 - --repro-innocent-clean', 80)
            $snap = @(Get-RooIndustriesProcessPolicySnapshot -IncludeCommandLine)
            $swapper.Wait(15000)
            foreach ($item in $snap) {
                if ($item.name -ieq 'FixtureInnocent.exe' -and ([string]$item.commandLine) -like '*--repro-secret-old-target*') {
                    $cimRaceHits++
                    if ($null -eq $cimRaceSample) {
                        $cimRaceSample = [ordered]@{ tryIndex=$try; delayMs=$delayMs; pid=$item.pid; name=$item.name; executablePath=$item.executablePath; mismatchedCommandLine=$item.commandLine }
                    }
                }
                if ($item.name -ieq 'FixtureOld.exe' -and ([string]$item.commandLine) -like '*--repro-innocent-clean*') {
                    $fallbackRaceHits++
                    if ($null -eq $fallbackRaceSample) {
                        $fallbackRaceSample = [ordered]@{ tryIndex=$try; delayMs=$delayMs; pid=$item.pid; name=$item.name; executablePath=$item.executablePath; mismatchedCommandLine=$item.commandLine }
                    }
                }
            }
        } finally {
            if ($swapper) { $swapper.Dispose() }
            try { [void]$ev.Set() } catch { }
            $ev.Dispose()
            foreach ($gp in @(Get-Process -Name 'FixtureOld','FixtureInnocent' -ErrorAction SilentlyContinue)) {
                try { $gp.Kill(); $gp.WaitForExit(3000) | Out-Null; $gp.Dispose() } catch { }
            }
        }
    }

    $racePolicyPath = Join-Path $workRoot 'policy-race-3b.json'
    Write-JsonUtf8 $racePolicyPath ([ordered]@{
        schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = 'repro-race-3b'; name = 'Repro Race 3B'; profileKind = 'persistent-process-policy'; risk = 'low'; protectedCatalogPath = $protectedPath
        policy = [ordered]@{
            session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
            safety = [ordered]@{ confirmedApplyRequiresRuleAllow = $true; confirmedApplyRequiresPathRoot = $true; confirmedApplyPathRoots = @($workRoot) }
            protectedProcesses = @()
            rules = @([ordered]@{
                ruleId = 'repro-cmdline-only-rule'; enabled = $true; allowConfirmedApply = $true
                match = [ordered]@{ processCategories = @('backgroundApp'); commandLinePatterns = @('*--repro-secret-old-target*') }
                controls = [ordered]@{ priorityClass = 'BelowNormal'; ioPriority = 'Low' }
                reason = 'Match only processes with secret flag'; risk = 'low'
            })
        }
    })
    $swSessBase = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $racePolicyPath, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-IncludeCommandLine')
    $swSessBase.Stop()
    $sessBaseMs = [Math]::Max(300, [int]$swSessBase.ElapsedMilliseconds)

    $sessRaceTries = 12
    $sessRaceHits = 0
    $policyRaceAppliedSample = $null
    $sessFactors = @(0.45, 0.55, 0.65, 0.75)
    for ($try = 1; $try -le $sessRaceTries -and $sessRaceHits -eq 0; $try++) {
        $evName = 'Local\ReproSessRace-' + [guid]::NewGuid().ToString('N')
        $ev = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, $evName)
        $stateRace = Join-Path $workRoot ('state-race-3b-' + $try)
        $swapper = $null
        try {
            for ($i = 0; $i -lt 40; $i++) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo($exes['FixtureOld.exe'], ('30000 ' + $evName + ' --repro-secret-old-target'))
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                $p.Dispose()
            }
            $sDelay = [Math]::Max(150, [int]($sessBaseMs * $sessFactors[($try - 1) % $sessFactors.Count]))
            $swapper = New-Object ReproNativeHelper+PoolSwapper($evName, $sDelay, $exes['FixtureInnocent.exe'], '20000 - --repro-innocent-clean', 80)
            $sessRace = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $racePolicyPath, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $stateRace, '-ConfirmApply', '-IncludeCommandLine')
            $swapper.Wait(15000)
            if ($sessRace.json) {
                $wrongChanged = @($sessRace.json.changedItems | Where-Object { $_.processName -ieq 'FixtureInnocent.exe' })
                if ($wrongChanged.Count -gt 0) {
                    $sessRaceHits++
                    $policyRaceAppliedSample = [ordered]@{
                        tryIndex = $try
                        delayMs = $sDelay
                        changedItem = $wrongChanged[0]
                        liveState = Get-RooIndustriesProcessControlState ([int]$wrongChanged[0].processId) $null
                    }
                }
            }
        } finally {
            if ($swapper) { $swapper.Dispose() }
            try { [void]$ev.Set() } catch { }
            $ev.Dispose()
            foreach ($gp in @(Get-Process -Name 'FixtureOld','FixtureInnocent' -ErrorAction SilentlyContinue)) {
                try { $gp.Kill(); $gp.WaitForExit(3000) | Out-Null; $gp.Dispose() } catch { }
            }
        }
    }

    Add-Section 'Test3B_SnapshotAndSessionPidReuseRace' ([ordered]@{
        calibratedCimMs = $cimMs
        snapshotTries = $cimRaceTries
        cimToInnocentHits = $cimRaceHits
        cimToInnocentSample = $cimRaceSample
        fallbackToOldHits = $fallbackRaceHits
        fallbackToOldSample = $fallbackRaceSample
        calibratedSessionDryRunMs = $sessBaseMs
        sessionTries = $sessRaceTries
        sessionAppliedToWrongInnocentHits = $sessRaceHits
        sessionAppliedSample = $policyRaceAppliedSample
    })

    $state3C = Join-Path $workRoot 'state-3c'
    $policy3CPath = Join-Path $workRoot 'policy-3c.json'
    Write-JsonUtf8 $policy3CPath ([ordered]@{
        schemaVersion = 1; productName = 'Roo Industries Optimization Suite'; profileId = 'repro-policy-3c'; name = 'Repro Policy 3C'; profileKind = 'persistent-process-policy'; risk = 'low'; protectedCatalogPath = $protectedPath
        policy = [ordered]@{
            session = [ordered]@{ pollIntervalSeconds = 1; maxSessionDurationSeconds = 1 }
            safety = [ordered]@{ confirmedApplyRequiresRuleAllow = $true; confirmedApplyRequiresPathRoot = $true; confirmedApplyPathRoots = @($workRoot) }
            protectedProcesses = @()
            rules = @([ordered]@{
                ruleId = 'repro-worker-rule'; enabled = $true; allowConfirmedApply = $true
                match = [ordered]@{ processNames = @('FixtureWorker.exe'); commandLinePatterns = @('*--repro-worker-v1*') }
                controls = [ordered]@{ priorityClass = 'BelowNormal'; ioPriority = 'Low' }
                reason = 'Repro worker v1 only'; risk = 'low'
            })
        }
    })
    $workersOld = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
    for ($i = 0; $i -lt 30; $i++) {
        $w = Start-Fixture $exes['FixtureWorker.exe'] '120000 - --repro-worker-v1'
        $workersOld.Add($w) | Out-Null
    }
    $sess3C = Invoke-ScriptCapture 'backend\scripts\Start-ProcessPolicySession.ps1' @('-ProfilePath', $policy3CPath, '-PollIntervalSeconds', '1', '-MaxDurationSeconds', '1', '-StateRoot', $state3C, '-ConfirmApply', '-IncludeCommandLine')
    $backup3CPath = if ($sess3C.json) { [string]$sess3C.json.backupManifestPath } else { '' }
    $backup3CJson = if (-not [string]::IsNullOrWhiteSpace($backup3CPath) -and (Test-Path -LiteralPath $backup3CPath)) { Get-Content -LiteralPath $backup3CPath -Raw | ConvertFrom-Json } else { $null }
    $recordedPids3C = if ($backup3CJson) { [int[]]@($backup3CJson.snapshots | ForEach-Object { [int]$_.processId }) } else { [int[]]@() }
    foreach ($w in $workersOld) { Stop-TrackedProcess $w }
    $workersOld.Clear()

    $spawnAttempts3C = 0
    $newWorker = if ($recordedPids3C.Count -gt 0) {
        [ReproNativeHelper]::SpawnUntilPidInSet($exes['FixtureWorker.exe'], '120000 - --repro-worker-v2-unmatched', $recordedPids3C, 2000, [ref]$spawnAttempts3C)
    } else { $null }
    $test3C = [ordered]@{
        applyStatus = if ($sess3C.json) { $sess3C.json.status } else { $null }
        backedUpCount = $recordedPids3C.Count
        reusedPidFound = ($null -ne $newWorker)
        spawnAttempts = $spawnAttempts3C
    }
    if ($null -ne $newWorker) {
        $script:trackedProcs.Add($newWorker) | Out-Null
        $matchedSnap = @($backup3CJson.snapshots | Where-Object { [int]$_.processId -eq $newWorker.Id })[0]
        $newStartUtc = $newWorker.StartTime.ToUniversalTime().ToString('o')
        $newWorker.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal
        Set-RooIndustriesProcessIoPriority $newWorker 'Normal'
        $before3C = Get-RooIndustriesProcessControlState $newWorker.Id $null
        $liveIdCheck = Get-RooIndustriesProcessPolicyLiveIdentity ([pscustomobject]@{
            processId = $matchedSnap.processId
            processName = $matchedSnap.processName
            executablePath = $matchedSnap.executablePath
        })
        $newWorkerCmdLine = [RooIndustriesProcessPolicyCommandLineReader]::TryGetCommandLine($newWorker.Id)
        $stop3C = Invoke-ScriptCapture 'backend\scripts\Stop-ProcessPolicySession.ps1' @('-BackupPath', $backup3CPath, '-ConfirmApply')
        $after3C = Get-RooIndustriesProcessControlState $newWorker.Id $null
        $test3C['reusedPid'] = $newWorker.Id
        $test3C['oldSnapshotStartTimeUtc'] = $matchedSnap.startTimeUtc
        $test3C['newProcessStartTimeUtc'] = $newStartUtc
        $test3C['newProcessCommandLine'] = $newWorkerCmdLine
        $test3C['startTimesDiffer'] = ($matchedSnap.startTimeUtc -cne $newStartUtc)
        $test3C['liveIdentityMatchesWrongInstance'] = $liveIdCheck.matches
        $test3C['newInstancePriorityBeforeStop'] = $before3C.priorityClass
        $test3C['newInstancePriorityAfterStop'] = $after3C.priorityClass
        $test3C['stopStatus'] = if ($stop3C.json) { $stop3C.json.status } else { $null }
        $test3C['stopRestoredItems'] = if ($stop3C.json) { @($stop3C.json.restoredItems | ForEach-Object { @{ processId=$_.processId; processName=$_.processName; restoredPriorityClass=$_.restoredPriorityClass } }) } else { @() }
        $test3C['wrongInstanceModifiedByStop'] = ($before3C.priorityClass -eq 'AboveNormal' -and $after3C.priorityClass -eq 'Normal')
        Stop-TrackedProcess $newWorker
    }
    Add-Section 'Test3C_DeterministicPolicyPidReuseModifiesNewInstance' $test3C

    $stateRootCheck = Join-Path $repoRoot 'backend\state'
    $stateItems = if (Test-Path -LiteralPath $stateRootCheck) { @(Get-ChildItem -LiteralPath $stateRootCheck -Force -Recurse -ErrorAction SilentlyContinue).Count } else { 0 }
    Add-Section 'Cleanup_StateCheck' ([ordered]@{ backendStateCount = $stateItems })
} finally {
    if ($initialDebugPriv -ge 0) {
        try { [ReproNativeHelper]::SetDebugPrivilege($initialDebugPriv -band 2) } catch { }
    }
    foreach ($w in $script:trackedWatchers) { try { $w.Dispose() } catch { } }
    foreach ($p in $script:trackedProcs) { Stop-TrackedProcess $p }
    foreach ($name in @('FixtureGame','FixtureBg','FixtureDenied','FixturePolicyA','FixturePolicyB','FixturePolicyGpu','FixturePolicyIo','FixtureOld','FixtureInnocent','FixtureWorker','FixtureCore','FixtureCpuSet')) {
        foreach ($gp in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            try { $gp.Kill(); $gp.WaitForExit(3000) | Out-Null; $gp.Dispose() } catch { }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
        try {
            $fullReport = if ([IO.Path]::IsPathRooted($ReportPath)) { $ReportPath } else { Join-Path $repoRoot $ReportPath }
            Write-JsonUtf8 $fullReport $script:results
        } catch { }
    }
    if (Test-Path -LiteralPath $workRoot) {
        try { Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
