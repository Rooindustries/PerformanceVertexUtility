param(
    [ValidateSet('Breakaway','LateBreakaway','Intermediate','ReusedPid','Survivor')][string]$IsolatedOrder,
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
$realGrace = (Get-Command Wait-BaselineGrace).ScriptBlock
$realStop = (Get-Command Stop-BaselineSurvivors).ScriptBlock
$runSuite = [scriptblock]::Create($loop.Extent.Text)
$summarize = [scriptblock]::Create($record.Extent.Text)
$hostDotNet = $env:ROO_INDUSTRIES_DOTNET_EXE
$TestTimeoutSeconds = 1
$suiteTimeoutSeconds = @{}
if (-not $IsolatedOrder) { $RunId = [guid]::NewGuid() }
$root = Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-timeout-' + $RunId.ToString('N'))
$fixture = @'
param([switch]$Nested, [switch]$Intermediate)
$ErrorActionPreference = 'Stop'
$order = Split-Path $PSScriptRoot -Leaf
$detached = $order -in 'Breakaway','LateBreakaway','Intermediate','Survivor' -or ($order -eq 'ReusedPid' -and $Nested)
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
    }
    if (($order -in 'Ignore','DuringKill','LateBreakaway' -and -not $Nested) -or ($order -eq 'Orphan' -and $Nested)) {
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
        if ($order -eq 'LateBreakaway') {
            if (-not $release.WaitOne(30000)) { throw 'The first snapshot did not finish.' }
            [void]$release.Reset()
        }
        if ($Intermediate) { [void]$ready.Set() }
        else { [DetachedWorker]::Start((Join-Path $PSHOME 'powershell.exe'), $PSCommandPath) }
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
    if ($order -in 'BeforeSignal','DuringKill' -or ($detached -and $Nested)) { [void]$release.WaitOne(90000) }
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

function Invoke-Suite([string]$Order) {
    $ResultsRoot = [IO.Directory]::CreateDirectory((Join-Path $root $Order)).FullName
    $path = Join-Path $ResultsRoot 'suite.ps1'
    [IO.File]::WriteAllText($path, $fixture)
    Assert-RooIndustriesValidationScript $path
    $testScripts = @(Get-Item -LiteralPath $path)
    $results = New-Object System.Collections.Generic.List[object]
    $invocation = [guid]::NewGuid().ToString('N')
    $outputReaderFailure = $false
    $steps = [Collections.Generic.List[string]]::new()
    $worker = @{}
    if ($Order -eq 'ReusedPid') {
        function Get-BaselineProcesses($Deadline, $Notes, $Operation, $Properties) {
            foreach ($row in (& $realProcesses $Deadline $Notes $Operation $Properties)) {
                if ($worker.process -and $row.ProcessId -eq $worker.process.Id -and $Properties -contains 'ParentProcessId') {
                    $steps.Add('reuse')
                    [pscustomobject]@{ ProcessId=$row.ProcessId; ParentProcessId=$process.Id; CreationDate=$row.CreationDate; ExecutablePath=$row.ExecutablePath }
                } else { $row }
            }
        }
    }
    function Add-BaselineDescendants($Tree, $Notes, $Deadline, $Job) {
        if (-not $steps.Contains('grace') -and $Order -ne 'LateBreakaway' -and -not $ready.WaitOne(30000)) {
            throw 'The fixture did not start.'
        }
        if ($Order -eq 'ReusedPid' -and $steps.Contains('grace') -and -not $worker.process) {
            if (-not $process.HasExited) { throw 'The original owner must exit before PID reuse.' }
            $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
            $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $path + '" -Nested'
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $worker.process = [Diagnostics.Process]::Start($start)
            if (-not $ready.WaitOne(5000)) { throw 'The unrelated child did not start.' }
        }
        & $realSnapshot $Tree $Notes $Deadline $Job
    }
    function Wait-BaselineGrace($Job, $Seconds, $Notes, $Tree) {
        if ($Seconds -ne 30) { throw 'Unexpected default grace period.' }
        if ($Order -eq 'LateBreakaway') {
            [void]$release.Set()
            if (-not $ready.WaitOne(30000)) { throw 'The late child did not start.' }
        }
        if ($Order -in 'Intermediate','ReusedPid') { [void]$ready.Reset() }
        if ($Order -eq 'BeforeSignal') {
            [void]$release.Set()
            if (-not $Job.TryFinish(5000)) { throw 'The fixture did not exit before the signal.' }
        }
        $steps.Add('grace')
        $graceClock.Restart()
        if ($Order -ne 'Ignore') { return & $realGrace $Job 3 $Notes $Tree }
        $encoding = [Console]::InputEncoding
        try {
            [Console]::InputEncoding = [Text.Encoding]::UTF8
            & $realGrace $Job 3 $Notes $Tree
        } finally { [Console]::InputEncoding = $encoding }
    }
    function Stop-BaselineSurvivors($Tree, $Notes, $Deadline) {
        if ($Order -eq 'DuringKill') {
            [void]$release.Set()
            if ($job.WaitForExit(5000)) { $steps.Add('exit') }
        }
        if ($detached -or $Order -eq 'Orphan') {
            if (-not $ready.WaitOne(5000)) { throw 'The child did not start.' }
            if (-not $worker.process) {
                $identity = Read-RooIndustriesLimitedMarker (Join-Path $ResultsRoot 'nested.marker')
                $worker.process = Get-RooIndustriesLimitedTarget $identity
            }
            if (-not $worker.process) { throw 'The child exited before the sweep.' }
            $worker.path = $worker.process.MainModule.FileName
            if ($process.HasExited -eq ($Order -eq 'LateBreakaway')) { throw 'The owner exited in the wrong order.' }
            if ($worker.process.HasExited) { throw 'The child must be alive before the sweep.' }
            if (-not $reportOnly -and $graceClock.ElapsedMilliseconds -lt 3000) { throw 'The sweep started before grace expired.' }
            if ($Order -eq 'Survivor') {
                $Deadline.milliseconds = 0
                return 0
            }
        }
        & $realStop $Tree $Notes $Deadline
    }
    $graceClock = [Diagnostics.Stopwatch]::new()
    try {
        try { . $runSuite }
        catch {
            if ($job) { $job.Dispose() }
            throw
        }
        . $summarize
        $forced = $Order -in 'Ignore','DuringKill','LateBreakaway','Orphan'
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
            if ($worker.process.HasExited -or $stopCount -ne 0 -or -not $survivor.creationDate -or $survivor.path -ne $worker.process.MainModule.FileName -or
                $err -notcontains "Surviving PID $($worker.process.Id) - $($survivor.path)") {
                throw "The survivor report must include the detached child's identity and path: $testNotes"
            }
        }
        if ($summary.outputReaderFailure -or $out -notcontains 'before timeout: host' -or
            $out -notcontains 'before timeout: output' -or $err -notcontains 'before timeout: error') {
            throw "$Order lost output: $out $err"
        }
        $roles = if ($detached -or $Order -in 'DuringGrace','Separate','Orphan') { 'top','nested' } else { 'top' }
        if ($Order -in 'Intermediate','Orphan') { $roles += 'intermediate' }
        foreach ($role in $roles) {
            $folder = Join-Path $ResultsRoot $role
            $expected = $Order -notin 'Ignore','LateBreakaway' -and -not ($worker.process -and $role -eq 'nested')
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
    $reportOnly = $Order -in 'Intermediate','ReusedPid','Survivor'
    $detached = $reportOnly -or $Order -in 'Breakaway','LateBreakaway'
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
    foreach ($case in 'BeforeSignal','DuringGrace','Ignore','DuringKill','Separate','Orphan','Breakaway','LateBreakaway','Intermediate','ReusedPid','Survivor') { Invoke-Order $case }
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
