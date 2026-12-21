param(
    [ValidateSet('Breakaway','LateBreakaway','Intermediate','ReusedPid','ReusedChild','AfterSweep','Survivor')][string]$IsolatedOrder,
    [guid]$RunId
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$runner = Get-Command (Join-Path $repoRoot 'tools\scripts\Test-Baseline.ps1')
$statements = $runner.ScriptBlock.Ast.EndBlock.Statements
$functions = $statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -like '*-Baseline*' }
$loop = $statements | Where-Object { $_ -is [Management.Automation.Language.ForEachStatementAst] -and $_.Extent.Text.Contains('[RooIndustriesJobChild]::Start') }
$record = $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$summary' }
foreach ($definition in $functions) { . ([scriptblock]::Create($definition.Extent.Text)) }
$realSnapshot = (Get-Command Add-BaselineDescendants).ScriptBlock
$realProcesses = (Get-Command Get-BaselineProcesses).ScriptBlock
$realDeadline = (Get-Command New-BaselineDeadline).ScriptBlock
$realGrace = (Get-Command Wait-BaselineGrace).ScriptBlock
$realStop = (Get-Command Stop-BaselineSurvivors).ScriptBlock
$realSurvivors = (Get-Command Get-BaselineSurvivors).ScriptBlock
$runSuite = [scriptblock]::Create($loop.Extent.Text)
$summarize = [scriptblock]::Create($record.Extent.Text)
$assignments = @{}
foreach ($statement in $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] }) { $assignments[$statement.Left.Extent.Text] = [scriptblock]::Create($statement.Extent.Text + '; ' + $statement.Left.Extent.Text.Split(']')[-1]) }
$savedActions = $env:GITHUB_ACTIONS; $savedDeadline = $env:ROO_INDUSTRIES_JOB_DEADLINE
try {
    $env:GITHUB_ACTIONS = 'true'; $env:ROO_INDUSTRIES_JOB_DEADLINE = $null
    $missing = try { & $assignments['[DateTimeOffset]$jobDeadline'] | Out-Null; 'no error' } catch { $_.Exception.Message }
} finally { $env:GITHUB_ACTIONS = $savedActions; $env:ROO_INDUSTRIES_JOB_DEADLINE = $savedDeadline }
if ($missing -notlike 'The workflow did not record the job deadline*') { throw "The runner did not refuse a CI run without the job deadline: $missing" }
$clockRead = $assignments['$finish'].ToString() -split [regex]::Escape('[DateTimeOffset]::UtcNow')
if ($clockRead.Count -ne 2) { throw "The runner's job budget does not read the clock exactly once, so the check cannot hold its clock: $($assignments['$finish'])" }
$budget = & { $clock = [DateTimeOffset]::UtcNow; $jobDeadline = $clock.AddSeconds(1000); $BuildFrontend = $true; $shardPlan = @{ buildFrontendSeconds = 200 }; (& ([scriptblock]::Create($clockRead -join '$clock'))).milliseconds / 1000 }
if ($budget -ne 680) { throw "The runner did not keep 120 s and the frontend build reserve before the job deadline: $budget, not 680" }
$hostDotNet = $env:ROO_INDUSTRIES_DOTNET_EXE
$TestTimeoutSeconds = 1
$suiteTimeoutSeconds = @{}
if (-not $IsolatedOrder) { $RunId = [guid]::NewGuid() }
$root = Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-timeout-' + $RunId.ToString('N'))
$fixture = @'
param([switch]$Nested, [switch]$Intermediate)
$ErrorActionPreference = 'Stop'
$order = Split-Path $PSScriptRoot -Leaf
$detached = $order -in 'Breakaway','LateBreakaway','Intermediate','ReusedChild','AfterSweep','Survivor' -or ($order -eq 'ReusedPid' -and $Nested)
$name = 'Local\' + (Split-Path (Split-Path $PSScriptRoot -Parent) -Leaf) + '-' + $order
$ready = [Threading.EventWaitHandle]::OpenExisting($name + '-ready')
$release = [Threading.EventWaitHandle]::OpenExisting($name + '-release')
$role = if ($Nested) { 'nested' } elseif ($Intermediate) { 'intermediate' } else { 'top' }
$folder = Join-Path $PSScriptRoot $role
try {
    [IO.Directory]::CreateDirectory($folder) | Out-Null
    if ($role -eq 'top') {
        Write-Host 'before timeout: host'
        Write-Output 'before timeout: output'
        [Console]::Error.WriteLine('before timeout: error')
        Write-Host 'FAIL before timeout'
        Write-Host '::error::x'
        Write-Host '##[add-mask]y'
    }
    if (($order -in 'Ignore','DuringKill','LateBreakaway','ReusedChild','AfterSweep' -and -not $Nested) -or ($order -eq 'Orphan' -and $Nested)) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class HoldConsole {
    delegate bool Handler(uint kind);
    static EventWaitHandle received;
    static Handler handler = delegate(uint kind) { return kind == 0 && received.Set(); };
    [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(Handler callback, bool add);
    public static void Install(string name) {
        received = EventWaitHandle.OpenExisting(name);
        if (!SetConsoleCtrlHandler(handler, true)) throw new InvalidOperationException();
    }
}
"@
        [HoldConsole]::Install($name + '-received')
    }
    if ($order -in 'Intermediate','Orphan' -and $role -eq 'top') {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Intermediate
        if ($order -eq 'Orphan') {
            if ($LASTEXITCODE -ne 0 -or -not $release.WaitOne(10000)) { throw 'The orphan did not start.' }
            [void]$ready.Set()
        }
    } elseif ($detached -and -not $Nested) {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class DetachedWorker {
    [StructLayout(LayoutKind.Sequential)]
    public struct Startup {
        public int size;
        public IntPtr reserved, desktop, title;
        public int x, y, width, height, columns, rows, fill, flags;
        public short show, count;
        public IntPtr data, input, output, error;
    }
    public struct Info { public IntPtr process, thread; public int pid, tid; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string app, StringBuilder command, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref Startup startup, out Info info);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    public static void Start(string exe, string script) {
        Startup startup = new Startup { size = Marshal.SizeOf(typeof(Startup)) };
        var command = new StringBuilder("\"" + exe + "\" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -Nested");
        Info info;
        if (!CreateProcessW(exe, command, IntPtr.Zero, IntPtr.Zero, false, 0x09000000, IntPtr.Zero, null, ref startup, out info)) throw new Win32Exception();
        CloseHandle(info.thread);
        CloseHandle(info.process);
    }
}
"@
        if ($order -in 'LateBreakaway','AfterSweep') {
            if ($order -eq 'AfterSweep') { [void]$ready.Set() }
            if (-not $release.WaitOne(30000)) { throw 'The snapshot did not finish.' }
            [void]$release.Reset()
        }
        if ($Intermediate) { [void]$ready.Set() }
        else { [DetachedWorker]::Start((Join-Path $PSHOME 'powershell.exe'), $PSCommandPath) }
        if ($order -eq 'AfterSweep') { return }
    } elseif ($order -eq 'DuringGrace' -and -not $Nested) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Nested
    } elseif (($order -eq 'Separate' -and -not $Nested) -or ($order -eq 'Orphan' -and $Intermediate)) {
        $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
        $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Nested'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $child = [Diagnostics.Process]::Start($start)
        if ($Intermediate) { return }
    } else {
        if ($detached -or $order -eq 'Orphan') {
            $started = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToFileTimeUtc()
            [IO.File]::WriteAllText($folder + '.marker', [string]$PID + ' ' + $started)
        }
        if ($order -eq 'Orphan') { [void]$release.Set() }
        else { [void]$ready.Set() }
    }
    if ($order -in 'BeforeSignal','DuringKill','ReusedPid' -or ($detached -and $Nested)) { [void]$release.WaitOne(90000) }
    else { Start-Sleep -Seconds 90 }
} finally {
    if ($Intermediate -and $detached) { [DetachedWorker]::Start((Join-Path $PSHOME 'powershell.exe'), $PSCommandPath) }
    [IO.Directory]::Delete($folder)
    [IO.File]::WriteAllText($folder + '.done', 'finally ran')
    if ($child) { $child.Dispose() }
    $release.Dispose()
    $ready.Dispose()
}
'@

$recoverFixture = @'
param([switch]$Recover)
$ErrorActionPreference = 'Stop'
$order = Split-Path $PSScriptRoot -Leaf
$left = Join-Path $PSScriptRoot 'left'
if ($Recover) {
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'recovered'), 'x')
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'recoveryStarted'), [DateTime]::UtcNow.Ticks)
    if ($env:ROO_INDUSTRIES_DEADLINE_RECORDS -or $env:ROO_INDUSTRIES_DEADLINE_SIGNAL) { 'FAIL recovery got the job deadline'; exit 1 }
    if ($order -eq 'Recover') { [IO.Directory]::Delete($left); return }
    'FAIL recovery kept left'
    if ($order -eq 'RecoverLate') { Start-Sleep -Seconds 90 }
    exit 1
}
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'started'), 'x')
[IO.Directory]::CreateDirectory($left) | Out-Null
$ready = [Threading.EventWaitHandle]::OpenExisting('Local\' + (Split-Path (Split-Path $PSScriptRoot -Parent) -Leaf) + '-' + $order + '-ready')
[void]$ready.Set()
Start-Sleep -Seconds 90
'@

function Invoke-Suite([string]$Order) {
    $ResultsRoot = [IO.Directory]::CreateDirectory((Join-Path $root $Order)).FullName
    $path = Join-Path $ResultsRoot 'suite.ps1'
    [IO.File]::WriteAllText($path, $(if ($Order -in 'Recover','RecoverFails','RecoverLate','OutOfTime') { $recoverFixture } else { $fixture }))
    $finish = & $realDeadline $(if ($Order -eq 'OutOfTime') { 380 } else { 86400 })
    Assert-RooIndustriesValidationScript $path
    $testScripts = @(Get-Item -LiteralPath $path)
    $results = New-Object System.Collections.Generic.List[object]
    $invocation = [guid]::NewGuid().ToString('N')
    $outputReaderFailure = $false
    $steps = [Collections.Generic.List[string]]::new()
    $worker = @{}
    function Open-OrderWorker {
        if (-not $worker.process) {
            $identity = Read-RooIndustriesLimitedMarker (Join-Path $ResultsRoot 'nested.marker')
            $worker.process = Get-RooIndustriesLimitedTarget $identity
        }
        if (-not $worker.process -or $worker.process.HasExited) { throw 'The child must be alive before the sweep.' }
        $started = $worker.process.StartTime.ToUniversalTime()
        $worker.created = $started.AddTicks(-($started.Ticks % 10))
        $worker.path = $worker.process.MainModule.FileName
    }
    function New-BaselineDeadline($Seconds) {
        $deadline = & $realDeadline $Seconds
        if ($Seconds -eq 3) { $worker.graceClock = $deadline.clock }
        return $deadline
    }
    if ($Order -in 'ReusedPid','ReusedChild') {
        function Get-BaselineProcesses($Deadline, $Notes, $Operation, $Properties) {
            if ($fakeRows) { return $fakeRows }
            $rows = & $realProcesses $Deadline $Notes $Operation $Properties
            if ($Order -eq 'ReusedPid' -and -not $steps.Contains('grace')) {
                if ($rows.ProcessId -notcontains $process.Id) { throw 'The query missed the original owner.' }
                [void]$ready.Reset()
                [void]$release.Set()
                if (-not $job.TryFinish(5000)) { throw 'The original owner must exit before PID reuse.' }
                [void]$release.Reset()
                $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
                $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $path + '" -Nested'
                $start.UseShellExecute = $false
                $start.CreateNoWindow = $true
                $worker.process = [Diagnostics.Process]::Start($start)
                if (-not $ready.WaitOne(5000)) { throw 'The unrelated child did not start.' }
                Open-OrderWorker
                return $rows
            }
            foreach ($row in $rows) {
                if ($Order -eq 'ReusedPid' -and $worker.process -and $row.ProcessId -eq $worker.process.Id -and $Operation -eq 'process tree snapshot') {
                    $steps.Add('reuse')
                    [pscustomobject]@{ ProcessId=$row.ProcessId; ParentProcessId=$process.Id; CreationDate=$row.CreationDate; ExecutablePath=$row.ExecutablePath }
                } else { $row }
            }
        }
    }
    if ($Order -eq 'RecoverLate') {
        function Get-BaselineSurvivors($Tree, $Notes, $Deadline) {
            & $realSurvivors $Tree $Notes $Deadline
            $finish.milliseconds = $finish.clock.ElapsedMilliseconds + 10000
        }
    }
    function Add-BaselineDescendants($Tree, $Notes, $Deadline, $Job) {
        if (-not $steps.Contains('grace') -and $Order -ne 'LateBreakaway' -and -not $ready.WaitOne(30000)) {
            throw 'The fixture did not start.'
        }
        if ($Order -eq 'ReusedChild' -and -not $steps.Contains('grace')) {
            Open-OrderWorker
            $owner = $Tree[$process.Id].created
            $fakeRows = @(
                [pscustomobject]@{ ProcessId=$process.Id; ParentProcessId=0; CreationDate=$owner.AddSeconds(-1) }
                [pscustomobject]@{ ProcessId=$worker.process.Id; ParentProcessId=$process.Id; CreationDate=$owner.AddTicks(10) }
            )
            & $realSnapshot $Tree $Notes $Deadline $Job
            if ($Tree[$process.Id].created -ne $owner -or $Tree.ContainsKey($worker.process.Id)) {
                throw 'The stale job member seeded its snapshot children.'
            }
            $fakeRows[0].CreationDate = $owner
            & $realSnapshot $Tree $Notes $Deadline $Job
            if ($Tree[$worker.process.Id].created -ne $fakeRows[1].CreationDate) { throw 'The original child was not recorded.' }
            return
        }
        & $realSnapshot $Tree $Notes $Deadline $Job
        if ($Order -eq 'ReusedPid' -and -not $steps.Contains('grace')) {
            if (-not $worker.created -or $Tree[$process.Id].lastSeen -eq [datetime]::MinValue) {
                throw "The child must start inside the original owner's query: $Notes"
            }
            $fakeRows = @(
                [pscustomobject]@{ ProcessId=$process.Id; ParentProcessId=0; CreationDate=$worker.created.AddTicks(-10) }
                [pscustomobject]@{ ProcessId=$worker.process.Id; ParentProcessId=$process.Id; CreationDate=$worker.created }
            )
            $replacement = $Tree.Clone()
            & $realSnapshot $replacement $Notes $Deadline $Job
            if ($replacement.ContainsKey($worker.process.Id)) { throw 'A live replacement parent admitted its unrelated child.' }
        }
    }
    function Wait-BaselineGrace($Job, $Seconds, $Notes, $Tree) {
        if ($Seconds -ne 30) { throw 'Unexpected default grace period.' }
        if ($Order -eq 'LateBreakaway') {
            [void]$release.Set()
            if (-not $ready.WaitOne(30000)) { throw 'The late child did not start.' }
        }
        if ($Order -eq 'Intermediate') { [void]$ready.Reset() }
        if ($Order -like 'Recover*' -and -not $ready.WaitOne(30000)) { throw 'The check did not start.' }
        if ($Order -eq 'BeforeSignal') {
            [void]$release.Set()
            if (-not $Job.TryFinish(5000)) { throw 'The fixture did not exit before the signal.' }
        }
        $steps.Add('grace')
        try {
            if ($Order -eq 'Ignore') {
                $encoding = [Console]::InputEncoding
                [Console]::InputEncoding = [Text.Encoding]::UTF8
            }
            & $realGrace $Job 3 $Notes $Tree
        } finally {
            if ($Order -eq 'Ignore') { [Console]::InputEncoding = $encoding }
            if ($worker.graceClock) { $worker.graceClock.Stop() }
        }
    }
    function Stop-BaselineSurvivors($Tree, $Notes, $Deadline) {
        if ($Order -eq 'DuringKill') {
            [void]$release.Set()
            if ($job.WaitForExit(5000)) { $steps.Add('exit') }
        }
        if ($Order -eq 'AfterSweep') {
            [void]$ready.Reset()
            [void]$release.Set()
            if (-not $job.TryFinish(5000)) { throw 'The owner did not exit after starting the breakaway child.' }
        }
        if ($detached -or $Order -eq 'Orphan') {
            if (-not $ready.WaitOne(5000)) { throw 'The child did not start.' }
            Open-OrderWorker
            if ($process.HasExited -eq ($Order -in 'LateBreakaway','ReusedChild')) { throw 'The owner exited in the wrong order.' }
            if ($Order -eq 'AfterSweep' -and $Tree.ContainsKey($worker.process.Id)) { throw 'The child appeared before the sweep snapshot.' }
            if ((-not $reportOnly -or $Order -eq 'AfterSweep') -and $worker.graceClock.ElapsedMilliseconds -lt 3000) { throw 'The sweep started before grace expired.' }
            if ($Order -eq 'Survivor') {
                $Deadline.clock.Stop()
                $Deadline.milliseconds = $Deadline.clock.ElapsedMilliseconds + 500
                if (@(Get-BaselineSurvivors $Tree $Notes $Deadline).Count -or
                    $Notes -notcontains 'Skipped survivor check because its deadline expired.') {
                    throw 'The survivor query must skip a deadline with only 500 ms left.'
                }
                return 0
            }
        }
        & $realStop $Tree $Notes $Deadline
    }
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try { $console = (. $runSuite 6>&1 | ForEach-Object { [string]$_ }) -join "`n" }
        catch {
            if ($job) { $job.Dispose() }
            throw
        }
        . $summarize
        if ($Order -eq 'Recover') {
            $err = [IO.File]::ReadAllLines($summary.tests[0].stderr)
            if (-not $summary.tests[0].timedOut -or $summary.tests[0].recovered -ne $true -or @($summary.tests[0].leftoverProcesses).Count -or [IO.Directory]::Exists((Join-Path $ResultsRoot 'left')) -or
                [IO.File]::ReadAllText((Join-Path $ResultsRoot 'started')) -cne 'x' -or [IO.File]::ReadAllText((Join-Path $ResultsRoot 'recovered')) -cne 'x' -or
                -not @($err -like 'The recovery after the timeout finished*').Count -or $console -notmatch 'TIMEOUT suite\.ps1 .*, recovery: finished') {
                throw "The timeout did not run the check's recovery once without starting the check again: $console $testNotes"
            }
            return
        }
        if ($Order -in 'RecoverFails','RecoverLate') {
            if (-not $summary.tests[0].timedOut -or $summary.tests[0].recovered -ne $false -or $summary.failedCount -ne 1 -or $clock.Elapsed.TotalSeconds -gt 80 -or
                [IO.File]::ReadAllText((Join-Path $ResultsRoot 'recovered')) -cne 'x' -or $console -notmatch 'TIMEOUT suite\.ps1 .*, recovery: failed' -or
                ($Order -eq 'RecoverLate' -and ([DateTime]::UtcNow.Ticks - [long][IO.File]::ReadAllText((Join-Path $ResultsRoot 'recoveryStarted'))) / 1e7 -gt 25) -or
                ($Order -eq 'RecoverFails' -and $console -notmatch '(?m)^::stop-commands::([0-9a-f]{32})\nFAIL recovery kept left\n::\1::$')) {
                throw "$Order did not report its failed recovery within the job deadline: $console $testNotes"
            }
            return
        }
        if ($Order -eq 'OutOfTime') {
            if ($summary.failedCount -ne 1 -or -not $summary.tests[0].timedOut -or $summary.tests[0].timeoutSeconds -ne 0 -or $null -ne $summary.tests[0].stdout -or
                [IO.File]::Exists((Join-Path $ResultsRoot 'started')) -or $console -notmatch 'TIMEOUT suite\.ps1 not started') {
                throw "OutOfTime started a suite the job had no time left for: $console"
            }
            return
        }
        $forced = $Order -in 'Ignore','DuringKill','LateBreakaway','ReusedChild','AfterSweep','Orphan'
        if (-not $steps.Contains('grace') -or $graceful -eq $forced -or $forced -ne $received.WaitOne(0)) {
            throw "$Order took the wrong stop path: $steps $testNotes"
        }
        if ($Order -eq 'Ignore' -and $stopCount -lt 1) { throw 'The ignored interrupt did not lead to a forced stop.' }
        $leftovers = $summary.tests[0].leftoverProcesses
        if ($worker.process -and -not $reportOnly -and (-not $worker.process.HasExited -or $stopCount -lt 1 -or $leftovers.Count -or
            $testNotes -notcontains "Stopped PID $($worker.process.Id) - $($worker.path)")) {
            throw "$Order failed to stop and identify the child in the sweep (forced stops: $stopCount): $testNotes"
        }
        if ($Order -eq 'DuringKill' -and -not $steps.Contains('exit')) { throw 'The suite did not exit during the kill.' }
        if ($summary.failedCount -ne 1 -or -not $summary.tests[0].timedOut -or $watch.Elapsed.TotalSeconds -gt 60) { throw "$Order did not finish with a timeout." }
        $out = [IO.File]::ReadAllLines($summary.tests[0].stdout)
        $err = [IO.File]::ReadAllLines($summary.tests[0].stderr)
        if ($Order -eq 'Ignore' -and $err -notcontains 'Skipped process tree snapshot because its deadline expired.') {
            throw 'The expired grace period did not skip the process query.'
        }
        if ($Order -eq 'ReusedPid' -and -not $steps.Contains('reuse')) { throw 'The reused PID was not observed.' }
        if ($reportOnly) {
            $survivor = $leftovers | Where-Object { $_.processId -eq $worker.process.Id }
            if ($worker.process.HasExited -or $stopCount -ne 0 -or $survivor.creationDate -ne $worker.created.ToString('o') -or
                $survivor.path -ne $worker.path -or
                $err -notcontains "Surviving PID $($worker.process.Id) - $($survivor.path)") {
                throw "The survivor report must include the detached child's identity and path: $testNotes"
            }
        }
        if ($summary.outputReaderFailure -or $out -notcontains 'before timeout: host' -or
            $out -notcontains 'before timeout: output' -or $err -notcontains 'before timeout: error') {
            throw "$Order lost output: $out $err"
        }
        $block = [regex]::Match($console, '(?m)^::stop-commands::([0-9a-f]{32})\nFAIL before timeout\n::error::x\n##\[add-mask\]y\n::\1::$')
        if (-not $block.Success -or $console.Remove($block.Index, $block.Length) -cmatch 'FAIL before timeout|::error::x|##\[add-mask\]y') {
            throw "$Order printed the failed check outside a stop-commands block: $console"
        }
        $roles = if ($detached -or $Order -in 'DuringGrace','Separate','Orphan') { 'top','nested' } else { 'top' }
        if ($Order -in 'Intermediate','Orphan') { $roles += 'intermediate' }
        foreach ($role in $roles) {
            $folder = Join-Path $ResultsRoot $role
            $expected = $Order -notin 'Ignore','LateBreakaway','ReusedChild' -and -not ($worker.process -and $role -eq 'nested')
            if ([IO.File]::Exists($folder + '.done') -ne $expected -or [IO.Directory]::Exists($folder) -eq $expected) { throw "$Order failed cleanup for $role." }
        }
    } finally {
        if ($worker.process) { $worker.process.Dispose() }
    }
}

function Open-OrderEvent([string]$Name) {
    if ($IsolatedOrder) { return [Threading.EventWaitHandle]::OpenExisting($Name) }
    return [Threading.EventWaitHandle]::new($false, 'ManualReset', $Name)
}

function Invoke-Order([string]$Order) {
    $reportOnly = $Order -in 'Intermediate','ReusedPid','AfterSweep','Survivor'
    $detached = $reportOnly -or $Order -in 'Breakaway','LateBreakaway','ReusedChild'
    $name = 'Local\' + (Split-Path $root -Leaf) + '-' + $Order
    $ready = Open-OrderEvent ($name + '-ready')
    $release = Open-OrderEvent ($name + '-release')
    $received = Open-OrderEvent ($name + '-received')
    $scope = $null
    try {
        if ($detached -and -not $IsolatedOrder) {
            $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
            $start.Arguments = Join-RooIndustriesWindowsArguments @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-IsolatedOrder',$Order,'-RunId',$RunId.ToString())
            $scope = [RooIndustriesJobChild]::Start($start)
            if (-not $scope.WaitForExit(60000)) { throw "$Order did not exit within 60 seconds." }
            if ($scope.ExitCode -ne 0) { throw "$Order failed with exit code $($scope.ExitCode)." }
        } else { Invoke-Suite $Order }
    } finally {
        try {
            if ($scope) {
                [void]$release.Set()
                try { [void]$scope.TryFinish(5000) }
                finally { $scope.Dispose(); $scope.Release() }
            }
        } finally {
            $received.Dispose()
            $release.Dispose()
            $ready.Dispose()
        }
    }
    if (-not $IsolatedOrder) { Write-Host "PASS $Order" }
}

if ($IsolatedOrder) { Invoke-Order $IsolatedOrder; return }
try {
    foreach ($case in 'BeforeSignal','DuringGrace','Ignore','DuringKill','Separate','Orphan','Breakaway','LateBreakaway','Intermediate','ReusedPid','ReusedChild','AfterSweep','Survivor','Recover','RecoverFails','RecoverLate','OutOfTime') { Invoke-Order $case }
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
