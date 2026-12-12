$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ProcessProfile.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.Process.ps1')
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$runner = Get-Command (Join-Path $repoRoot 'tools\scripts\Test-Baseline.ps1')
$statements = $runner.ScriptBlock.Ast.EndBlock.Statements
$wait = $statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Wait-BaselineGrace' }
$loop = $statements | Where-Object { $_ -is [Management.Automation.Language.ForEachStatementAst] -and $_.Extent.Text.Contains('[RooIndustriesJobChild]::Start') }
$record = $statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$summary' }
. ([scriptblock]::Create($wait.Extent.Text))
$realGrace = (Get-Command Wait-BaselineGrace).ScriptBlock
$runSuite = [scriptblock]::Create($loop.Extent.Text)
$summarize = [scriptblock]::Create($record.Extent.Text)
$hostDotNet = $env:ROO_INDUSTRIES_DOTNET_EXE
$TestTimeoutSeconds = 1
$suiteTimeoutSeconds = @{}
$root = Join-Path (Get-RooIndustriesValidationTemp) ('roo-industries-timeout-' + [guid]::NewGuid().ToString('N'))
$fixture = @'
param([switch]$Nested)
$ErrorActionPreference = 'Stop'
$order = Split-Path $PSScriptRoot -Leaf
$name = 'Local\' + (Split-Path (Split-Path $PSScriptRoot -Parent) -Leaf) + '-' + $order
$ready = [Threading.EventWaitHandle]::OpenExisting($name + '-ready')
$release = [Threading.EventWaitHandle]::OpenExisting($name + '-release')
$role = if ($Nested) { 'nested' } else { 'top' }
$folder = Join-Path $PSScriptRoot $role
try {
    [IO.Directory]::CreateDirectory($folder) | Out-Null
    if (-not $Nested) {
        Write-Host 'before timeout: host'
        Write-Output 'before timeout: output'
        [Console]::Error.WriteLine('before timeout: error')
    }
    if ($order -in 'Ignore','DuringKill') {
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
    if ($order -eq 'DuringGrace' -and -not $Nested) {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -Nested
    } elseif ($order -eq 'Separate' -and -not $Nested) {
        $start = [Diagnostics.ProcessStartInfo]::new('powershell.exe')
        $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Nested'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $child = [Diagnostics.Process]::Start($start)
    } else { [void]$ready.Set() }
    if ($order -in 'BeforeSignal','DuringKill') { [void]$release.WaitOne(90000) }
    else { Start-Sleep -Seconds 90 }
} finally {
    [IO.Directory]::Delete($folder)
    [IO.File]::WriteAllText($folder + '.done', 'finally ran')
    if ($child) { $child.Dispose() }
    $release.Dispose()
    $ready.Dispose()
}
'@

function Invoke-Order([string]$Order) {
    $ResultsRoot = [IO.Directory]::CreateDirectory((Join-Path $root $Order)).FullName
    $path = Join-Path $ResultsRoot 'suite.ps1'
    [IO.File]::WriteAllText($path, $fixture)
    Assert-RooIndustriesValidationScript $path
    $testScripts = @(Get-Item -LiteralPath $path)
    $results = New-Object System.Collections.Generic.List[object]
    $invocation = [guid]::NewGuid().ToString('N')
    $outputReaderFailure = $false
    $name = 'Local\' + (Split-Path $root -Leaf) + '-' + $Order
    $ready = [Threading.EventWaitHandle]::new($false, 'ManualReset', $name + '-ready')
    $release = [Threading.EventWaitHandle]::new($false, 'ManualReset', $name + '-release')
    $received = [Threading.EventWaitHandle]::new($false, 'ManualReset', $name + '-received')
    $steps = [Collections.Generic.List[string]]::new()
    function Wait-BaselineGrace($Job, $Seconds, $Notes) {
        if ($Seconds -ne 30) { throw 'Unexpected default grace period.' }
        if (-not $ready.WaitOne(30000)) { throw 'The fixture did not start.' }
        if ($Order -eq 'BeforeSignal') {
            [void]$release.Set()
            if (-not $Job.TryFinish(5000)) { throw 'The fixture did not exit before the signal.' }
        }
        $steps.Add('grace')
        & $realGrace $Job 3 $Notes
    }
    function Get-CimInstance($ClassName, [string[]]$Property, [int]$OperationTimeoutSec) {
        CimCmdlets\Get-CimInstance @PSBoundParameters
        if ($steps.Contains('kill')) { return }
        $steps.Add('kill')
        if ($Order -eq 'DuringKill') {
            [void]$release.Set()
            if ($job.WaitForExit(5000)) { $steps.Add('exit') }
        }
    }
    try {
        . $runSuite
        . $summarize
        $forced = $Order -in 'Ignore','DuringKill'
        if (-not $steps.Contains('grace') -or $forced -ne $steps.Contains('kill') -or $forced -ne $received.WaitOne(0)) {
            throw "$Order took the wrong stop path: $steps $testNotes"
        }
        if ($Order -eq 'DuringKill' -and -not $steps.Contains('exit')) { throw 'The suite did not exit during the kill.' }
        if ($summary.failedCount -ne 1 -or -not $summary.tests[0].timedOut -or $watch.Elapsed.TotalSeconds -gt 60) { throw "$Order did not finish with a timeout." }
        $out = [IO.File]::ReadAllLines($summary.tests[0].stdout)
        $err = [IO.File]::ReadAllLines($summary.tests[0].stderr)
        if ($summary.outputReaderFailure -or $out -notcontains 'before timeout: host' -or
            $out -notcontains 'before timeout: output' -or $err -notcontains 'before timeout: error') {
            throw "$Order lost output: $out $err"
        }
        $roles = if ($Order -in 'DuringGrace','Separate') { 'top','nested' } else { 'top' }
        foreach ($role in $roles) {
            $folder = Join-Path $ResultsRoot $role
            $expected = $Order -ne 'Ignore'
            if ([IO.File]::Exists($folder + '.done') -ne $expected -or [IO.Directory]::Exists($folder) -eq $expected) { throw "$Order failed cleanup for $role." }
        }
        Write-Host "PASS $Order"
    } finally {
        $received.Dispose()
        $release.Dispose()
        $ready.Dispose()
    }
}

try {
    foreach ($case in 'BeforeSignal','DuringGrace','Ignore','DuringKill','Separate') { Invoke-Order $case }
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
