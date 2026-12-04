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
    [ValidateRange(0, 63)][int]$ScenarioShardIndex = 0,
    [string]$VmCacheRoot = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\validation\SandboxVm\SandboxVm.Common.ps1')
if ([Environment]::OSVersion.Platform -eq 'Win32NT' -and -not (Test-ThrowawayWindows)) {
    $quote = { "'" + ([string]$args[0]).Replace("'", "''") + "'" }
    $forward = @(foreach ($parameter in $PSBoundParameters.GetEnumerator()) {
        if ($parameter.Key -in 'ResultsRoot', 'DotNetPath', 'VmCacheRoot') { continue }
        $value = $parameter.Value
        '-' + $parameter.Key + ':' + $(if ($value -is [Management.Automation.SwitchParameter]) { '$' + [bool]$value } elseif ($value -is [array]) { '@(' + (@($value | ForEach-Object { & $quote $_ }) -join ',') + ')' } else { & $quote $value })
    })
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    if ([string]::IsNullOrWhiteSpace($ResultsRoot)) { $ResultsRoot = Join-Path $repo ('artifacts\validation\' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')) }
    $ResultsRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultsRoot)
    foreach ($destination in $ResultsRoot, (Join-Path $repo 'artifacts')) { Assert-NoLinkAbove $destination }
    if ($DotNetPath) {
        $sdk = (Get-Command -Name $DotNetPath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        $base = & (Join-Path $PSScriptRoot '..\validation\SandboxVm\New-ValidationBaseVhd.ps1') -CacheRoot $VmCacheRoot | Select-Object -Last 1
        $carried = @((Get-Content -LiteralPath (Join-Path $base 'dotnet.json') -Raw | ConvertFrom-Json).PSObject.Properties)
        $match = @($carried | Where-Object { $sdk -and $sdk.StartsWith($_.Name + '\', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object { $_.Name.Length } -Descending)
        if (-not $match.Count) { throw ("-DotNetPath names a .NET SDK the validation image does not carry, so no VM was started: $DotNetPath. The image carries: " + (($carried | ForEach-Object Name) -join ', ')) }
        $forward += '-DotNetPath:' + (& $quote ($match[0].Value + $sdk.Substring($match[0].Name.Length)))
    }
    New-Item -ItemType Directory -Path $ResultsRoot -Force | Out-Null
    $id = 'vm-' + [Guid]::NewGuid().ToString('N')
    $out = Join-Path $ResultsRoot $id
    $run = @{ OutRoot = $out; Command = @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('$env:ROO_INDUSTRIES_RESULTS_ON_PC=' + (& $quote $ResultsRoot) + "; & 'tools\scripts\Test-Baseline.ps1' " + (($forward + "-ResultsRoot:'C:\repo\artifacts\$id'") -join ' ') + '; exit $LASTEXITCODE')) }
    if ($VmCacheRoot) { $run.CacheRoot = $VmCacheRoot }
    & (Join-Path $PSScriptRoot '..\validation\SandboxVm\Invoke-IsolatedValidation.ps1') @run
    $code = $LASTEXITCODE
    function Move-Results([string]$From, [string]$To) {
        Assert-NoLinkAbove $To
        $tree = Get-OwnedTree $From
        if ($tree.Links.Count) { throw ('Refusing a link in the results: ' + ($tree.Links -join '; ')) }
        $to = '\\?\' + $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($To).TrimEnd('\')
        if ($tree.Folders.Count) { [void][IO.Directory]::CreateDirectory($to) }
        foreach ($entry in @(@($tree.Folders | Select-Object -Skip 1 | ForEach-Object { , @($_, [IO.FileAttributes]::Directory) }) + @($tree.Files | ForEach-Object { , @($_, [IO.FileAttributes]0) }))) {
            $target = $to + $entry[0].Substring($tree.Root.Length)
            $attributes = if ([IO.File]::Exists($target) -or [IO.Directory]::Exists($target)) { [IO.File]::GetAttributes($target) }
            if ($null -ne $attributes -and (($attributes -band [IO.FileAttributes]::Directory) -ne $entry[1] -or (Test-Link $target $attributes))) { throw "Refusing to put results onto a link, or a file where a folder is or the other way round: $target" }
            if ($entry[1] -eq [IO.FileAttributes]::Directory) { [void][IO.Directory]::CreateDirectory($target) } else { if ([IO.File]::Exists($target)) { [IO.File]::Delete($target) }; [IO.File]::Move($entry[0], $target) }
        }
        Remove-OwnedTree $From
    }
    Move-Results (Join-Path $out $id) $ResultsRoot
    Move-Results $out (Join-Path $repo 'artifacts')
    exit $code
}
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repoRoot 'backend\scripts\ProcessProfile.Common.ps1')
if ([string]::IsNullOrWhiteSpace($ResultsRoot)) { $ResultsRoot = Join-Path $repoRoot ('artifacts\validation\' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')) }
$shown = if ($env:ROO_INDUSTRIES_RESULTS_ON_PC) { $env:ROO_INDUSTRIES_RESULTS_ON_PC.TrimEnd('\') } else { $ResultsRoot.TrimEnd('\') }
New-Item -ItemType Directory -Path $ResultsRoot -Force | Out-Null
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
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    [void]$process.Start()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $timeoutSeconds = if ($suiteTimeoutSeconds.ContainsKey($test.Name)) { [math]::Max($suiteTimeoutSeconds[$test.Name], $TestTimeoutSeconds) } else { $TestTimeoutSeconds }
    $timedOut = -not $process.WaitForExit($timeoutSeconds * 1000)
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
    } else { $exitCode = $process.ExitCode }
    try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), 60000) }
    catch { $testNotes.Add('Output reader wait failed: ' + $_.Exception.Message) }
    $readers = @($stdout, $stderr)
    $output = @('', '')
    for ($index = 0; $index -lt $readers.Count; $index++) {
        if ($readers[$index].Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion) { $output[$index] = $readers[$index].GetAwaiter().GetResult() }
        else {
            $outputReaderFailure = $true
            if ($readers[$index].IsFaulted -or $readers[$index].IsCanceled) { $output[$index] = '[output unavailable: reader failed]' }
            else { $output[$index] = '[output unavailable: reader did not finish]' }
        }
    }
    [IO.File]::WriteAllText($log, [string]$output[0])
    $errorOutput = [string]$output[1]
    if ($testNotes.Count) { $errorOutput += [Environment]::NewLine + ($testNotes.ToArray() -join [Environment]::NewLine) }
    [IO.File]::WriteAllText($errorLog, $errorOutput)
    $process.Dispose()
    $watch.Stop()
    $results.Add([pscustomobject]@{ test=$test.Name; exitCode=$exitCode; timedOut=$timedOut; timeoutSeconds=$timeoutSeconds; leftoverProcesses=@($leftoverProcesses); seconds=[math]::Round($watch.Elapsed.TotalSeconds,2); stdout=$shown + '\' + (Split-Path -Leaf $log); stderr=$shown + '\' + (Split-Path -Leaf $errorLog) }) | Out-Null
    if ($timedOut) { Write-Host "TIMEOUT $($test.Name) ($($timeoutSeconds)s)" }
    else { Write-Host "EXIT $($test.Name) $exitCode ($([math]::Round($watch.Elapsed.TotalSeconds,1))s)" }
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
$summary = [pscustomobject]@{ newTempArtifacts = $newTempArtifacts; machine=$env:COMPUTERNAME; completedAtUtc=(Get-Date).ToUniversalTime().ToString('o'); testTimeoutSeconds=$TestTimeoutSeconds; shardIndex=$ShardIndex; shardCount=$ShardCount; scenarioShardIndex=$ScenarioShardIndex; scenarioShardCount=$ScenarioShardCount; outputReaderFailure=$outputReaderFailure; tests=@($results.ToArray()); failedCount=@($results.ToArray() | Where-Object {$_.exitCode -ne 0 -or $_.timedOut}).Count; buildExitCode=$buildExit; stateEntries=$stateEntries }
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $ResultsRoot 'summary.json') -Encoding UTF8
Write-Host "Summary: $shown\summary.json"
if ($summary.failedCount -gt 0 -or @($results.ToArray() | Where-Object { $_.leftoverProcesses.Count -gt 0 }).Count -gt 0 -or $outputReaderFailure -or $newTempArtifacts.Count -ne 0 -or $stateEntries -ne 0 -or ($BuildFrontend -and $buildExit -ne 0)) { exit 1 }
