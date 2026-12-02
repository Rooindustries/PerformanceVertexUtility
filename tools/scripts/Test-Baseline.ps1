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
    foreach ($pattern in @('roo-industries-*','RooIndustriesBackend*','RooIndustriesNvidia*','RooIndustriesStutter*')) {
        $paths += @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter $pattern -Force -ErrorAction Stop | Select-Object -ExpandProperty FullName)
    }
    return @($paths | Sort-Object -Unique)
}
$baselineProcess = [Diagnostics.Process]::GetCurrentProcess()
$baselineProcess.PriorityClass = [Diagnostics.ProcessPriorityClass]::Normal
Set-RooIndustriesProcessIoPriority $baselineProcess 'Normal'
$baselineProcess.Dispose()
$tempBefore = @(Get-ValidationTempPaths)
$results = New-Object System.Collections.Generic.List[object]
$outputReaderFailure = $false
$suiteTimeoutSeconds = @{ 'Test-GovernorScenarios.ps1' = 2700 }
if ($ShardIndex -ge $ShardCount) { throw 'ShardIndex must be lower than ShardCount.' }
if ($ScenarioShardIndex -ge $ScenarioShardCount) { throw 'ScenarioShardIndex must be lower than ScenarioShardCount.' }
$allTestScripts = @(Get-ChildItem (Join-Path $repoRoot 'backend\scripts') -Filter 'Test-*.ps1' -File | Sort-Object Name)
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
foreach ($test in $testScripts) {
    $log = Join-Path $ResultsRoot ($test.BaseName + '.stdout.log')
    $errorLog = Join-Path $ResultsRoot ($test.BaseName + '.stderr.log')
    $recordName = $test.BaseName + '.' + $invocation + '.deadline'
    $signalName = 'Local\RooIndustriesDeadline-' + $invocation + '-' + $test.BaseName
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
    $job = [RooIndustriesJobChild]::Start($start, $true)
    $process = $job.Process
    $timeoutSeconds = if ($suiteTimeoutSeconds.ContainsKey($test.Name)) { [math]::Max($suiteTimeoutSeconds[$test.Name], $TestTimeoutSeconds) } else { $TestTimeoutSeconds }
    $timedOut = -not $job.TryFinish($timeoutSeconds * 1000)
    $exitCode = $null
    $leftoverProcesses = @()
    $testNotes = New-Object System.Collections.Generic.List[string]
    if ($timedOut) {
        $tree = New-Object System.Collections.Generic.List[object]
        $snapshot = @()
        try {
            $snapshot = @(Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,CreationDate -OperationTimeoutSec 30 | ForEach-Object {
                [pscustomobject]@{ processId=[int]$_.ProcessId; parentProcessId=[int]$_.ParentProcessId; creationDate=$(if ($_.CreationDate) { $_.CreationDate.ToUniversalTime() } else { $null }) }
            })
        } catch { $testNotes.Add('Process tree snapshot failed: ' + $_.Exception.Message) }
        $rootProcess = @($snapshot | Where-Object { $_.processId -eq $process.Id })
        $queue = New-Object System.Collections.Generic.Queue[object]
        $seen = New-Object 'System.Collections.Generic.HashSet[int]'
        if ($rootProcess.Count) { $queue.Enqueue($rootProcess[0]) }
        else { $queue.Enqueue([pscustomobject]@{ processId=$process.Id; creationDate=$process.StartTime.ToUniversalTime() }) }
        while ($queue.Count) {
            $member = $queue.Dequeue()
            if (-not $seen.Add($member.processId)) { continue }
            $tree.Add($member)
            foreach ($child in @($snapshot | Where-Object { $_.parentProcessId -eq $member.processId })) {
                if ($child.creationDate -and $member.creationDate -and $child.creationDate -lt $member.creationDate) { continue }
                $queue.Enqueue($child)
            }
        }
        $killer = [Diagnostics.Process]::new()
        try {
            $killer.StartInfo = [Diagnostics.ProcessStartInfo]::new()
            $killer.StartInfo.FileName = 'taskkill.exe'
            $killer.StartInfo.Arguments = '/PID ' + $process.Id + ' /T /F'
            $killer.StartInfo.UseShellExecute = $false
            $killer.StartInfo.CreateNoWindow = $true
            [void]$killer.Start()
            if (-not $killer.WaitForExit(30000)) {
                $testNotes.Add('taskkill did not finish within 30 seconds.')
                $killer.Kill()
                if (-not $killer.WaitForExit(5000)) { $testNotes.Add('taskkill did not exit after forced termination.') }
            } elseif ($killer.ExitCode -ne 0) { $testNotes.Add('taskkill exit code: ' + $killer.ExitCode) }
        } catch { $testNotes.Add('Process tree termination failed: ' + $_.Exception.Message) }
        finally { $killer.Dispose() }
        [void]$process.WaitForExit(30000)
        try {
            $remaining = @(Get-CimInstance Win32_Process -Property ProcessId,CreationDate -OperationTimeoutSec 30)
            $leftoverProcesses = @(foreach ($member in $tree) {
                foreach ($candidate in @($remaining | Where-Object { [int]$_.ProcessId -eq $member.processId })) {
                    if (-not $member.creationDate -or -not $candidate.CreationDate) {
                        $testNotes.Add('Process creation date unavailable; cleanup could not be verified for PID ' + $member.processId)
                    } elseif ($candidate.CreationDate.ToUniversalTime() -eq $member.creationDate) {
                        [pscustomobject]@{ processId=$member.processId; creationDate=$member.creationDate.ToString('o') }
                    }
                }
            })
        } catch { $testNotes.Add('Process tree cleanup could not be verified: ' + $_.Exception.Message) }
    } else { $exitCode = $job.ExitCode }
    try { $job.Dispose() }
    catch {
        $outputReaderFailure = $true
        $testNotes.Add('The test process tree could not be closed: ' + $_.Exception.Message)
    }
    $watch.Stop()
    $fired = $true
    try { $fired = $signal.WaitOne(0) }
    catch { $testNotes.Add('The deadline signal could not be read: ' + $_.Exception.Message) }
    $signal.Dispose()
    try { [IO.File]::WriteAllText($log, $job.Output) }
    catch {
        $outputReaderFailure = $true
        $testNotes.Add('The stdout log could not be written: ' + $_.Exception.Message)
    }
    $errorOutput = ''
    try { $errorOutput = $job.Error }
    catch { $testNotes.Add('The stderr text could not be read: ' + $_.Exception.Message) }
    if ($testNotes.Count) { $errorOutput += [Environment]::NewLine + ($testNotes.ToArray() -join [Environment]::NewLine) }
    try { [IO.File]::WriteAllText($errorLog, $errorOutput) }
    catch {
        $outputReaderFailure = $true
        Write-Host "The stderr log could not be written for $($test.Name): $($_.Exception.Message)"
    }
    $shown = New-Object System.Collections.Generic.List[string]
    $records = @()
    try {
        $files = @(Get-ChildItem -LiteralPath $ResultsRoot -File | Where-Object { $_.Name.StartsWith($recordName + '.') })
        $records = @($files | ForEach-Object { $_.FullName.Substring(0, $_.FullName.Length - $_.Extension.Length) } | Sort-Object -Unique)
    } catch { $shown.Add('The deadline records could not be listed: ' + $_.Exception.Message) }
    foreach ($record in $records) {
        $textRecord = $record + '.txt'
        $rawRecord = $record + '.raw'
        $why = "Text record $textRecord is missing"
        try {
            if (Test-Path -LiteralPath $textRecord) {
                $bytes = [IO.File]::ReadAllBytes($textRecord)
                $text = [Text.Encoding]::UTF8.GetString($bytes)
                $marker = 'Record length ' + $signalName + ': '
                $trailer = $text.LastIndexOf($marker, [StringComparison]::Ordinal)
                $length = -1
                $ending = if ($trailer -ge 0) { $text.Substring($trailer + $marker.Length) } else { '' }
                if ($ending -match '^(\d+)\r?\n\z') { $length = [long]$Matches[1] }
                $body = if ($trailer -ge 0) { [Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $trailer)) } else { -2 }
                if ($length -eq $body) {
                    $shown.Add($text)
                    continue
                }
                $why = "Text record $textRecord is partial ($($bytes.Length) bytes)"
            }
        } catch { $why = "Text record $textRecord could not be read: $($_.Exception.Message)" }
        try {
            $bytes = [IO.File]::ReadAllBytes($rawRecord)
            $escaped = New-Object Text.StringBuilder
            foreach ($byte in $bytes) {
                if ($byte -eq 92) { [void]$escaped.Append('\\') }
                elseif ($byte -eq 10) { [void]$escaped.Append('\n') }
                elseif ($byte -eq 13) { [void]$escaped.Append('\r') }
                elseif ($byte -ge 32 -and $byte -lt 127) { [void]$escaped.Append([char]$byte) }
                else { [void]$escaped.Append(('\x{0:X2}' -f $byte)) }
            }
            $shown.Add("$why. Raw record $rawRecord ($($bytes.Length) bytes), escaped:" + [Environment]::NewLine + $escaped)
        } catch { $shown.Add("$why. Raw record $rawRecord could not be read: $($_.Exception.Message)") }
    }
    $opening = 'Deadline record start ' + $signalName
    $closing = 'Deadline record end ' + $signalName
    $from = $errorOutput.IndexOf($opening, [StringComparison]::Ordinal)
    while ($from -ge 0) {
        $to = $errorOutput.IndexOf($closing, $from, [StringComparison]::Ordinal)
        $stop = if ($to -ge 0) { $to + $closing.Length } else { $errorOutput.Length }
        $block = $errorOutput.Substring($from, $stop - $from)
        $shown.Add("From the test's stderr:" + [Environment]::NewLine + $block)
        $from = if ($to -ge 0) { $errorOutput.IndexOf($opening, $to, [StringComparison]::Ordinal) } else { -1 }
    }
    if ($fired -and $shown.Count -eq 0) { $shown.Add('A deadline fired, but no record of it was written.') }
    $missedDeadline = $fired -or $shown.Count -ne 0
    if ($timedOut) { Write-Host "TIMEOUT $($test.Name) ($($timeoutSeconds)s)" }
    else { Write-Host "EXIT $($test.Name) $exitCode ($([math]::Round($watch.Elapsed.TotalSeconds,1))s)" }
    if ($missedDeadline) {
        Write-Host "DEADLINE $($test.Name) missed a child deadline:"
        foreach ($item in $shown) { Write-Host $item }
    }
    $results.Add([pscustomobject]@{ test=$test.Name; exitCode=$exitCode; missedDeadline=$missedDeadline; timedOut=$timedOut; timeoutSeconds=$timeoutSeconds; leftoverProcesses=@($leftoverProcesses); seconds=[math]::Round($watch.Elapsed.TotalSeconds,2); stdout=$log; stderr=$errorLog }) | Out-Null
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
