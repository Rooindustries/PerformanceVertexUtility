param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if (-not $DotNetPath) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
. (Join-Path $PSScriptRoot 'ResidentSessionHost.Common.ps1')
$failures = New-Object System.Collections.Generic.List[string]
$passes = New-Object System.Collections.Generic.List[string]

function Add-Pass {
    param([string]$Message)
    $passes.Add($Message) | Out-Null
    Write-Host "PASS $Message"
}

function Add-Failure {
    param([string]$Message)
    $failures.Add($Message) | Out-Null
    Write-Host "FAIL $Message"
}

function Test-RequiredFile {
    param([string]$RelativePath)
    $path = Join-Path $repoRoot $RelativePath
    if (Test-Path -LiteralPath $path) {
        Add-Pass "Required file exists: $RelativePath"
    } else {
        Add-Failure "Required file missing: $RelativePath"
    }
}

function Get-FrontendProcessIds {
    $names = @('RooIndustries.OptimizationSuite.App','RooIndustriesOptimizationSuite.App','RooIndustries.OptimizationSuite','RooIndustriesOptimizationSuite')
    $items = New-Object System.Collections.Generic.List[int]
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($names -contains [string]$proc.ProcessName -or [string]$proc.ProcessName -like 'RooIndustries.OptimizationSuite*') {
            $items.Add([int]$proc.Id) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Get-BackendScriptHostProcesses {
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($proc in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        $commandLine = [string]$proc.CommandLine
        if ([string]::IsNullOrWhiteSpace($commandLine)) { continue }
        if ([int]$proc.ProcessId -eq $PID) { continue }
        if ($commandLine -like '*LeanClientOptimizer*backend*scripts*' -or $commandLine -like '*PerformanceVertexUtility*backend*scripts*') {
            $items.Add([pscustomobject]@{
                processId = [int]$proc.ProcessId
                name = [string]$proc.Name
                commandLine = $commandLine
            }) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Test-BudgetEvaluation {
    param(
        [object]$Evaluation,
        [string]$Label
    )
    if ($null -eq $Evaluation) {
        Add-Failure "$Label did not include budget evaluation"
        return
    }
    if ($Evaluation.withinBudget -eq $true -and $Evaluation.idleCpuWithinBudget -eq $true -and $Evaluation.privateBytesWithinBudget -eq $true -and $Evaluation.stateEntryCountWithinBudget -eq $true -and $Evaluation.persistentUiRequirementWithinBudget -eq $true) {
        Add-Pass "$Label stayed within overall, idle CPU, memory, state, and no-UI budgets"
    } else {
        Add-Failure "$Label exceeded budget: overall=$($Evaluation.withinBudget), idleCpu=$($Evaluation.idleCpuWithinBudget), memory=$($Evaluation.privateBytesWithinBudget), state=$($Evaluation.stateEntryCountWithinBudget), noUi=$($Evaluation.persistentUiRequirementWithinBudget)"
    }
}

function Invoke-GovernorWorker {
    param([string]$Action)
    $worker = Join-Path $PSScriptRoot 'Invoke-ProcessPolicyWorker.ps1'
    $text = @(& $worker -Action $Action -PolicyRoot $policyRoot -DotNetPath $DotNetPath `
        -HostDirectory $hostDirectory -ConfirmApply) -join "`n"
    return $text | ConvertFrom-Json
}

function Remove-GovernorMarker {
    $markerKey = 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
    $markers = Get-Item -LiteralPath $markerKey -ErrorAction SilentlyContinue
    if (-not $markers) { return }
    $leaf = '*\' + (Split-Path $tempRoot -Leaf).ToUpperInvariant() + '\*'
    foreach ($name in @($markers.GetValueNames() | Where-Object { $_ -like $leaf })) {
        Remove-ItemProperty -LiteralPath $markers.PSPath -Name $name
    }
}

function Get-FixtureTaskName {
    $owner = Get-RooIndustriesOperationOwner
    $text = $owner.userSid + '|' + [IO.Path]::GetFullPath($policyRoot).ToUpperInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) } finally { $sha.Dispose() }
    $suffix = ([BitConverter]::ToString($digest)).Replace('-', '').Substring(0, 20)
    return 'RooIndustriesOptimizationSuite.ProcessRules.' + $suffix
}

function Start-Governor {
    $script:governorStarted = $true
    $sync = Invoke-GovernorWorker 'Sync'
    $reported = $sync.data.worker.state.host
    $script:governor = $null
    if ($reported) {
        $id = [int]$reported.processId
        $created = [string]$reported.creationTimeFileTimeUtc
        try { $script:governor = Open-RooIndustriesResidentGovernor $policyRoot $id $created } catch { Write-Host "Open: $_" }
    }
    $named = $sync.status -ne 'completed' -or [string]$sync.data.taskName -eq (Get-FixtureTaskName)
    $running = $sync.status -eq 'completed' -and $sync.data.registered -and $sync.data.worker.hostRunning -eq $true
    return [pscustomobject]@{ sync = $sync; started = ($running -and $named -and $null -ne $script:governor) }
}

function Assert-GovernorStarted {
    param([object]$Start, [string]$Label)
    if ($Start.started) {
        $id = $script:governor.ProcessId
        Add-Pass "Saving a rule started the resident governor $Label the way the app does: pid=$id"
    } else {
        $reason = @($Start.sync.errors | ForEach-Object { $_.message }) -join '; '
        Add-Failure "The resident governor did not start ${Label}: $reason"
    }
}

function Invoke-Footprint {
    param([string]$Root, [int]$ProcessId, [int]$Seconds, [string]$Created = '')
    $arguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PSScriptRoot 'Measure-RooIndustriesBackendFootprint.ps1'),
        '-PolicyRoot', $Root, '-ProcessId', [string]$ProcessId, '-SampleDurationSeconds', [string]$Seconds,
        '-CreationFileTime', $Created,
        '-PollIntervalMilliseconds', '1000', '-BudgetProfilePath', $budgetProfilePath
    )
    $arguments = Join-RooIndustriesWindowsArguments $arguments
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden `
        -RedirectStandardOutput $footprintOut -RedirectStandardError $footprintErr -Wait -PassThru
    $footprint = Get-Content -LiteralPath $footprintOut -Raw | ConvertFrom-Json
    $missing = @($footprintRequired | Where-Object { $footprint.PSObject.Properties.Name -notcontains $_ })
    if ($missing.Count -eq 0) {
        Add-Pass "A $($footprint.status) footprint result carries every field the contract requires"
    } else {
        Add-Failure "A $($footprint.status) footprint result is missing required fields: $($missing -join ', ')"
    }
    return [pscustomobject]@{ exitCode = $proc.ExitCode; result = $footprint }
}

function Measure-Governor {
    param([string]$Label)
    if ($null -eq $script:governor) { return 'refused' }
    $id = $script:governor.ProcessId
    $run = Invoke-Footprint $policyRoot $id $window ([string]$script:governor.CreationFileTime)
    $footprint = $run.result
    if ($run.exitCode -ne 0) {
        $errorText = if (Test-Path -LiteralPath $footprintErr) { Get-Content -LiteralPath $footprintErr -Raw } else { '' }
        Add-Failure "Footprint measurement host exited with code $($run.exitCode): $errorText"
    }
    $measured = $footprint.residentProcess
    $elapsed = $footprint.elapsedRuntimeSeconds
    $covered = $footprint.status -eq 'completed' -and $measured.processId -eq $id -and $elapsed -ge $window
    if ($footprint.actionId -eq 'backend.measureFootprint' -and $covered -and -not $script:governor.Exited) {
        $cpu = "$($measured.cpuTimeDeltaSeconds)s ($($measured.averageCpuPercent)%)"
        Add-Pass "$Label measured for ${elapsed}s: private $($measured.privateBytes), CPU $cpu"
    } else {
        $seen = "measured=$($measured.processId) governor=$id exited=$($script:governor.Exited) elapsed=$elapsed"
        Add-Failure "$Label was not measured for the whole window: $seen"
    }
    Test-BudgetEvaluation $footprint.budgetEvaluation $Label
    return 'measured'
}

function Assert-Measured {
    param([string]$Label)
    if ((Measure-Governor $Label) -eq 'refused') { Add-Failure "${Label}: there is no verified governor to measure" }
}

function Get-FixtureTask {
    $name = Get-FixtureTaskName
    return @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -eq $name })
}

function Remove-Governor {
    $removed = $null
    $problems = New-Object System.Collections.Generic.List[string]
    try { $removed = Invoke-GovernorWorker 'Remove' } catch { Write-Host "Removal: $($_.Exception.Message)" }
    try {
        if (@(Get-FixtureTask).Count -gt 0) {
            Unregister-ScheduledTask -TaskName (Get-FixtureTaskName) -Confirm:$false -ErrorAction Stop
        }
    } catch { $problems.Add("task: $($_.Exception.Message)") }
    try {
        foreach ($found in @(Get-RooIndustriesResidentGovernors $policyRoot -Terminate)) {
            try {
                if (-not $found.Terminate()) { $problems.Add("governor $($found.ProcessId) did not end") }
            } finally { $found.Dispose() }
        }
    } catch { $problems.Add("governors: $($_.Exception.Message)") }
    try {
        $tasksLeft = @(Get-FixtureTask).Count
        $left = @(Get-RooIndustriesResidentGovernors $policyRoot)
        foreach ($found in $left) { $found.Dispose() }
        if ($tasksLeft -gt 0 -or $left.Count -gt 0) { $problems.Add("still present: tasks=$tasksLeft governors=$($left.Count)") }
    } catch { $problems.Add("check: $($_.Exception.Message)") }
    $clean = $problems.Count -eq 0
    if ($clean) {
        $script:governorStarted = $false
        if ($script:governor) { $script:governor.Dispose() }
        $script:governor = $null
    }
    return [pscustomobject]@{ removed = $removed; clean = $clean; problems = @($problems.ToArray()) }
}

function Assert-Clean {
    param([object]$Cleanup)
    if ($Cleanup.clean) {
        Add-Pass 'A fresh query shows the rules task unregistered and no governor of these rules running'
    } else {
        Add-Failure "Cleanup could not show the rules task and its governor gone: $($Cleanup.problems -join '; ')"
    }
}

$requiredFiles = @(
    'backend\profiles\lightweight-governor-budget.profile.json',
    'backend\scripts\ResidentSessionHost.Common.ps1',
    'backend\scripts\Measure-RooIndustriesBackendFootprint.ps1',
    'backend\scripts\Start-RooIndustriesResidentSessionHost.ps1',
    'backend\scripts\Get-RooIndustriesResidentHostStatus.ps1',
    'backend\samples\backend-footprint-result.sample.json',
    'backend\samples\lightweight-governor-budget.sample.json',
    'backend\samples\resident-host-status.sample.json',
    'backend\samples\all-control-policy-validation-result.sample.json'
)
foreach ($relative in $requiredFiles) {
    Test-RequiredFile $relative
}

try {
    $utilitiesManifest = Read-RooIndustriesJsonFile (Join-Path $repoRoot 'modules\utilities_manifest.json')
    $externalGovernor = @($utilitiesManifest.tools | Where-Object { $_.id -eq 'process-lasso' }) | Select-Object -First 1
    if ($externalGovernor -and $externalGovernor.autoRunAllowed -eq $false -and [string]$externalGovernor.appRole -eq 'optional-manual-reference') {
        Add-Pass 'Utility manifest marks Process Lasso as optional and not autorun-required for backend operation'
    } else {
        Add-Failure 'Utility manifest does not prove Process Lasso is optional for backend operation'
    }
} catch {
    Add-Failure "Utility manifest dependency check failed: $($_.Exception.Message)"
}

$frontendBefore = @(Get-FrontendProcessIds)
$backendBefore = @(Get-BackendScriptHostProcesses)
$stateBefore = Get-RooIndustriesBackendStateEntryCount $repoRoot.Path
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-resident-backend-runtime-$([guid]::NewGuid().ToString('N'))"
$cleanupDone = $false
$governorStarted = $false
$governor = $null
$probe = $null
$decoys = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    $hostDirectory = Join-Path $tempRoot 'host'
    $policyRoot = Join-Path $tempRoot 'process-rules'
    $hostProject = Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    & $DotNetPath publish $hostProject -c Release -r win-x64 --self-contained true -o $hostDirectory | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Governor host publish failed.' }
    $probeExe = Join-Path $tempRoot 'RooIndustriesFootprintProbe.exe'
    $probeSource = 'public static class P { public static void Main() { System.Threading.Thread.Sleep(-1); } }'
    Add-Type -TypeDefinition $probeSource -OutputAssembly $probeExe -OutputType ConsoleApplication
    $probe = Start-Process -FilePath $probeExe -WindowStyle Hidden -PassThru
    $rule = @{
        schemaVersion = 1; ruleId = [guid]::NewGuid().ToString('N'); owner = (Get-RooIndustriesOperationOwner)
        name = 'Footprint probe'; enabled = $true; matchMode = 'path'; executablePath = $probe.MainModule.FileName
        executableHash = $null; affinityTopologyHash = $null; cpuSelection = $null
        controls = @{ cpuPriority = 'BelowNormal' }
    }
    $saveRequest = @{
        schemaVersion = 1; repoRoot = $repoRoot.Path; policyRoot = $policyRoot; confirm = $true; rule = $rule
    }
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $saveJson = $saveRequest | ConvertTo-Json -Depth 16 -Compress
    $saved = $saveJson | & (Join-Path $hostDirectory 'Optimizer.Host.exe') rule-save '-'
    if ($LASTEXITCODE -ne 0) { throw "Saving the probe rule failed: $saved" }

    $budgetProfilePath = Join-Path $repoRoot 'backend\profiles\lightweight-governor-budget.profile.json'
    $window = [int](Read-RooIndustriesJsonFile $budgetProfilePath).measurement.idleSampleDurationSeconds
    $schemaPath = Join-Path $repoRoot 'backend\contracts\roo-industries-backend-contracts.schema.json'
    $footprintRequired = @((Read-RooIndustriesJsonFile $schemaPath).'$defs'.backendFootprintResult.required)
    $footprintOut = Join-Path $tempRoot 'footprint-output.json'
    $footprintErr = Join-Path $tempRoot 'footprint-error.txt'

    $decoyRoot = Join-Path $tempRoot 'other-rules'
    $decoyArguments = 'policy-run "' + (Join-Path $decoyRoot 'worker-request.json') + '"'
    $decoyExe = Join-Path (Join-Path $tempRoot 'decoy') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $decoyExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $decoyExe
    $decoys.Add((Start-Process -FilePath $decoyExe -ArgumentList $decoyArguments -WindowStyle Hidden -PassThru))

    Assert-GovernorStarted (Start-Governor) 'with its app running'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $probe.Refresh()
        $applied = [string]$probe.PriorityClass -eq 'BelowNormal'
        if (-not $applied) { Start-Sleep -Milliseconds 100 }
    } while (-not $applied -and [DateTime]::UtcNow -lt $deadline)
    if ($applied) {
        Add-Pass 'The governor applied its rule to the running app'
    } else {
        Add-Failure 'The governor did not apply its rule within 30 seconds'
    }
    Assert-Measured 'Resident governor holding a rule on a running app, beside another governor'
    Stop-RooIndustriesValidationProcess $probe
    $cleanup = Remove-Governor
    Assert-Clean $cleanup
    $removed = $cleanup.removed
    if ($removed.status -eq 'completed' -and -not $removed.data.registered -and $removed.data.worker.hostRunning -eq $false) {
        Add-Pass 'Removing the rules task through the worker stopped the governor'
    } else {
        Add-Failure 'The worker did not remove the rules task and stop the governor'
    }

    Assert-GovernorStarted (Start-Governor) 'with its app closed'
    Assert-Measured 'Resident governor with a saved rule and its app closed'
    $lastCreated = [string]$script:governor.CreationFileTime
    $statePath = Join-Path $policyRoot 'host.json'
    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try { $cleanup = Remove-Governor } finally { $hold.Dispose() }
    Assert-Clean $cleanup
    if ($cleanup.removed.status -ne 'completed') {
        Add-Pass 'With the governor state file held open, the worker reported that it could not remove the task'
    } else {
        Add-Failure 'The worker removed the task even though the governor state file was held open'
    }

    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try {
        $start = Start-Governor
        $registered = @(Get-FixtureTask).Count -gt 0
        if ($start.sync.status -ne 'completed' -and $registered) {
            Add-Pass 'With the state file held open, Sync failed after registering the rules task'
        } else {
            Add-Failure "Sync did not fail after registering the task: status=$($start.sync.status) registered=$registered"
        }
        $cleanup = Remove-Governor
    } finally { $hold.Dispose() }
    $tasksLeft = @(Get-FixtureTask).Count
    $strays = @(Get-RooIndustriesResidentGovernors $policyRoot)
    foreach ($stray in $strays) { $stray.Dispose() }
    if ($cleanup.removed.status -ne 'completed' -and $tasksLeft -eq 0 -and $strays.Count -eq 0) {
        Add-Pass 'After Sync and Remove both failed, a fresh query shows the task and its governor gone'
    } else {
        Add-Failure "After Sync and Remove failed, cleanup left: tasks=$tasksLeft governors=$($strays.Count)"
    }

    $realWorker = ${function:Invoke-GovernorWorker}
    $other = Start-Process -FilePath $probeExe -WindowStyle Hidden -PassThru
    $decoys.Add($other)
    $impostorExe = Join-Path (Join-Path $tempRoot 'impostor') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $impostorExe -Parent) -Force
    Copy-Item -LiteralPath $probeExe -Destination $impostorExe
    $impostorArguments = 'policy-run "' + (Join-Path $policyRoot 'worker-request.json') + '"'
    foreach ($case in @('another app', 'a stale receipt')) {
        $target = if ($case -eq 'another app') { $other } else {
            Start-Process -FilePath $impostorExe -ArgumentList $impostorArguments -WindowStyle Hidden -PassThru
        }
        if ($target -ne $other) { $decoys.Add($target) }
        $targetHandle = [RooIndustriesGovernorHandle]::Open($target.Id, $false)
        $earlier = [string]($targetHandle.CreationFileTime - 600000000)
        $targetHandle.Dispose()
        ${function:Invoke-GovernorWorker} = {
            param([string]$Action)
            $hostIdentity = [pscustomobject]@{ processId = $target.Id; creationTimeFileTimeUtc = $earlier }
            $state = [pscustomobject]@{ host = $hostIdentity }
            $worker = [pscustomobject]@{ hostRunning = ($Action -eq 'Sync'); state = $state }
            $data = [pscustomobject]@{ registered = ($Action -eq 'Sync'); taskName = (Get-FixtureTaskName); worker = $worker }
            return [pscustomobject]@{ status = 'completed'; data = $data }
        }
        try {
            $start = Start-Governor
            $outcome = Measure-Governor "Governor reported with $case"
            $cleanup = Remove-Governor
        } finally { ${function:Invoke-GovernorWorker} = $realWorker }
        $target.Refresh()
        $endedAsExpected = if ($case -eq 'another app') { -not $target.HasExited } else { $target.HasExited }
        if (-not $start.started -and $outcome -eq 'refused' -and $cleanup.clean -and $endedAsExpected) {
            Add-Pass "When Sync reports $case, nothing is measured and cleanup ends only governors of these rules"
        } else {
            $seen = "adopted=$($start.started) measurement=$outcome clean=$($cleanup.clean) exited=$($target.HasExited)"
            Add-Failure "When Sync reported $case, it was measured or the wrong process was ended: $seen"
        }
    }

    $impostor = Start-Process -FilePath $impostorExe -ArgumentList $impostorArguments -WindowStyle Hidden -PassThru
    $decoys.Add($impostor)
    $replaced = Invoke-Footprint $policyRoot $impostor.Id 5 $lastCreated
    if ($replaced.result.status -eq 'failed' -and $null -eq $replaced.result.budgetEvaluation) {
        Add-Pass 'A process that took the governor ID with the same command line is refused, with no budget result'
    } else {
        Add-Failure "A replacement process was measured as the governor: status=$($replaced.result.status)"
    }
    Stop-RooIndustriesValidationProcess $impostor

    Assert-GovernorStarted (Start-Governor) 'before it is replaced'
    $first = [RooIndustriesGovernorHandle]::Open($script:governor.ProcessId, $true)
    if ($first -and $first.CreationFileTime -eq $script:governor.CreationFileTime) { $null = $first.Terminate() }
    if ($first) { $first.Dispose() }
    $replacement = Start-Process -FilePath $impostorExe -ArgumentList $impostorArguments -WindowStyle Hidden -PassThru
    $decoys.Add($replacement)
    $hold = [IO.FileStream]::new($statePath, 'Open', 'Read', 'None')
    try { $cleanup = Remove-Governor } finally { $hold.Dispose() }
    $replacement.Refresh()
    if ($script:governorStarted -eq $false -and $cleanup.clean -and $replacement.HasExited) {
        Add-Pass 'When the first governor exited and another of these rules is running, cleanup ends the one running now'
    } else {
        Add-Failure "Cleanup left a running governor of these rules: clean=$($cleanup.clean) exited=$($replacement.HasExited)"
    }

    Assert-GovernorStarted (Start-Governor) 'before the task and process queries fail'
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName, [string]$TaskPath)
        Write-Error -Message 'The task service is unavailable.' -Category ResourceUnavailable
    }
    function Get-CimInstance {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string]$ClassName, [string]$Filter)
        Write-Error -Message 'The process list is unavailable.' -Category ResourceUnavailable
    }
    try { $blind = Remove-Governor } finally {
        Remove-Item -LiteralPath Function:\Get-ScheduledTask, Function:\Get-CimInstance
    }
    if (-not $blind.clean) {
        Add-Pass 'When the task and process queries fail, cleanup reports that it could not show them gone'
    } else {
        Add-Failure 'Cleanup reported success although the task and process queries failed'
    }
    Assert-Clean (Remove-Governor)

    $shortSource = 'public static class Q { public static void Main() { System.Threading.Thread.Sleep(15000); } }'
    $shortExe = Join-Path (Join-Path $tempRoot 'short') 'Optimizer.Host.exe'
    $null = New-Item -ItemType Directory -Path (Split-Path $shortExe -Parent) -Force
    Add-Type -TypeDefinition $shortSource -OutputAssembly $shortExe -OutputType ConsoleApplication
    $short = Start-Process -FilePath $shortExe -ArgumentList $decoyArguments -WindowStyle Hidden -PassThru
    $decoys.Add($short)
    $failed = Invoke-Footprint $decoyRoot $short.Id 40
    $code = @($failed.result.errors | ForEach-Object { $_.code }) -join ','
    if ($failed.exitCode -ne 0 -and $failed.result.status -eq 'failed' -and $code -eq 'BACKEND_FOOTPRINT_MEASURE_FAILED') {
        Add-Pass 'A governor that exits during the window fails the measurement instead of passing it'
    } else {
        Add-Failure "A governor that exited during the window was not reported: exit=$($failed.exitCode) status=$($failed.result.status)"
    }
    foreach ($decoy in $decoys) { Stop-RooIndustriesValidationProcess $decoy }

    $residentOut = Join-Path $tempRoot 'resident-output.json'
    $residentErr = Join-Path $tempRoot 'resident-error.txt'
    $residentArgs = @(
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        (Join-Path $PSScriptRoot 'Start-RooIndustriesResidentSessionHost.ps1'),
        '-MaxDurationSeconds',
        '4',
        '-PollIntervalMilliseconds',
        '1000'
    )
    $residentProc = Start-Process -FilePath 'powershell.exe' -ArgumentList (Join-RooIndustriesWindowsArguments $residentArgs) -WindowStyle Hidden -RedirectStandardOutput $residentOut -RedirectStandardError $residentErr -Wait -PassThru
    if ($null -eq $residentProc.ExitCode -or $residentProc.ExitCode -eq 0) {
        Add-Pass "Bounded resident host process exited cleanly: pid=$($residentProc.Id)"
    } else {
        $errText = if (Test-Path -LiteralPath $residentErr) { Get-Content -LiteralPath $residentErr -Raw } else { '' }
        Add-Failure "Bounded resident host exited with code $($residentProc.ExitCode): $errText"
    }
    $resident = Get-Content -LiteralPath $residentOut -Raw | ConvertFrom-Json
    if ($resident.actionId -eq 'backend.residentHost.start' -and $resident.status -eq 'completed' -and $resident.bounds.boundedForegroundSession -eq $true -and $resident.bounds.unboundedLoop -eq $false -and $resident.pollCount -gt 0) {
        Add-Pass "Resident host completed bounded foreground session with $($resident.pollCount) poll(s)"
    } else {
        Add-Failure 'Resident host output did not prove bounded foreground execution'
    }
    if ($resident.host.serviceReady -eq $true -and $resident.host.serviceInstalled -eq $false -and $resident.host.serviceInstallActionPerformed -eq $false) {
        Add-Pass 'Resident host is service-ready without installing or changing a service'
    } else {
        Add-Failure 'Resident host service boundary was not explicit'
    }
    if ($resident.state.wroteState -eq $false -and $resident.state.unboundedStateGrowthAllowed -eq $false) {
        Add-Pass 'Resident host wrote no state and reports bounded state policy'
    } else {
        Add-Failure 'Resident host wrote state or allowed unbounded state growth'
    }
    if ($resident.dependencyProof.frontendProcessRequired -eq $false -and $resident.dependencyProof.persistentUiProcessRequired -eq $false -and $resident.dependencyProof.externalProcessGovernorDependencyRequired -eq $false -and $resident.dependencyProof.processLassoProcessStartedByHost -eq $false) {
        Add-Pass 'Resident host requires no frontend, persistent UI process, or external process governor dependency'
    } else {
        Add-Failure 'Resident host dependency proof was not clean'
    }

    $status = & (Join-Path $PSScriptRoot 'Get-RooIndustriesResidentHostStatus.ps1') -ProcessId $PID | ConvertFrom-Json
    if ($status.actionId -eq 'backend.residentHost.status' -and $status.status -eq 'active' -and $status.host.executionMode -eq 'foregroundCli') {
        Add-Pass 'Resident host status contract reports a live foreground CLI host'
    } else {
        Add-Failure 'Resident host status contract returned an unexpected shape'
    }

    $backendAfter = @(Get-BackendScriptHostProcesses)
    $beforeIds = @{}
    foreach ($item in $backendBefore) { $beforeIds[[int]$item.processId] = $true }
    $newBackendHosts = @($backendAfter | Where-Object { -not $beforeIds.ContainsKey([int]$_.processId) })
    if ($newBackendHosts.Count -eq 0) {
        Add-Pass 'No leftover backend script host processes remained after resident validation'
    } else {
        Add-Failure "Leftover backend script host process(es) remained: $(@($newBackendHosts | ForEach-Object { "$($_.name):$($_.processId)" }) -join ', ')"
    }

    $frontendAfter = @(Get-FrontendProcessIds)
    $frontendBeforeIds = @{}
    foreach ($id in $frontendBefore) { $frontendBeforeIds[[int]$id] = $true }
    $newFrontend = @($frontendAfter | Where-Object { -not $frontendBeforeIds.ContainsKey([int]$_) })
    if ($newFrontend.Count -eq 0) {
        Add-Pass 'No frontend process was launched during resident validation'
    } else {
        Add-Failure "Frontend process id(s) appeared during resident validation: $($newFrontend -join ', ')"
    }

    $stateAfter = Get-RooIndustriesBackendStateEntryCount $repoRoot.Path
    if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
        Add-Pass 'backend/state remains empty after resident backend validation'
    } else {
        Add-Failure "backend/state is not empty or changed during resident validation: before=$stateBefore after=$stateAfter"
    }

    Remove-GovernorMarker
    $fullTempRoot = [System.IO.Path]::GetFullPath($tempRoot)
    $systemTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    if ($fullTempRoot.StartsWith($systemTempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullTempRoot)) {
        Remove-Item -LiteralPath $fullTempRoot -Recurse -Force
    }
    $cleanupDone = $true
    if (-not (Test-Path -LiteralPath $fullTempRoot)) {
        Add-Pass 'Resident validation temp output was cleaned up'
    } else {
        Add-Failure 'Resident validation temp output remained after cleanup'
    }
} catch {
    Add-Failure "Resident backend runtime validation failed: $($_.Exception.Message)"
} finally {
    if ($governorStarted) {
        $final = Remove-Governor
        if (-not $final.clean) { Add-Failure "Final cleanup could not show the task and governor gone: $($final.problems -join '; ')" }
    }
    if ($probe) { try { Stop-RooIndustriesValidationProcess $probe } catch { } }
    foreach ($decoy in $decoys) { try { Stop-RooIndustriesValidationProcess $decoy } catch { } }
    if (-not $cleanupDone) {
        try { Remove-GovernorMarker } catch { Write-Host "Cleanup: $($_.Exception.Message)" }
        $fullTempRoot = [System.IO.Path]::GetFullPath($tempRoot)
        $systemTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
        if ($fullTempRoot.StartsWith($systemTempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullTempRoot)) {
            Remove-Item -LiteralPath $fullTempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Resident backend runtime validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Resident backend runtime validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
