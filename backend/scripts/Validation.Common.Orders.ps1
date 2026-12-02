$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ProcessGovernor.Common.ps1')
$root = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }) "roo-industries-governor-orders-$([guid]::NewGuid().ToString('N'))"
$failures = New-Object System.Collections.Generic.List[string]

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Threading;
public sealed class RooIndustriesOrderScheduler {
    private readonly object gate = new object();
    private readonly Dictionary<string, SemaphoreSlim> turns = new Dictionary<string, SemaphoreSlim>();
    private readonly Dictionary<string, string> pending = new Dictionary<string, string>();
    private readonly HashSet<string> done = new HashSet<string>();
    private readonly HashSet<string> refused = new HashSet<string>();
    private bool aborted;
    public void Reset(string[] actors) {
        lock (gate) { pending.Clear(); done.Clear(); refused.Clear(); aborted = false; foreach (string actor in actors) { turns[actor] = new SemaphoreSlim(0); } }
    }
    public bool Step(string actor, string step) {
        lock (gate) {
            if (aborted) { throw new OperationCanceledException(); }
            pending[actor] = step;
            Monitor.PulseAll(gate);
        }
        turns[actor].Wait();
        if (aborted) { throw new OperationCanceledException(); }
        lock (gate) { return !refused.Remove(actor); }
    }
    public void Refuse(string actor) {
        lock (gate) { refused.Add(actor); pending.Remove(actor); }
        turns[actor].Release();
    }
    public void Abort() {
        lock (gate) {
            aborted = true;
            foreach (string actor in pending.Keys) { turns[actor].Release(); }
            pending.Clear();
        }
    }
    public void Finish(string actor) {
        lock (gate) { done.Add(actor); pending.Remove(actor); Monitor.PulseAll(gate); }
    }
    public string Pending(string actor) {
        lock (gate) { string step; return pending.TryGetValue(actor, out step) ? step : null; }
    }
    public bool IsDone(string actor) {
        lock (gate) { return done.Contains(actor); }
    }
    public void Grant(string actor) {
        lock (gate) { pending.Remove(actor); }
        turns[actor].Release();
    }
    public bool Settle(string[] actors, int milliseconds) {
        DateTime end = DateTime.UtcNow.AddMilliseconds(milliseconds);
        lock (gate) {
            while (true) {
                bool quiet = true;
                foreach (string actor in actors) { if (!pending.ContainsKey(actor) && !done.Contains(actor)) { quiet = false; } }
                if (quiet) { return true; }
                TimeSpan left = end - DateTime.UtcNow;
                if (left <= TimeSpan.Zero) { return false; }
                Monitor.Wait(gate, left);
            }
        }
    }
}
public sealed class RooIndustriesOrderLease : IDisposable {
    private readonly RooIndustriesOrderScheduler scheduler;
    private readonly string actor;
    private readonly string resource;
    private IDisposable lease;
    public RooIndustriesOrderLease(RooIndustriesOrderScheduler scheduler, string actor, string resource, IDisposable lease) { this.scheduler = scheduler; this.actor = actor; this.resource = resource; this.lease = lease; }
    public void Dispose() {
        if (lease == null) { return; }
        IDisposable held = lease;
        lease = null;
        try { scheduler.Step(actor, "unlock|" + resource + "|w"); } finally { held.Dispose(); }
    }
}
public sealed class RooIndustriesOrderFrame {
    public string[] Enabled;
    public Dictionary<string, string> Pending;
    public string Choice;
    public Dictionary<string, string> Asleep;
    public HashSet<string> Done = new HashSet<string>();
    public HashSet<string> Backtrack = new HashSet<string>();
}
public sealed class RooIndustriesOrderExplorer {
    public List<RooIndustriesOrderFrame> Frames = new List<RooIndustriesOrderFrame>();
    public List<RooIndustriesOrderFrame> Run = new List<RooIndustriesOrderFrame>();
    public bool Redundant;
    public bool Skipped;
    public int SplitDepth;
    public int First = 1;
    public int Last;
    public List<string> Leaves = new List<string>();
    private List<string> prefix = new List<string>();
    private Dictionary<string, string> sleepAtPrefix = new Dictionary<string, string>();
    private Dictionary<string, string> asleep = new Dictionary<string, string>();
    public static bool Independent(string first, string second) {
        string[] a = first.Split('|');
        string[] b = second.Split('|');
        if (a[2] == "r" && b[2] == "r") { return true; }
        foreach (string left in a[1].Split('+')) {
            if (left.Length == 0) { continue; }
            foreach (string right in b[1].Split('+')) { if (left == right) { return false; } }
        }
        return true;
    }
    public void StartRun() { Run = new List<RooIndustriesOrderFrame>(); asleep = new Dictionary<string, string>(); Redundant = false; Skipped = false; }
    public bool Leaf() {
        Leaves.Add(string.Join(" ", Names()));
        Skipped = Last > 0 && Leaves.Count > Last || Leaves.Count < First;
        return !Skipped;
    }
    public void Finished() { if (Run.Count < SplitDepth) { Leaf(); } }
    public string Choose(string[] enabled, Dictionary<string, string> pending) {
        int depth = Run.Count;
        if (depth == SplitDepth && depth >= prefix.Count && depth > 0 && !Leaf()) { return null; }
        string choice;
        if (depth < prefix.Count) {
            choice = prefix[depth];
            if (Array.IndexOf(enabled, choice) < 0) { return null; }
        } else {
            if (depth == prefix.Count) { asleep = new Dictionary<string, string>(sleepAtPrefix); }
            choice = null;
            foreach (string actor in enabled) { if (!Sleeping(asleep, actor, pending[actor])) { choice = actor; break; } }
            if (choice == null) { Redundant = true; choice = enabled[0]; }
        }
        RooIndustriesOrderFrame frame = new RooIndustriesOrderFrame();
        frame.Enabled = enabled;
        frame.Pending = new Dictionary<string, string>(pending);
        frame.Choice = choice;
        frame.Asleep = new Dictionary<string, string>(asleep);
        frame.Done.Add(choice);
        frame.Backtrack.Add(choice);
        if (depth < SplitDepth) { foreach (string actor in enabled) { frame.Backtrack.Add(actor); } }
        Run.Add(frame);
        string step = pending[choice];
        Dictionary<string, string> next = new Dictionary<string, string>();
        foreach (KeyValuePair<string, string> entry in asleep) { if (entry.Key != choice && Independent(entry.Value, step)) { next[entry.Key] = entry.Value; } }
        asleep = next;
        return choice;
    }
    public string[] Names() {
        List<string> names = new List<string>();
        foreach (RooIndustriesOrderFrame frame in Run) { names.Add(frame.Choice + ":" + frame.Pending[frame.Choice].Split('|')[0]); }
        return names.ToArray();
    }
    public string Form(bool withExternal) {
        List<RooIndustriesOrderFrame> events = new List<RooIndustriesOrderFrame>();
        foreach (RooIndustriesOrderFrame frame in Run) { if (withExternal || frame.Choice != "external") { events.Add(frame); } }
        int[] levels = new int[events.Count];
        SortedDictionary<int, List<string>> forms = new SortedDictionary<int, List<string>>();
        for (int i = 0; i < events.Count; i++) {
            int level = 0;
            for (int j = 0; j < i; j++) {
                if (events[j].Choice == events[i].Choice || !Independent(events[j].Pending[events[j].Choice], events[i].Pending[events[i].Choice])) { level = Math.Max(level, levels[j] + 1); }
            }
            levels[i] = level;
            if (!forms.ContainsKey(level)) { forms[level] = new List<string>(); }
            forms[level].Add(events[i].Choice + ":" + events[i].Pending[events[i].Choice].Split('|')[0]);
        }
        List<string> parts = new List<string>();
        foreach (KeyValuePair<int, List<string>> level in forms) { level.Value.Sort(StringComparer.Ordinal); parts.Add(string.Join(",", level.Value.ToArray())); }
        return string.Join(" / ", parts.ToArray());
    }
    public bool NextBranch() {
        List<RooIndustriesOrderFrame> merged = new List<RooIndustriesOrderFrame>();
        for (int i = 0; i < prefix.Count; i++) { merged.Add(Frames[i]); }
        for (int i = prefix.Count; i < Run.Count; i++) { merged.Add(Run[i]); }
        Frames = merged;
        AddRaces();
        for (int depth = Frames.Count - 1; depth >= 0; depth--) {
            RooIndustriesOrderFrame frame = Frames[depth];
            string alternative = null;
            foreach (string actor in frame.Enabled) { if (frame.Backtrack.Contains(actor) && !Sleeping(frame.Asleep, actor, frame.Pending[actor]) && !frame.Done.Contains(actor)) { alternative = actor; break; } }
            if (alternative == null) { continue; }
            string step = frame.Pending[alternative];
            Dictionary<string, string> sleep = new Dictionary<string, string>();
            List<string> held = new List<string>(frame.Asleep.Keys);
            held.AddRange(frame.Done);
            foreach (string actor in held) {
                string pendingStep = frame.Asleep.ContainsKey(actor) ? frame.Asleep[actor] : frame.Pending[actor];
                if (actor != alternative && Independent(pendingStep, step)) { sleep[actor] = pendingStep; }
            }
            frame.Done.Add(alternative);
            frame.Choice = alternative;
            prefix = new List<string>();
            for (int i = 0; i <= depth; i++) { prefix.Add(Frames[i].Choice); }
            sleepAtPrefix = sleep;
            return true;
        }
        return false;
    }
    private void AddRaces() {
        Dictionary<string, Dictionary<string, int>> clocks = new Dictionary<string, Dictionary<string, int>>();
        List<Dictionary<string, int>> eventClocks = new List<Dictionary<string, int>>();
        for (int j = 0; j < Frames.Count; j++) {
            string actor = Frames[j].Choice;
            string step = Frames[j].Pending[actor];
            Dictionary<string, int> baseClock = clocks.ContainsKey(actor) ? new Dictionary<string, int>(clocks[actor]) : new Dictionary<string, int>();
            Dictionary<string, int> clock = new Dictionary<string, int>(baseClock);
            for (int k = 0; k < j; k++) {
                string other = Frames[k].Choice;
                if (other == actor || Independent(Frames[k].Pending[other], step)) { continue; }
                foreach (KeyValuePair<string, int> entry in eventClocks[k]) { if (!clock.ContainsKey(entry.Key) || clock[entry.Key] < entry.Value) { clock[entry.Key] = entry.Value; } }
            }
            clock[actor] = j + 1;
            eventClocks.Add(clock);
            clocks[actor] = clock;
            for (int i = j - 1; i >= 0; i--) {
                string other = Frames[i].Choice;
                if (other == actor || Independent(Frames[i].Pending[other], step)) { continue; }
                int seen = baseClock.ContainsKey(other) ? baseClock[other] : 0;
                if (eventClocks[i][other] <= seen) { continue; }
                List<int> later = new List<int>();
                for (int k = i + 1; k < j; k++) { if (!HappensBefore(eventClocks, i, k)) { later.Add(k); } }
                later.Add(j);
                List<string> initials = new List<string>();
                for (int m = 0; m < later.Count; m++) {
                    bool first = true;
                    for (int n = 0; n < m; n++) { if (HappensBefore(eventClocks, later[n], later[m])) { first = false; break; } }
                    string candidate = Frames[later[m]].Choice;
                    if (first && Array.IndexOf(Frames[i].Enabled, candidate) >= 0 && !initials.Contains(candidate)) { initials.Add(candidate); }
                }
                bool covered = false;
                foreach (string candidate in initials) { if (Frames[i].Backtrack.Contains(candidate)) { covered = true; } }
                if (!covered) {
                    if (initials.Contains(actor)) { Frames[i].Backtrack.Add(actor); }
                    else if (initials.Count > 0) { Frames[i].Backtrack.Add(initials[0]); }
                    else { foreach (string candidate in Frames[i].Enabled) { Frames[i].Backtrack.Add(candidate); } }
                }
                break;
            }
        }
    }
    private static bool Sleeping(Dictionary<string, string> asleep, string actor, string step) {
        string held;
        return asleep.TryGetValue(actor, out held) && held == step;
    }
    private bool HappensBefore(List<Dictionary<string, int>> clocks, int earlier, int later) {
        string actor = Frames[earlier].Choice;
        return clocks[later].ContainsKey(actor) && clocks[later][actor] >= earlier + 1;
    }
}
'@

$actorSetup = @'
param($ScriptsRoot, $Scheduler, $Store, $Actor)
$ErrorActionPreference = 'Stop'
. (Join-Path $ScriptsRoot 'ProcessGovernor.Common.ps1')
$global:OrderScheduler = $Scheduler
$global:OrderStore = $Store
$global:OrderActor = $Actor
$global:OrderOriginal = @{}
foreach ($name in 'Get-RooIndustriesProcessControlState', 'Get-RooIndustriesProcessControlReadback', 'Lock-RooIndustriesOperation', 'Read-RooIndustriesProcessGovernorJsonFile', 'Write-RooIndustriesProcessGovernorJsonFile', 'Get-RooIndustriesGovernorRestorePlan', 'Get-RooIndustriesApplicableProcessControlChanges', 'Complete-RooIndustriesGovernorRestoreControl') { $global:OrderOriginal[$name] = (Get-Command -Name $name -CommandType Function).ScriptBlock }
function global:Step([string]$Name, [string]$Resource, [string]$Access) { [void]$global:OrderScheduler.Step($global:OrderActor, "$Name|$Resource|$Access") }
function global:Get-OrderFolder([string]$Path) { if ([IO.Path]::GetFileName([IO.Path]::GetDirectoryName($Path)) -eq 'process-governor-orders-older') { 'older' } else { 'session' } }
function global:Get-OrderResource([string]$Path) { return (Get-OrderFolder $Path) + '/' + [IO.Path]::GetFileName($Path).ToLowerInvariant() }
function global:Get-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process)
    $value = [int]$global:OrderStore.value
    return [pscustomobject]@{ available = $true; value = $value; name = (Convert-RooIndustriesMemoryPriorityName $value); status = 0 }
}
function global:Set-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process, [object]$Priority)
    if (-not (Test-RooIndustriesMemoryPriorityAllowed $Priority)) { throw "Memory priority '$Priority' is outside the allow-list." }
    Step 'write' 'control' 'w'
    $global:OrderStore.value = [int]$Priority
    [void]$global:OrderStore.writes.Add([int]$Priority)
}
function global:Get-RooIndustriesGovernorProcessControls { param([System.Diagnostics.Process]$Process) return @() }
function global:Enter-RooIndustriesGovernorGate { param([double]$Seconds = 30) return [Threading.Mutex]::new($true) }
function global:Get-RooIndustriesGovernorCpuSample {
    param([int]$SampleIntervalMilliseconds = 500, [switch]$IncludeCommandLine)
    $global:OrderStore.samples = [int]$global:OrderStore.samples + 1
    return [pscustomobject]@{
        capturedAtUtc = Get-RooIndustriesUtcStamp; sampleIntervalSeconds = 1; processorCount = 1; totalCpuPercent = 90
        processes = @([pscustomobject]@{ pid = $PID; name = $global:OrderStore.name; displayName = $null; executablePath = $global:OrderStore.path; publisher = $null; commandLine = $null
            category = 'backgroundApp'; sessionId = $null; priorityClass = $null; cpuSeconds = 1; cpuPercent = 90; workingSetBytes = 0; privateBytes = 0; canChangePriority = $true; risk = 'low' })
    }
}
function global:Get-RooIndustriesForegroundProcessId { param([int]$Override = 0) if ([int]$global:OrderStore.samples -ge 2) { return $PID } return 0 }
function global:Invoke-OrderState {
    param([int]$ProcessId, [string]$FallbackPriorityClass = $null, [System.Diagnostics.Process]$Process = $null, [switch]$ReadGpu)
    Step 'live' 'control' 'r'
    & $global:OrderOriginal['Get-RooIndustriesProcessControlState'] @PSBoundParameters
}
function global:Invoke-OrderCheck { param([System.Diagnostics.Process]$Process, [string]$Control) Step 'check' 'control' 'r'; & $global:OrderOriginal['Get-RooIndustriesProcessControlReadback'] $Process $Control }
function global:Invoke-OrderLock {
    param([string]$Path)
    if ([IO.Path]::GetFileName($Path) -ne 'backup.json') { return & $global:OrderOriginal['Lock-RooIndustriesOperation'] -Path $Path }
    $resource = 'lock:' + (Get-OrderFolder $Path)
    if (-not $global:OrderScheduler.Step($global:OrderActor, "lock|$resource|w")) { [void][IO.FileStream]::new($Path + '.lock', [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose) }
    [RooIndustriesOrderLease]::new($global:OrderScheduler, $global:OrderActor, $resource, (& $global:OrderOriginal['Lock-RooIndustriesOperation'] -Path $Path))
}
function global:Invoke-OrderRead { param([string]$Path) Step 'read' (Get-OrderResource $Path) 'r'; & $global:OrderOriginal['Read-RooIndustriesProcessGovernorJsonFile'] -Path $Path }
function global:Invoke-OrderSave { param([object]$Value, [string]$Path, [IDisposable]$Lease) Step 'save' ((Get-OrderResource $Path) + $(if ($global:OrderActor -eq 'start' -and -not [IO.File]::Exists($Path) -and $Path.EndsWith('session.json')) { '+session-created' })) 'w'; & $global:OrderOriginal['Write-RooIndustriesProcessGovernorJsonFile'] $Value $Path $Lease }
function global:Invoke-OrderRestorePlan { param($Snapshot, $CurrentState) Step 'plan' '' ''; & $global:OrderOriginal['Get-RooIndustriesGovernorRestorePlan'] $Snapshot $CurrentState }
function global:Invoke-OrderApplyPlan { param([object[]]$ControlChanges, [object]$CurrentState) Step 'plan' '' ''; & $global:OrderOriginal['Get-RooIndustriesApplicableProcessControlChanges'] $ControlChanges $CurrentState }
function global:Invoke-OrderDrop { param($Snapshot, $Control) Step 'drop' '' ''; & $global:OrderOriginal['Complete-RooIndustriesGovernorRestoreControl'] $Snapshot $Control }
Set-Alias -Name Get-RooIndustriesProcessControlState -Value Invoke-OrderState -Scope Global
Set-Alias -Name Get-RooIndustriesProcessControlReadback -Value Invoke-OrderCheck -Scope Global
Set-Alias -Name Lock-RooIndustriesOperation -Value Invoke-OrderLock -Scope Global
Set-Alias -Name Read-RooIndustriesProcessGovernorJsonFile -Value Invoke-OrderRead -Scope Global
Set-Alias -Name Write-RooIndustriesProcessGovernorJsonFile -Value Invoke-OrderSave -Scope Global
Set-Alias -Name Get-RooIndustriesGovernorRestorePlan -Value Invoke-OrderRestorePlan -Scope Global
Set-Alias -Name Get-RooIndustriesApplicableProcessControlChanges -Value Invoke-OrderApplyPlan -Scope Global
Set-Alias -Name Complete-RooIndustriesGovernorRestoreControl -Value Invoke-OrderDrop -Scope Global
$name = if ($Actor -eq 'start') { 'Start-ProcessGovernorSession.ps1' } else { 'Stop-ProcessGovernorSession.ps1' }
$text = [IO.File]::ReadAllText((Join-Path $ScriptsRoot $name)).Replace(". (Join-Path `$PSScriptRoot 'ProcessGovernor.Common.ps1')", '').Replace('$PSScriptRoot', "'$ScriptsRoot'")
$global:OrderEntry = [scriptblock]::Create($text)
'@

$startRun = @'
param($Run)
try {
    & $global:OrderEntry -ProfilePath $Run.profile -StateRoot $Run.stateRoot -OutputPath $Run.startOutput -MaxDurationSeconds 1 -PollIntervalSeconds 1 -SampleIntervalMilliseconds 100 -ConfirmApply | Out-Null
} finally {
    $global:OrderScheduler.Finish($global:OrderActor)
}
'@

$stopRun = @'
param($Run)
try {
    Step 'begin' 'session-created' 'r'
    & $global:OrderEntry -StateRoot $Run.stateRoot -OutputPath $Run.stopOutput -ConfirmApply | Out-Null
} finally {
    $global:OrderScheduler.Finish($global:OrderActor)
}
'@

function Test-OrderLockHeld {
    param([string]$Path)
    try {
        $probe = [IO.FileStream]::new($Path + '.lock', [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $probe.Dispose()
        return $false
    } catch {
        $failure = $_.Exception
        if ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
        return -not ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException])
    }
}

function Invoke-OrderRun {
    if (Test-Path -LiteralPath $run.stateRoot) { Remove-Item -LiteralPath $run.stateRoot -Recurse -Force }
    foreach ($output in $run.startOutput, $run.stopOutput) { if (Test-Path -LiteralPath $output) { Remove-Item -LiteralPath $output -Force } }
    $store.value = 5
    $store.samples = 0
    $store.writes = [Collections.ArrayList]::Synchronized([Collections.ArrayList]::new())
    if ($Setup -ne 'plain') {
        $older = Join-Path $sessions 'process-governor-orders-older'
        New-Item -ItemType Directory -Path $older -Force | Out-Null
        $olderSession = Join-Path $older 'session.json'
        $olderBackup = Join-Path $older 'backup.json'
        Write-RooIndustriesOperationJson ([ordered]@{ sessionId = 'orders-older'; profileId = 'orders'; dryRun = $false; status = 'completed'; sessionStatus = 'completed'; restorable = ($Setup -eq 'olderTemporaryOnly'); backupManifestPath = $olderBackup }) $olderSession
        Write-RooIndustriesOperationJson ([ordered]@{ schemaVersion = 1; backupId = 'orders-older'; sessionId = 'orders-older'; actionId = 'performance.governor.startSession'; profileId = 'orders'; dryRun = $false
            snapshots = @([ordered]@{ processId = 0; processName = 'orders-older.exe'; originalMemoryPriority = 5; controlChanges = @([ordered]@{ control = 'memoryPriority'; currentValue = 5; proposedValue = 2; action = 'setMemoryPriority'; outcome = 'applied' }) }) }) $olderBackup
        foreach ($saved in $olderSession, $olderBackup) {
            if ($Setup -eq 'olderTemporaryOnly') {
                $temporary = New-RooIndustriesTemporaryPath $saved
                [IO.File]::Move($saved, $temporary)
                $saved = $temporary
            }
            [IO.File]::SetLastWriteTimeUtc($saved, [DateTime]::UtcNow.AddHours(-1))
        }
        if ($Setup -eq 'olderHalfWritten') {
            [IO.File]::WriteAllText((New-RooIndustriesTemporaryPath $olderSession), '{"sessionId":"orders-ol')
            [IO.Directory]::SetLastWriteTimeUtc($older, [DateTime]::UtcNow.AddDays(1))
        }
    }
    $scheduler.Reset(@('start', 'stop'))
    $explorer.StartRun()
    $invocations = @{}
    foreach ($actor in 'start', 'stop') {
        $shell = [PowerShell]::Create()
        $shell.Runspace = $runspaces[$actor]
        [void]$shell.AddScript($(if ($actor -eq 'start') { $startRun } else { $stopRun })).AddArgument($run)
        $invocations[$actor] = [pscustomobject]@{ shell = $shell; handle = $shell.BeginInvoke() }
    }
    $directory = $null
    $timedOut = New-Object System.Collections.Generic.List[string]
    $externalDone = $false
    $stuck = $null
    while ($true) {
        if (-not $scheduler.Settle(@('start', 'stop'), 60000)) { $stuck = 'an actor did not reach its next step'; break }
        if ($null -eq $directory) {
            $directory = @(Get-ChildItem -LiteralPath $sessions -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'process-governor-orders-older' }) | Select-Object -First 1
            if ($null -ne $directory) {
                $run.sessionPath = Join-Path $directory.FullName 'session.json'
                $run.backupPath = Join-Path $directory.FullName 'backup.json'
            }
        }
        $pending = [Collections.Generic.Dictionary[string, string]]::new()
        foreach ($actor in 'start', 'stop') {
            $step = $scheduler.Pending($actor)
            if ($null -eq $step) { continue }
            $pending[$actor] = $step
        }
        if (-not $externalDone) { $pending['external'] = 'external|control|w' }
        if ($pending.Count -eq 0) {
            if (-not ($scheduler.IsDone('start') -and $scheduler.IsDone('stop'))) { $stuck = 'no actor could take a step' }
            $explorer.Finished()
            break
        }
        $choice = $explorer.Choose([string[]]@($pending.Keys), $pending)
        if ($explorer.Skipped) {
            $scheduler.Abort()
            break
        }
        if ($null -eq $choice) { $stuck = 'a replayed order took a different path'; break }
        if ($explorer.Redundant) {
            $scheduler.Abort()
            break
        }
        if ($choice -eq 'external') {
            $store.value = 4
            $externalDone = $true
        } elseif ($pending[$choice].StartsWith('lock|') -and (Test-OrderLockHeld $(if ($pending[$choice] -like '*lock:older*') { Join-Path (Join-Path $sessions 'process-governor-orders-older') 'backup.json' } else { $run.backupPath }))) {
            $timedOut.Add("${choice}:$($explorer.Run.Count - 1)") | Out-Null
            $scheduler.Refuse($choice)
        } else {
            $scheduler.Grant($choice)
        }
    }
    $problems = New-Object System.Collections.Generic.List[string]
    $skipped = $explorer.Skipped -or ($explorer.Redundant -and $explorer.Run.Count -le $explorer.SplitDepth)
    if ($explorer.Redundant -or $explorer.Skipped) {
        foreach ($actor in 'start', 'stop') { try { [void]$invocations[$actor].shell.EndInvoke($invocations[$actor].handle) } catch { } }
    } elseif ($stuck) {
        $problems.Add($stuck) | Out-Null
        foreach ($actor in 'start', 'stop') { $invocations[$actor].shell.Stop() }
    } else {
        foreach ($actor in 'start', 'stop') {
            try { [void]$invocations[$actor].shell.EndInvoke($invocations[$actor].handle) } catch { $problems.Add("$actor threw: $($_.Exception.Message)") | Out-Null }
            foreach ($record in $invocations[$actor].shell.Streams.Error) { $problems.Add("$actor error: $record") | Out-Null }
        }
    }
    foreach ($actor in 'start', 'stop') { $invocations[$actor].shell.Dispose() }
    $names = $explorer.Names()
    $external = [array]::IndexOf($names, 'external:external')
    $window = $false
    foreach ($actor in 'start', 'stop') {
        for ($i = 0; $i -lt $names.Count; $i++) {
            if ($names[$i] -ne "${actor}:write") { continue }
            $before = $i - 1
            while ($before -ge 0 -and -not $names[$before].StartsWith("${actor}:")) { $before-- }
            if ($before -ge 0 -and $names[$before] -eq "${actor}:check" -and $external -gt $before -and $external -lt $i) { $window = $true }
        }
    }
    if (-not $explorer.Redundant -and -not $skipped -and -not $stuck) {
        $steps = @($explorer.Run | ForEach-Object { "$($_.Choice):$($_.Pending[$_.Choice])" })
        $created = @(for ($i = 0; $i -lt $steps.Count; $i++) { if ($steps[$i] -like 'start:save|*+session-created|w') { $i } }) | Select-Object -First 1
        $begin = [array]::IndexOf($steps, 'stop:begin|session-created|r')
        $session = Read-RooIndustriesProcessGovernorJsonFile $run.sessionPath
        $target = if ($null -ne $created -and $begin -gt $created) { [string]$session.sessionId } elseif ($Setup -ne 'plain') { 'orders-older' } else { $null }
        $start = if (Test-Path -LiteralPath $run.startOutput) { Get-Content -LiteralPath $run.startOutput -Raw | ConvertFrom-Json } else { $null }
        $startFailed = $null -eq $start -or $start.status -eq 'failed'
        if ($startFailed -and @($timedOut | Where-Object { $_ -like 'start:*' }).Count -eq 0) { $problems.Add('Start failed') | Out-Null }
        $stop = if (Test-Path -LiteralPath $run.stopOutput) { Get-Content -LiteralPath $run.stopOutput -Raw | ConvertFrom-Json } else { $null }
        $firstBackupSave = [array]::IndexOf($steps, 'start:save|session/backup.json|w')
        $firstUndoRead = [array]::IndexOf($steps, 'stop:read|session/backup.json|r')
        $earlyUndo = $target -eq [string]$session.sessionId -and ($firstBackupSave -lt 0 -or ($firstUndoRead -ge 0 -and $firstUndoRead -lt $firstBackupSave))
        if ($null -eq $stop -or $stop.status -eq 'failed') {
            if (-not ($null -eq $target -or $earlyUndo -or @($timedOut | Where-Object { $_ -like 'stop:*' }).Count -gt 0)) { $problems.Add("Undo failed: $(if ($stop) { @($stop.errors | ForEach-Object { $_.message }) -join '; ' } else { 'no result' })") | Out-Null }
        } elseif ($stop.sessionId -ne $target) { $problems.Add("Undo picked session $($stop.sessionId) where the latest readable session was $target") | Out-Null }
        $backup = if (Test-RooIndustriesOperationWriteStarted $run.backupPath) { Read-RooIndustriesProcessGovernorJsonFile $run.backupPath } else { $null }
        $left = @(@($backup.snapshots) | Where-Object { $null -ne $_ } | ForEach-Object { @($_.controlChanges) } | Where-Object { $null -ne $_ })
        $expected = 5
        $outside = $false
        $written = 0
        for ($i = 0; $i -lt $names.Count; $i++) {
            if ($names[$i] -eq 'external:external') { $expected = 4; $outside = $true; continue }
            if ($names[$i] -notlike '*:write') { continue }
            $value = [int]$store.writes[$written]
            $written++
            $actor = $names[$i].Split(':')[0]
            $before = $i - 1
            while ($before -ge 0 -and -not $names[$before].StartsWith("${actor}:")) { $before-- }
            $gap = $before -ge 0 -and $names[$before] -eq "${actor}:check" -and $external -gt $before -and $external -lt $i
            if ($outside -and -not $gap -and $value -eq 5) { $problems.Add("$actor restored $value over the other program's value at step $i") | Out-Null; continue }
            $expected = $value
            $outside = $false
        }
        if ([int]$store.value -ne $expected) { $problems.Add("memory priority ended at $($store.value), expected $expected") | Out-Null }
        if ($left.Count -gt 0 -and $timedOut.Count -eq 0) { $problems.Add("backup still holds $($left.Count) record(s)") | Out-Null }
        if (-not $startFailed -and [bool]$session.restorable -ne ($left.Count -gt 0)) { $problems.Add("session offers Restore $($session.restorable) with $($left.Count) record(s) left") | Out-Null }
    }
    if ($timedOut.Count -gt 0) { $names = @($names) + @('timed out: ' + ($timedOut -join ', ')) }
    return [pscustomobject]@{ names = $names; problems = @($problems.ToArray()); redundant = $explorer.Redundant; skipped = $skipped; window = $window; form = $explorer.Form($false); full = $explorer.Form($true) }
}

$scheduler = [RooIndustriesOrderScheduler]::new()
$explorer = [RooIndustriesOrderExplorer]::new()
$explorer.SplitDepth = $SplitDepth
$explorer.First = $Leaves[0]
$explorer.Last = $Leaves[1]
$self = Get-Process -Id $PID
$store = [hashtable]::Synchronized(@{ value = 5; samples = 0; name = ($self.ProcessName + '.exe'); path = $self.Path })
$runspaces = @{}
$schedules = 0
$skippedRuns = 0
$redundantRuns = 0
$windows = 0
$forms = @{}
$traces = @{}
try {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $catalog = Join-Path $root 'protected.json'
    ([ordered]@{ schemaVersion = 1; protectedProcesses = @() } | ConvertTo-Json) | Set-Content -LiteralPath $catalog -Encoding UTF8
    $profile = Join-Path $root 'profile.json'
    ([ordered]@{
        schemaVersion = 1; profileId = 'orders'; protectedCatalogPath = $catalog
        governor = [ordered]@{
            thresholds = [ordered]@{ totalCpuPressureThresholdPercent = 1; perProcessCpuThresholdPercent = 1; timeOverThresholdSeconds = 0; minimumRestraintSeconds = 0
                restoreCpuThresholdPercent = 0.01; cooldownAfterRestoreSeconds = 0; maxSessionDurationSeconds = 1; pollIntervalSeconds = 1 }
            restraint = [ordered]@{ priorityClass = ''; ioPriority = $null; memoryPriority = 2; gpuPriority = $null }
            excludeForegroundProcess = $true
            protectedProcesses = @()
            candidateSelectors = @([ordered]@{ ruleId = 'orders'; enabled = $true; match = [ordered]@{ processNames = @($store.name) }; reason = 'orders'; reasonCodes = @('ORDERS'); risk = 'low' })
        }
    } | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $profile -Encoding UTF8
    $stateRoot = Join-Path $root 'state'
    $sessions = Resolve-RooIndustriesProcessGovernorStateRoot $stateRoot
    $run = [pscustomobject]@{ profile = $profile; stateRoot = $stateRoot; startOutput = (Join-Path $root 'start.json'); stopOutput = (Join-Path $root 'stop.json'); sessionPath = ''; backupPath = '' }
    foreach ($actor in 'start', 'stop') {
        $runspaces[$actor] = [RunspaceFactory]::CreateRunspace()
        $runspaces[$actor].Open()
        $shell = [PowerShell]::Create()
        $shell.Runspace = $runspaces[$actor]
        [void]$shell.AddScript($actorSetup, $false).AddArgument($PSScriptRoot).AddArgument($scheduler).AddArgument($store).AddArgument($actor)
        [void]$shell.Invoke()
        if ($shell.HadErrors) { throw "The $actor actor did not load: $($shell.Streams.Error | Select-Object -First 1)" }
        $shell.Dispose()
    }
    while ($true) {
        $result = Invoke-OrderRun
        if ($result.skipped) { $skippedRuns++ }
        elseif ($result.redundant) { $schedules++; $redundantRuns++ }
        else {
            $schedules++
            $forms[$result.form] = $true
            $traces[$result.full] = $true
            if ($result.window) { $windows++ }
            $name = $result.names -join ' '
            if ($result.problems.Count -gt 0) {
                $failures.Add($name) | Out-Null
                Write-Host "FAIL [$name]: $($result.problems -join '; ')"
            }
            else { Write-Host "ORDER $schedules leaf $($explorer.Leaves.Count) [$name]" }
        }
        if ($Limit -gt 0 -and $schedules + $skippedRuns -ge $Limit) { break }
        if (-not $explorer.NextBranch()) { break }
    }
} catch {
    $failures.Add('check') | Out-Null
    Write-Host "FAIL Governor restore order check ($Setup) failed: $($_.Exception.Message)"
} finally {
    foreach ($runspace in $runspaces.Values) { $runspace.Dispose() }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

function Get-OrderLeafHash([int]$Count) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((@($explorer.Leaves | Select-Object -First $Count) -join "`n")))).Replace('-', '').Substring(0, 16) } finally { $sha.Dispose() }
}
$owned = if ($Leaves[1] -gt 0) { [math]::Min($Leaves[1], $explorer.Leaves.Count) } else { $explorer.Leaves.Count }
Write-Host "ORDER PARTS setup=$Setup depth=$SplitDepth first=$($Leaves[0]) last=$($Leaves[1]) walked=$owned before=$(Get-OrderLeafHash ($Leaves[0] - 1)) through=$(Get-OrderLeafHash $owned) skipped=$skippedRuns total=$($explorer.Leaves.Count) all=$(Get-OrderLeafHash $explorer.Leaves.Count)"
$summary = "$schedules schedule(s), $redundantRuns stopped once they repeated a covered order, $($traces.Count) distinct trace(s) run, $($forms.Count) distinct two-writer trace(s), $windows with the other program's write between a check and its write"
if ($failures.Count -gt 0) {
    Write-Host "FAIL Governor restore orders ($Setup): $($failures.Count) order(s) broke a rule; $summary."
    exit 1
}
Write-Host "PASS Governor restore orders ($Setup): every order kept every rule; $summary."
exit 0
