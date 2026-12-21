param(
    [string[]]$TestName = @(),
    [string]$ResultsRoot = '',
    [switch]$BuildFrontend,
    [switch]$ParseOnly,
    [string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE,
    [ValidateRange(1, 86400)][int]$TestTimeoutSeconds = 900,
    [string[]]$ExcludeTestName = @(),
    [ValidateRange(1, 64)][int]$ShardCount = 1,
    [ValidateRange(0, 63)][int]$ShardIndex = 0,
    [ValidateRange(1, 64)][int]$ScenarioShardCount = 1,
    [ValidateRange(0, 63)][int]$ScenarioShardIndex = 0
)
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repoRoot 'backend\scripts\ProcessProfile.Common.ps1')
. (Join-Path $repoRoot 'backend\scripts\Validation.Common.Process.ps1')
if ([string]::IsNullOrWhiteSpace($ResultsRoot)) { $ResultsRoot = Join-Path $repoRoot ('artifacts\validation\' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')) }
New-Item -ItemType Directory -Path $ResultsRoot -Force | Out-Null
$ResultsRoot = (Resolve-Path -LiteralPath $ResultsRoot).ProviderPath
$invocation = [Guid]::NewGuid().ToString('N')
function Get-ValidationTempPaths {
    $paths = @()
    $helperTemp = [IO.Path]::Combine((Get-RooIndustriesProgramData), 'RooIndustriesOptimizationSuite', 'temp')
    $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    foreach ($root in @([IO.Path]::GetTempPath()) + @($helperTemp | Where-Object { $elevated -and [IO.Directory]::Exists($_) })) {
        foreach ($pattern in @('roo-industries-*','RooIndustriesBackend*','RooIndustriesNvidia*','RooIndustriesStutter*')) {
            $paths += @(Get-ChildItem -LiteralPath $root -Filter $pattern -Force -ErrorAction Stop | Select-Object -ExpandProperty FullName)
        }
    }
    return @($paths | Sort-Object -Unique)
}
function New-BaselineDeadline([int]$Seconds) {
    return @{ clock=[Diagnostics.Stopwatch]::StartNew(); milliseconds=$Seconds * 1000 }
}
function Get-BaselineRemainingMilliseconds($Deadline) {
    return [int][math]::Max(0L, $Deadline.milliseconds - $Deadline.clock.ElapsedMilliseconds)
}
function Get-BaselineProcesses($Deadline, $Notes, $Operation, [string[]]$Properties) {
    $seconds = [math]::Floor((Get-BaselineRemainingMilliseconds $Deadline) / 1000)
    if ($seconds -eq 0) {
        $Notes.Add("Skipped $Operation because its deadline expired.")
        return
    }
    Get-CimInstance Win32_Process -Property $Properties -OperationTimeoutSec $seconds
}
function Add-BaselineDescendants($Tree, $Notes, $Deadline, $Job) {
    try {
        $observed = [datetime]::UtcNow
        $snapshot = Get-BaselineProcesses $Deadline $Notes 'process tree snapshot' ProcessId,ParentProcessId,CreationDate,ExecutablePath
        Update-BaselineTree $Tree $Notes $snapshot $Job $observed
    } catch { $Notes.Add('Process tree snapshot failed: ' + $_.Exception.Message) }
}
function Update-BaselineTree($Tree, $Notes, $Snapshot, $Job, [datetime]$Observed) {
    if (-not $Snapshot) { return }
    $live = @{}
    $children = @{}
    foreach ($row in $Snapshot) {
        $id = [int]$row.ProcessId
        $parent = [int]$row.ParentProcessId
        $live[$id] = if ($row.CreationDate) {
            @{ created=$row.CreationDate.ToUniversalTime(); lastSeen=$Observed; path=$row.ExecutablePath; reportOnly=$false }
        }
        $children[$parent] += @($id)
    }
    if ($Job) {
        try { $members = $Job.GetProcessIds() }
        catch { $members = @(); $Notes.Add('Could not read the suite job members: ' + $_.Exception.Message) }
        foreach ($id in $members) {
            if (-not $live[$id]) { continue }
            try {
                $target = Open-BaselineProcess $id $live[$id]
                if (-not $target) { continue }
                $target.Dispose()
                $Tree[$id] = $live[$id]
            } catch { $Notes.Add("Could not verify job member PID $id - " + $_.Exception.Message) }
        }
    }
    $queue = New-Object System.Collections.Generic.Queue[int]
    foreach ($id in $Tree.Keys) {
        if ($live.ContainsKey($id)) {
            if ($live[$id].created -ne $Tree[$id].created) { continue }
            $Tree[$id].lastSeen = $Observed
            $Tree[$id].path = $live[$id].path
        }
        $queue.Enqueue($id)
    }
    while ($queue.Count) {
        $parent = $queue.Dequeue()
        foreach ($id in $children[$parent]) {
            if (-not $live[$id]) { $Notes.Add("Could not identify child PID $id without a creation time."); continue }
            if ($Tree.ContainsKey($id) -and $Tree[$id].created -eq $live[$id].created) { continue }
            if ($live[$id].created -lt $Tree[$parent].created) { continue }
            $Tree[$id] = $live[$id]
            $Tree[$id].reportOnly = -not $Job -or $Tree[$parent].reportOnly -or $live[$id].created -gt $Tree[$parent].lastSeen
            $queue.Enqueue($id)
        }
    }
}
function Open-BaselineProcess([int]$Id, $Member) {
    if ($Member.reportOnly) { return }
    try { $target = [Diagnostics.Process]::GetProcessById($Id) }
    catch [ArgumentException] { return }
    $matched = $false
    try {
        $null = $target.Handle
        $started = $target.StartTime.ToUniversalTime()
        $matched = $started.AddTicks(-($started.Ticks % 10)) -eq $Member.created -and -not $target.HasExited
        if ($matched) { return $target }
    } finally { if (-not $matched) { $target.Dispose() } }
}
function Wait-BaselineGrace($Job, [int]$Seconds, $Notes, $Tree) {
    try { $Job.InterruptConsoles((Join-Path $repoRoot 'tools\validation\Shared\InterruptConsoles.ps1')) }
    catch { $Notes.Add('Could not interrupt every suite console: ' + $_.Exception.Message) }
    $deadline = New-BaselineDeadline $Seconds
    try { return $Job.TryFinish((Get-BaselineRemainingMilliseconds $deadline)) -or -not $Job.Running }
    finally {
        Add-BaselineDescendants $Tree $Notes $deadline $Job
        foreach ($id in $Tree.Keys) {
            if ((Get-BaselineRemainingMilliseconds $deadline) -eq 0) { break }
            try {
                $target = Open-BaselineProcess $id $Tree[$id]
                if (-not $target) { continue }
                try { [void]$target.WaitForExit((Get-BaselineRemainingMilliseconds $deadline)) } finally { $target.Dispose() }
            } catch { $Notes.Add("Could not wait for PID $id during grace: " + $_.Exception.Message) }
        }
    }
}
function Format-BaselineProcess([int]$Id, $Path) {
    if (-not $Path) { $Path = 'Windows withheld the executable path.' }
    return "PID $Id - $Path"
}
function Stop-BaselineSurvivors($Tree, $Notes, $Deadline) {
    $pending = [Collections.Generic.List[Diagnostics.Process]]::new()
    foreach ($id in $Tree.Keys) {
        $target = $null
        try {
            $target = Open-BaselineProcess $id $Tree[$id]
            if (-not $target) { continue }
            $target.Kill()
            $pending.Add($target)
        } catch {
            if ($target) { $target.Dispose() }
            $Notes.Add("Could not stop PID $id - " + $_.Exception.Message)
        }
    }
    $stopped = 0
    foreach ($target in $pending) {
        try {
            if ($target.WaitForExit((Get-BaselineRemainingMilliseconds $Deadline))) {
                $stopped++
                $Notes.Add('Stopped ' + (Format-BaselineProcess $target.Id $Tree[$target.Id].path))
            }
            else { $Notes.Add("PID $($target.Id) did not exit before the sweep deadline.") }
        }
        catch { $Notes.Add("Could not confirm exit of PID $($target.Id) - " + $_.Exception.Message) }
        finally { $target.Dispose() }
    }
    return $stopped
}
function Get-BaselineSurvivors($Tree, $Notes, $Deadline) {
    try {
        $observed = [datetime]::UtcNow
        $snapshot = Get-BaselineProcesses $Deadline $Notes 'survivor check' ProcessId,ParentProcessId,CreationDate,ExecutablePath
        Update-BaselineTree $Tree $Notes $snapshot $null $observed
        foreach ($candidate in $snapshot) {
            $id = [int]$candidate.ProcessId
            if (-not $Tree.ContainsKey($id)) { continue }
            if (-not $candidate.CreationDate) { $Notes.Add("Could not verify cleanup for PID $id without a creation time.") }
            elseif ($candidate.CreationDate.ToUniversalTime() -eq $Tree[$id].created) {
                $path = $candidate.ExecutablePath
                $Notes.Add('Surviving ' + (Format-BaselineProcess $id $path))
                [pscustomobject]@{ processId=$id; creationDate=$Tree[$id].created.ToString('o'); path=$path }
            }
        }
    } catch { $Notes.Add('Process tree cleanup could not be verified: ' + $_.Exception.Message) }
}
$baselineProcess = [Diagnostics.Process]::GetCurrentProcess()
$baselineProcess.PriorityClass = [Diagnostics.ProcessPriorityClass]::Normal
Set-RooIndustriesProcessIoPriority $baselineProcess 'Normal'
$baselineProcess.Dispose()
$tempBefore = @(Get-ValidationTempPaths)
$results = New-Object System.Collections.Generic.List[object]
$outputReaderFailure = $false
$suiteTimeoutSeconds = @{ 'Test-GovernorScenarios.ps1' = 2700; 'Test-ConstrainedLanguageUi.ps1' = 1200 }
if ($ShardIndex -ge $ShardCount) { throw 'ShardIndex must be lower than ShardCount.' }
if ($ScenarioShardIndex -ge $ScenarioShardCount) { throw 'ScenarioShardIndex must be lower than ScenarioShardCount.' }
$allTestScripts = @(Get-ChildItem (Join-Path $repoRoot 'backend\scripts') -Filter 'Test-*.ps1' -File | Sort-Object Name)
$TestName = @($TestName -split ',' | Where-Object { $_ })
$ExcludeTestName = @($ExcludeTestName -split ',' | Where-Object { $_ })
$unknown = @(@($TestName) + @($ExcludeTestName) | Where-Object { $_ -notin $allTestScripts.Name })
if ($unknown.Count -gt 0) { throw ('Unknown tests: ' + ($unknown -join ', ')) }
$testScripts = @($allTestScripts | Where-Object { ($TestName.Count -eq 0 -or $_.Name -in $TestName) -and $_.Name -notin $ExcludeTestName })
$shardPlan = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'baseline-shards.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$plannedSeconds = @{}
foreach ($test in $testScripts) {
    $listed = $shardPlan.testSeconds.PSObject.Properties[$test.Name]
    $plannedSeconds[$test.Name] = [int]$(if ($listed) { $listed.Value } else { $shardPlan.unlistedTestSeconds })
}
$plannedNames = [string[]]@($testScripts | ForEach-Object { $_.Name })
$longestFirst = [Comparison[string]]{
    param($left, $right)
    $order = $plannedSeconds[$right].CompareTo($plannedSeconds[$left])
    if ($order -ne 0) { $order } else { [string]::CompareOrdinal($left, $right) }
}
[Array]::Sort($plannedNames, $longestFirst)
$shardLoads = New-Object 'int[]' $ShardCount
$shardLoads[0] = [int]$shardPlan.buildFrontendSeconds
$plannedShard = @{}
foreach ($name in $plannedNames) {
    $target = 0
    for ($index = 1; $index -lt $ShardCount; $index++) {
        if ($shardLoads[$index] -lt $shardLoads[$target]) { $target = $index }
    }
    $shardLoads[$target] += $plannedSeconds[$name]
    $plannedShard[$name] = $target
}
$testScripts = @($testScripts | Where-Object { $plannedShard[$_.Name] -eq $ShardIndex })
if ($testScripts.Count -eq 0) { throw 'No backend suites match the selection.' }
$parseErrors = @()
$parsedFiles = 0
foreach ($file in @((Get-ChildItem (Join-Path $repoRoot 'backend') -Filter '*.ps1' -Recurse -File),(Get-ChildItem (Join-Path $repoRoot 'tools') -Filter '*.ps1' -Recurse -File),(Get-Item (Join-Path $repoRoot 'LeanClientOptimizer.ps1'))) | ForEach-Object { $_ }) {
    $parsedFiles++
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    $parseErrors += @($errors)
}
if ($parseErrors.Count -gt 0) { $parseErrors | Format-List; throw 'PowerShell parser validation failed.' }
if ($ParseOnly) { 'PowerShell parser validation passed for ' + $parsedFiles + ' files.'; return }
[DateTimeOffset]$jobDeadline = if ($env:ROO_INDUSTRIES_JOB_DEADLINE) { $env:ROO_INDUSTRIES_JOB_DEADLINE } elseif ($env:GITHUB_ACTIONS) { throw 'The workflow did not record the job deadline, so the runner could not fit the suites inside the job timeout.' } else { [DateTimeOffset]::UtcNow.AddDays(1) }
$hostDotNet = if ($DotNetPath) { $DotNetPath } else { (Get-Command dotnet.exe -ErrorAction Stop).Source }
& $hostDotNet publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o (Join-Path $repoRoot 'backend\bin\optimizer') -p:UseSharedCompilation=false
if ($LASTEXITCODE -ne 0) { throw 'The optimizer host build failed.' }
$finish = New-BaselineDeadline ([int][math]::Floor(($jobDeadline - [DateTimeOffset]::UtcNow).TotalSeconds) - 120 - $(if ($BuildFrontend) { [int]$shardPlan.buildFrontendSeconds } else { 0 }))
foreach ($test in $testScripts) {
    $log = Join-Path $ResultsRoot ($test.BaseName + '.stdout.log')
    $errorLog = Join-Path $ResultsRoot ($test.BaseName + '.stderr.log')
    $recordName = $test.BaseName + '.' + $invocation + '.deadline'
    $signalName = 'Local\RooIndustriesDeadline-' + $invocation + '-' + $test.BaseName
    $graceSeconds = if ($test.Name -eq 'Test-ProcessPolicyWorker.ps1') { 210 } else { 30 }
    $cleanupSeconds = 350 + $graceSeconds
    $timeoutSeconds = [int][math]::Min($(if ($suiteTimeoutSeconds.ContainsKey($test.Name)) { [math]::Max($suiteTimeoutSeconds[$test.Name], $TestTimeoutSeconds) } else { $TestTimeoutSeconds }), [math]::Floor((Get-BaselineRemainingMilliseconds $finish) / 1000) - $cleanupSeconds)
    if ($timeoutSeconds -le 0) {
        Write-Host "TIMEOUT $($test.Name) not started: the job times out before it, its cleanup ($($cleanupSeconds)s) and the summary could finish"
        $results.Add([pscustomobject]@{ test=$test.Name; exitCode=$null; missedDeadline=$false; timedOut=$true; recovered=$null; timeoutSeconds=0; leftoverProcesses=@(); seconds=0; stdout=$null; stderr=$null }) | Out-Null
        continue
    }
    $signal = [Threading.Semaphore]::new(0, [int]::MaxValue, $signalName)
    Write-Host "RUN $($test.Name)"
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = 'powershell.exe'
    $arguments = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$test.FullName)
    if ($ScenarioShardCount -gt 1 -and (Get-Command $test.FullName).Parameters.ContainsKey('ShardCount')) {
        $arguments += @('-ShardCount',[string]$ScenarioShardCount,'-ShardIndex',[string]$ScenarioShardIndex)
    }
    $start.Arguments = Join-RooIndustriesWindowsArguments $arguments
    $start.WorkingDirectory = $repoRoot
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_RECORDS'] = Join-Path $ResultsRoot $recordName
    $start.EnvironmentVariables['ROO_INDUSTRIES_DEADLINE_SIGNAL'] = $signalName
    $start.EnvironmentVariables['UseSharedCompilation'] = 'false'
    $start.EnvironmentVariables['MSBUILDDISABLENODEREUSE'] = '1'
    $start.EnvironmentVariables['ROO_INDUSTRIES_DOTNET_EXE'] = $hostDotNet
    $job = [RooIndustriesJobChild]::Start($start, $true)
    $process = $job.Process
    $testNotes = New-Object System.Collections.Generic.List[string]
    $timedOut = $false
    try { $timedOut = -not $job.TryFinish($timeoutSeconds * 1000) }
    catch {
        $timedOut = $true
        $outputReaderFailure = $true
        $testNotes.Add($_.Exception.Message)
    }
    $exitCode = $null
    $leftoverProcesses = @()
    $graceful = $false
    if ($timedOut) {
        $started = $process.StartTime.ToUniversalTime()
        $tree = @{}
        $tree[$process.Id] = @{ created=$started.AddTicks(-($started.Ticks % 10)); lastSeen=[datetime]::MinValue; reportOnly=$false }
        Add-BaselineDescendants $tree $testNotes (New-BaselineDeadline 30) $job
        try { $graceful = Wait-BaselineGrace $job $graceSeconds $testNotes $tree }
        catch {
            $outputReaderFailure = $true
            $testNotes.Add('The suite could not finish cleanly: ' + $_.Exception.Message)
        }
        $sweepDeadline = New-BaselineDeadline 30
        Add-BaselineDescendants $tree $testNotes $sweepDeadline $job
        $stopCount = Stop-BaselineSurvivors $tree $testNotes $sweepDeadline
    } else { $exitCode = $job.ExitCode }
    try { $job.Dispose() }
    catch {
        $outputReaderFailure = $true
        $testNotes.Add('The test process tree could not be closed: ' + $_.Exception.Message)
    }
    if ($timedOut) { $leftoverProcesses = @(Get-BaselineSurvivors $tree $testNotes (New-BaselineDeadline 30)) }
    $watch.Stop()
    $recovered = $null
    $recoveryOutput = ''
    $canRecover = $false
    if ($timedOut) { try { $canRecover = (Get-Command $test.FullName).Parameters.ContainsKey('Recover') } catch { $recovered = $false; $testNotes.Add('The recovery after the timeout could not be started: ' + $_.Exception.Message) } }
    if ($canRecover) {
        $recovered = $false
        try {
            $recoverStart = [Diagnostics.ProcessStartInfo]::new('powershell.exe', (Join-RooIndustriesWindowsArguments ($arguments + '-Recover')))
            $recoverStart.WorkingDirectory = $repoRoot
            $recoverStart.UseShellExecute = $false
            $recoverStart.CreateNoWindow = $true
            $recoverStart.RedirectStandardOutput = $true
            $recoverStart.RedirectStandardError = $true
            $recoverStart.EnvironmentVariables['ROO_INDUSTRIES_DOTNET_EXE'] = $hostDotNet
            foreach ($name in 'ROO_INDUSTRIES_DEADLINE_RECORDS','ROO_INDUSTRIES_DEADLINE_SIGNAL') { $recoverStart.EnvironmentVariables.Remove($name) }
            $recovery = [RooIndustriesJobChild]::Start($recoverStart, $true)
            try {
                $recovered = $recovery.TryFinish([math]::Min(300000, (Get-BaselineRemainingMilliseconds $finish))) -and $recovery.HasExited -and $recovery.ExitCode -eq 0
                $recoveryOutput = $recovery.Output
                $recoveryText = ($recoveryOutput + ' ' + $recovery.Error).Trim()
            } finally {
                try { $recovery.Dispose() } finally { $recovery.Release() }
            }
            $testNotes.Add('The recovery after the timeout ' + $(if ($recovered) { 'finished' } else { 'failed' }) + ': ' + $recoveryText)
        } catch { $recovered = $false; $testNotes.Add('The recovery after the timeout failed: ' + $_.Exception.Message) }
    }
    $fired = $true
    try { $fired = $signal.WaitOne(0) }
    catch { $testNotes.Add('The deadline signal could not be read: ' + $_.Exception.Message) }
    $signal.Dispose()
    $output = ''
    try {
        $output = $job.get_Output()
        [IO.File]::WriteAllText($log, $output)
    }
    catch {
        $outputReaderFailure = $true
        $testNotes.Add('The stdout log could not be written: ' + $_.Exception.Message)
    }
    $errorOutput = ''
    try { $errorOutput = $job.get_Error() }
    catch {
        $outputReaderFailure = $true
        $testNotes.Add('The stderr text could not be read: ' + $_.Exception.Message)
    }
    if ($testNotes.Count) { $errorOutput += [Environment]::NewLine + ($testNotes.ToArray() -join [Environment]::NewLine) }
    try { [IO.File]::WriteAllText($errorLog, $errorOutput) }
    catch {
        $outputReaderFailure = $true
        Write-Host "The stderr log could not be written for $($test.Name): $($_.Exception.Message)"
    }
    $job.Release()
    $report = Get-RooIndustriesDeadlineReport $ResultsRoot $recordName $signalName $errorOutput
    $shown = $report.shown
    foreach ($problem in $report.problems) {
        $outputReaderFailure = $true
        Write-Host "The deadline records for $($test.Name) could not be read: $($problem -replace '[\r\n]+', ' ')"
    }
    if ($fired -and $shown.Count -eq 0) { $shown.Add('A deadline fired, but no record of it was written.') }
    $missedDeadline = $fired -or $shown.Count -ne 0
    if ($timedOut) {
        $ending = if ($graceful) { 'job emptied within grace' } else { 'job did not finish within grace' }
        Write-Host "TIMEOUT $($test.Name) ($($timeoutSeconds)s) $ending, forced stops: $stopCount$(if ($null -ne $recovered) { ', recovery: ' + $(if ($recovered) { 'finished' } else { 'failed' }) })"
        foreach ($note in $testNotes) {
            if ($note -match '^(Stopped|Surviving) PID ') { Write-Host $note }
        }
    }
    else { Write-Host "EXIT $($test.Name) $exitCode ($([math]::Round($watch.Elapsed.TotalSeconds,1))s)" }
    $echoed = New-Object System.Collections.Generic.List[string]
    foreach ($text in $output, $recoveryOutput) {
        $failing = $false
        foreach ($line in $text -split '\r?\n') {
            if ($line -cmatch '^(PASS|FAIL|SKIP)\b') { $failing = $Matches[1] -ceq 'FAIL' }
            if ($failing -and $line) { $echoed.Add($line) }
        }
    }
    if ($missedDeadline) {
        $echoed.Add("DEADLINE $($test.Name) missed a child deadline:")
        $echoed.AddRange($shown)
    }
    if ($echoed.Count) {
        $resume = [Guid]::NewGuid().ToString('N')
        Write-Host "::stop-commands::$resume"
        try { foreach ($line in $echoed) { Write-Host $line } }
        finally { Write-Host "::$resume::" }
    }
    $results.Add([pscustomobject]@{ test=$test.Name; exitCode=$exitCode; missedDeadline=$missedDeadline; timedOut=$timedOut; recovered=$recovered; timeoutSeconds=$timeoutSeconds; leftoverProcesses=@($leftoverProcesses); seconds=[math]::Round($watch.Elapsed.TotalSeconds,2); stdout=$log; stderr=$errorLog }) | Out-Null
}
$buildExit = $null
if ($BuildFrontend) {
    & (Join-Path $PSScriptRoot 'Build-Frontend.ps1') -Configuration Release -DotNetPath $DotNetPath
    $buildExit = $LASTEXITCODE
    if ($buildExit -eq 0) {
        . (Join-Path $PSScriptRoot 'Release.Checks.ps1')
        $appProject = Join-Path $repoRoot 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
        $helper = Join-Path $repoRoot 'backend\bin\optimizer'
        try {
            $frontendDotNet = if ($DotNetPath) { $DotNetPath } else { (Get-Command dotnet.exe -ErrorAction Stop).Source }
            $appAssembly = (& $frontendDotNet msbuild $appProject -getProperty:TargetPath -p:Configuration=Release -p:Platform=x64 | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or -not $appAssembly -or -not (Test-Path -LiteralPath $appAssembly)) { throw 'The release app assembly was not found.' }
            Assert-ReleaseAssembliesWithoutTestHooks @($appAssembly, (Join-Path (Split-Path $appAssembly -Parent) 'Optimizer.Core.dll'), (Join-Path $helper 'Optimizer.Host.dll'), (Join-Path $helper 'Optimizer.Core.dll'))
            Write-Host 'PASS The release app and helper assemblies carry no test hooks'
        } catch { Write-Host ('FAIL ' + $_.Exception.Message); $buildExit = 1 }
    }
}
$stateRoot = Join-Path $repoRoot 'backend\state'
$stateEntries = if (Test-Path $stateRoot) { @(Get-ChildItem $stateRoot -Force -Recurse).Count } else { 0 }
$newTempArtifacts = @(Get-ValidationTempPaths | Where-Object { $_ -notin $tempBefore })
$summary = [pscustomobject]@{ newTempArtifacts = $newTempArtifacts; machine=$env:COMPUTERNAME; completedAtUtc=(Get-Date).ToUniversalTime().ToString('o'); testTimeoutSeconds=$TestTimeoutSeconds; shardIndex=$ShardIndex; shardCount=$ShardCount; scenarioShardIndex=$ScenarioShardIndex; scenarioShardCount=$ScenarioShardCount; outputReaderFailure=$outputReaderFailure; tests=@($results.ToArray()); failedCount=@($results.ToArray() | Where-Object {$_.exitCode -ne 0 -or $_.timedOut -or $_.missedDeadline}).Count; buildExitCode=$buildExit; stateEntries=$stateEntries }
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $ResultsRoot 'summary.json') -Encoding UTF8
Write-Host "Summary: $ResultsRoot\summary.json"
if ($summary.failedCount -gt 0 -or @($results.ToArray() | Where-Object { $_.leftoverProcesses.Count -gt 0 }).Count -gt 0 -or $outputReaderFailure -or $newTempArtifacts.Count -ne 0 -or $stateEntries -ne 0 -or ($BuildFrontend -and $buildExit -ne 0)) { exit 1 }
