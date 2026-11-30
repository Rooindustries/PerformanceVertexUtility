param([string[]]$Order = @('plain/release', 'plain/final', 'olderSibling/release', 'temporaryBackup/release'))
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ProcessGovernor.Common.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) "roo-industries-governor-orders-$([guid]::NewGuid().ToString('N'))"
$failures = New-Object System.Collections.Generic.List[string]
$covered = 0

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Threading;
public sealed class RooIndustriesOrderScheduler {
    private readonly object gate = new object();
    private readonly Dictionary<string, SemaphoreSlim> turns = new Dictionary<string, SemaphoreSlim>();
    private readonly Dictionary<string, string> pending = new Dictionary<string, string>();
    private readonly HashSet<string> done = new HashSet<string>();
    public readonly List<string> Trace = new List<string>();
    public void Reset(string[] actors) {
        lock (gate) { pending.Clear(); done.Clear(); Trace.Clear(); foreach (string actor in actors) { turns[actor] = new SemaphoreSlim(0); } }
    }
    public void Step(string actor, string step) {
        lock (gate) { pending[actor] = step; Monitor.PulseAll(gate); }
        turns[actor].Wait();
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
        lock (gate) { Trace.Add(actor + ":" + pending[actor]); pending.Remove(actor); }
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
'@

$actorSetup = @'
param($ScriptsRoot, $Scheduler, $Store, $Actor, $StartScript)
$ErrorActionPreference = 'Stop'
. (Join-Path $ScriptsRoot 'ProcessGovernor.Common.ps1')
$global:OrderScheduler = $Scheduler
$global:OrderStore = $Store
$global:OrderActor = $Actor
function global:Get-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process)
    $value = [int]$global:OrderStore.value
    return [pscustomobject]@{ available = $true; value = $value; name = (Convert-RooIndustriesMemoryPriorityName $value); status = 0 }
}
function global:Set-RooIndustriesProcessMemoryPriority {
    param([System.Diagnostics.Process]$Process, [object]$Priority)
    if (-not (Test-RooIndustriesMemoryPriorityAllowed $Priority)) { throw "Memory priority '$Priority' is outside the allow-list." }
    $global:OrderStore.value = [int]$Priority
    if ([int]$Priority -eq [int]$global:OrderStore.original) { $global:OrderStore.restored = $true }
}
function global:Get-RooIndustriesGovernorProcessControls { param([System.Diagnostics.Process]$Process) return @() }
function global:Invoke-OrderLock { param([string]$Path) $global:OrderScheduler.Step($global:OrderActor, 'lock'); & (Get-Command -Name Lock-RooIndustriesOperation -CommandType Function) -Path $Path }
function global:Invoke-OrderRead { param([string]$Path) $global:OrderScheduler.Step($global:OrderActor, 'read'); & (Get-Command -Name Read-RooIndustriesProcessGovernorJsonFile -CommandType Function) -Path $Path }
function global:Invoke-OrderPlan { param($Snapshot, $CurrentState) $global:OrderScheduler.Step($global:OrderActor, 'plan'); & (Get-Command -Name Get-RooIndustriesGovernorRestorePlan -CommandType Function) $Snapshot $CurrentState }
function global:Invoke-OrderWrite { param([System.Diagnostics.Process]$Process, [object]$Change) $global:OrderScheduler.Step($global:OrderActor, 'write'); & (Get-Command -Name Invoke-RooIndustriesProcessControlChange -CommandType Function) $Process $Change }
function global:Invoke-OrderSave { param([object]$Value, [string]$Path) $global:OrderScheduler.Step($global:OrderActor, 'save'); & (Get-Command -Name Write-RooIndustriesProcessGovernorJsonFile -CommandType Function) $Value $Path }
function global:Invoke-OrderDrop { param($Snapshot, $Control) $global:OrderScheduler.Step($global:OrderActor, 'drop'); & (Get-Command -Name Complete-RooIndustriesGovernorRestoreControl -CommandType Function) $Snapshot $Control }
Set-Alias -Name Lock-RooIndustriesOperation -Value Invoke-OrderLock -Scope Global
Set-Alias -Name Read-RooIndustriesProcessGovernorJsonFile -Value Invoke-OrderRead -Scope Global
Set-Alias -Name Get-RooIndustriesGovernorRestorePlan -Value Invoke-OrderPlan -Scope Global
Set-Alias -Name Invoke-RooIndustriesProcessControlChange -Value Invoke-OrderWrite -Scope Global
Set-Alias -Name Write-RooIndustriesProcessGovernorJsonFile -Value Invoke-OrderSave -Scope Global
Set-Alias -Name Complete-RooIndustriesGovernorRestoreControl -Value Invoke-OrderDrop -Scope Global
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($StartScript, [ref]$tokens, [ref]$parseErrors)
foreach ($function in $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] }) {
    . ([scriptblock]::Create($function.Extent.Text.Replace('function ' + $function.Name, 'function global:' + $function.Name)))
}
$stopText = [IO.File]::ReadAllText((Join-Path $ScriptsRoot 'Stop-ProcessGovernorSession.ps1')).Replace(". (Join-Path `$PSScriptRoot 'ProcessGovernor.Common.ps1')", '')
$global:OrderStop = [scriptblock]::Create($stopText)
'@

$startRun = @'
param($Run)
try {
    $backup = Get-Content -LiteralPath $Run.backupMemory -Raw | ConvertFrom-Json
    $snapshots = New-Object System.Collections.Generic.List[object]
    foreach ($snapshot in @($backup.snapshots)) { $snapshots.Add($snapshot) | Out-Null }
    $active = [pscustomobject]@{ processId = $PID; snapshot = $snapshots[0]; restrainedAtLocal = (Get-Date).AddMinutes(-10); lowCpuSampleCount = 1 }
    $decision = [pscustomobject]@{ foregroundMatched = ($Run.startKind -eq 'release'); skipReasons = @('Process is in the foreground.') }
    $arguments = @{
        Key = 'k'; Active = $active; Process = [pscustomobject]@{ pid = $PID; cpuPercent = 0 }; Decision = $decision
        Config = [pscustomobject]@{ minimumRestraintSeconds = 0; restoreCpuThresholdPercent = 5 }
        ActiveRestraints = @{ k = $active }; LastRestoreAt = @{}
        RestoredItems = New-Object System.Collections.Generic.List[object]; PollRestoredItems = New-Object System.Collections.Generic.List[object]
        LeftAsSetItems = New-Object System.Collections.Generic.List[object]; Errors = New-Object System.Collections.Generic.List[object]
        Snapshots = $snapshots; BackupManifest = $backup; BackupPath = $Run.backupPath; PollIndex = 1; CalmReason = 'calm'; Now = Get-Date
    }
    $accepted = (Get-Command Invoke-GovernorActiveRestore).Parameters.Keys
    $splat = @{}
    foreach ($name in @($arguments.Keys)) { if ($accepted -contains $name) { $splat[$name] = $arguments[$name] } }
    $released = Invoke-GovernorActiveRestore @splat
    [pscustomobject]@{ released = $released; restored = @($arguments.RestoredItems.ToArray()); errors = @($arguments.Errors.ToArray()) }
} finally {
    $global:OrderScheduler.Finish($global:OrderActor)
}
'@

$stopRun = @'
param($Run)
try {
    & $global:OrderStop -StateRoot $Run.stateRoot -OutputPath $Run.stopOutput -ConfirmApply | Out-Null
} finally {
    $global:OrderScheduler.Finish($global:OrderActor)
}
'@

function New-OrderFixture {
    param([string]$Variant)
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    $stateRoot = Join-Path $root 'state'
    $sessions = Resolve-RooIndustriesProcessGovernorStateRoot $stateRoot
    $directory = Join-Path $sessions 'process-governor-orders-target'
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $self = Get-Process -Id $PID
    $sessionPath = Join-Path $directory 'session.json'
    $backupPath = Join-Path $directory 'backup.json'
    $backup = [ordered]@{
        schemaVersion = 1; backupId = 'orders-backup'; sessionId = 'orders-target'; actionId = 'performance.governor.startSession'; profileId = 'orders'; dryRun = $false
        snapshots = @([ordered]@{
            processId = $PID; processName = $self.ProcessName; executablePath = $self.Path; processStartTimeUtc = (Get-RooIndustriesProcessStartTimeUtc $self)
            originalMemoryPriority = 5; proposedMemoryPriority = 2; profileId = 'orders'; ruleId = 'orders'; sessionId = 'orders-target'
            controlChanges = @([ordered]@{ control = 'memoryPriority'; currentValue = 5; proposedValue = 2; action = 'setMemoryPriority'; reason = 'orders'; outcome = 'applied' })
        })
    }
    Write-RooIndustriesOperationJson $backup $backupPath
    $memory = Join-Path $root 'backup-memory.json'
    [IO.File]::Copy($backupPath, $memory)
    Write-RooIndustriesOperationJson ([ordered]@{ sessionId = 'orders-target'; profileId = 'orders'; dryRun = $false; status = 'running'; sessionStatus = 'running'; restorable = $true; backupManifestPath = $backupPath }) $sessionPath
    [IO.File]::SetLastWriteTimeUtc($sessionPath, [DateTime]::UtcNow.AddHours(-1))
    [IO.Directory]::SetLastWriteTimeUtc($directory, [DateTime]::UtcNow.AddHours(-1))
    if ($Variant -eq 'olderSibling') {
        $older = Join-Path $sessions 'process-governor-orders-older'
        New-Item -ItemType Directory -Path $older -Force | Out-Null
        $olderSession = Join-Path $older 'session.json'
        Write-RooIndustriesOperationJson ([ordered]@{ sessionId = 'orders-older'; profileId = 'orders'; dryRun = $false; status = 'completed'; sessionStatus = 'completed'; restorable = $false; backupManifestPath = (Join-Path $older 'backup.json') }) $olderSession
        [IO.File]::SetLastWriteTimeUtc($olderSession, [DateTime]::UtcNow.AddHours(-2))
        [IO.File]::WriteAllText((New-RooIndustriesTemporaryPath $olderSession), '{"sessionId":"orders-ol')
    }
    if ($Variant -eq 'temporaryBackup') {
        $temporary = New-RooIndustriesTemporaryPath $backupPath
        [IO.File]::Move($backupPath, $temporary)
        [IO.File]::SetLastWriteTimeUtc($temporary, [DateTime]::UtcNow.AddMinutes(-1))
    }
    return [pscustomobject]@{ stateRoot = $stateRoot; backupPath = $backupPath; backupMemory = $memory; stopOutput = (Join-Path $root 'stop.json'); startKind = $null }
}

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

function Invoke-Order {
    param([string]$Variant, [string]$Kind, [string]$First, [int]$Switch, [int]$External)
    $run = New-OrderFixture $Variant
    $run.startKind = $Kind
    $store.value = 2
    $store.original = 5
    $store.restored = $false
    $second = if ($First -eq 'start') { 'stop' } else { 'start' }
    $scheduler.Reset(@('start', 'stop'))
    $invocations = @{}
    foreach ($actor in 'start', 'stop') {
        $shell = [PowerShell]::Create()
        $shell.Runspace = $runspaces[$actor]
        [void]$shell.AddScript($(if ($actor -eq 'start') { $startRun } else { $stopRun })).AddArgument($run)
        $invocations[$actor] = [pscustomobject]@{ shell = $shell; handle = $shell.BeginInvoke() }
    }
    $grants = @{ start = 0; stop = 0 }
    $total = 0
    $externalAfterRestore = $null
    $stuck = $null
    while ($true) {
        if (-not $scheduler.Settle(@('start', 'stop'), 60000)) { $stuck = 'an actor did not reach its next step'; break }
        if ($scheduler.IsDone('start') -and $scheduler.IsDone('stop')) { break }
        if ($total -eq $External -and $null -eq $externalAfterRestore) {
            $externalAfterRestore = [bool]$store.restored
            $store.value = 2
            $scheduler.Trace.Add('external:set')
        }
        $ready = @('start', 'stop' | Where-Object {
            $step = $scheduler.Pending($_)
            $null -ne $step -and -not ($step -eq 'lock' -and (Test-OrderLockHeld $run.backupPath))
        })
        if ($ready.Count -eq 0) { $stuck = 'no actor could take a step'; break }
        $pick = if ($grants[$First] -lt $Switch -and $ready -contains $First) { $First } elseif ($ready -contains $second) { $second } else { $First }
        $grants[$pick]++
        $total++
        $scheduler.Grant($pick)
    }
    if ($null -eq $externalAfterRestore) {
        $externalAfterRestore = [bool]$store.restored
        $store.value = 2
        $scheduler.Trace.Add('external:set')
    }
    $startResult = $null
    $problems = New-Object System.Collections.Generic.List[string]
    if ($stuck) {
        $problems.Add($stuck) | Out-Null
        foreach ($actor in 'start', 'stop') { $invocations[$actor].shell.Stop() }
    } else {
        foreach ($actor in 'start', 'stop') {
            try {
                $output = $invocations[$actor].shell.EndInvoke($invocations[$actor].handle)
                if ($actor -eq 'start') { $startResult = @($output)[-1] }
            } catch { $problems.Add("$actor threw: $($_.Exception.Message)") | Out-Null }
            foreach ($record in $invocations[$actor].shell.Streams.Error) { $problems.Add("$actor error: $record") | Out-Null }
        }
    }
    foreach ($actor in 'start', 'stop') { $invocations[$actor].shell.Dispose() }
    $expected = if ($externalAfterRestore) { 2 } else { 5 }
    if ([int]$store.value -ne $expected) { $problems.Add("memory priority ended at $($store.value), expected $expected") | Out-Null }
    $stop = if (Test-Path -LiteralPath $run.stopOutput) { Get-Content -LiteralPath $run.stopOutput -Raw | ConvertFrom-Json } else { $null }
    if ($null -eq $stop -or $stop.status -eq 'failed') { $problems.Add("Undo failed: $(if ($stop) { @($stop.errors | ForEach-Object { $_.message }) -join '; ' } else { 'no result' })") | Out-Null }
    elseif ($stop.sessionId -ne 'orders-target') { $problems.Add("Undo picked session $($stop.sessionId)") | Out-Null }
    $saved = Read-RooIndustriesProcessGovernorJsonFile $run.backupPath
    $left = @(@($saved.snapshots) | ForEach-Object { @($_.controlChanges) } | Where-Object { $null -ne $_ })
    if ($left.Count -gt 0) { $problems.Add("backup still holds $($left.Count) record(s)") | Out-Null }
    foreach ($item in @($startResult.restored)) {
        if ([string]$item.restoredMemoryPriority -ne '5') { $problems.Add("Start reported restored memory priority $($item.restoredMemoryPriority)") | Out-Null }
    }
    return [pscustomobject]@{ total = $total; trace = ($scheduler.Trace -join ' '); problems = @($problems.ToArray()) }
}

$scheduler = [RooIndustriesOrderScheduler]::new()
$store = [hashtable]::Synchronized(@{ value = 2; original = 5; restored = $false })
$runspaces = @{}
try {
    foreach ($actor in 'start', 'stop') {
        $runspaces[$actor] = [RunspaceFactory]::CreateRunspace()
        $runspaces[$actor].Open()
        $shell = [PowerShell]::Create()
        $shell.Runspace = $runspaces[$actor]
        [void]$shell.AddScript($actorSetup, $false).AddArgument($PSScriptRoot).AddArgument($scheduler).AddArgument($store).AddArgument($actor).AddArgument((Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1'))
        [void]$shell.Invoke()
        if ($shell.HadErrors) { throw "The $actor actor did not load: $($shell.Streams.Error | Select-Object -First 1)" }
        $shell.Dispose()
    }
    foreach ($combination in $Order) {
        $variant, $kind = $combination -split '/'
        foreach ($first in 'start', 'stop') {
            for ($switch = 0; ; $switch++) {
                for ($external = 0; ; $external++) {
                    $result = Invoke-Order $variant $kind $first $switch $external
                    $covered++
                    $name = "$variant/$kind/$first-first/switch-$switch/external-$external"
                    if ($result.problems.Count -gt 0) { $failures.Add("$name [$($result.trace)]: $($result.problems -join '; ')") | Out-Null }
                    else { Write-Host "ORDER $name [$($result.trace)]" }
                    if ($external -ge $result.total) { break }
                }
                $firstSteps = @($result.trace -split ' ' | Where-Object { $_ -like "${first}:*" }).Count
                if ($switch -ge $firstSteps) { break }
            }
        }
    }
} catch {
    $failures.Add("Governor restore order check failed: $($_.Exception.Message)") | Out-Null
} finally {
    foreach ($runspace in $runspaces.Values) { $runspace.Dispose() }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

foreach ($failure in $failures) { Write-Host "FAIL $failure" }
if ($failures.Count -gt 0) {
    Write-Host "FAIL Governor restore orders: $($failures.Count) of $covered order(s) broke a rule."
    exit 1
}
Write-Host "PASS Governor restore orders: all $covered order(s) kept every rule."
