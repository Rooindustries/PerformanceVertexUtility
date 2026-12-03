param(
    [string]$PolicyRoot = '',
    [int]$ProcessId = 0,
    [string]$CreationFileTime = '',
    [string]$HostExecutable = '',
    [string]$ReadyPath = '',
    [int]$SampleDurationSeconds = 120,
    [int]$PollIntervalMilliseconds = 1000,
    [string]$BudgetProfilePath = '',
    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ResidentSessionHost.Common.ps1')

try {
    if ($SampleDurationSeconds -lt 1) { $SampleDurationSeconds = 1 }
    if ($SampleDurationSeconds -gt 300) { $SampleDurationSeconds = 300 }
    if ($PollIntervalMilliseconds -lt 250) { $PollIntervalMilliseconds = 250 }
    if ($PollIntervalMilliseconds -gt 60000) { $PollIntervalMilliseconds = 60000 }

    $repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
    $budget = Get-RooIndustriesBackendBudgetProfile $BudgetProfilePath
    $process = $null
    $unknown = $false
    if ($ProcessId -gt 0) {
        if (-not $PolicyRoot) { $PolicyRoot = Join-Path (Get-RooIndustriesLocalDataRoot) 'process-rules' }
        if (-not $HostExecutable) { throw 'Name the governor executable to measure a governor.' }
        $process = Open-RooIndustriesResidentGovernor $PolicyRoot $ProcessId $CreationFileTime $HostExecutable -Unknown ([ref]$unknown)
        if ($null -eq $process -and -not $unknown) { throw 'That process is not the governor of these rules.' }
    }
    $startedAtUtc = Get-RooIndustriesUtcStamp
    $processCountBefore = Get-RooIndustriesBackendProcessCount
    $samples = New-Object System.Collections.Generic.List[object]
    $warnings = @()
    if ($unknown) {
        $message = 'The governor could not be identified yet, so nothing was measured.'
        $warnings = @((New-RooIndustriesIssue 'RESIDENT_GOVERNOR_NOT_READY' $message 'warning' 'backend.footprint'))
    } elseif ($null -eq $process) {
        $message = 'No governor process was named, so nothing was measured.'
        $warnings = @((New-RooIndustriesIssue 'RESIDENT_GOVERNOR_NOT_NAMED' $message 'warning' 'backend.footprint'))
    } else {
        $before = Get-RooIndustriesGovernorMeasurement $process
        if ($ReadyPath) { [IO.File]::WriteAllText($ReadyPath, [string]$process.ProcessId) }
    }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()

    while ($process -and $watch.Elapsed.TotalSeconds -lt $SampleDurationSeconds) {
        $remainingMs = [int](([double]$SampleDurationSeconds - $watch.Elapsed.TotalSeconds) * 1000)
        if ($remainingMs -le 0) { break }
        $sleepMs = [math]::Min($PollIntervalMilliseconds, $remainingMs)
        if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
        if ($process.Exited) { throw 'The governor exited during the measurement.' }
        $sampleProcess = Get-RooIndustriesGovernorMeasurement $process
        $samples.Add([pscustomobject]@{
            capturedAtUtc = Get-RooIndustriesUtcStamp
            elapsedRuntimeSeconds = [math]::Round($watch.Elapsed.TotalSeconds, 3)
            workingSetBytes = $sampleProcess.workingSetBytes
            privateBytes = $sampleProcess.privateBytes
            cpuSeconds = $sampleProcess.cpuSeconds
            handleCount = $sampleProcess.handleCount
            handleCountAvailable = $sampleProcess.handleCountAvailable
        }) | Out-Null
    }

    $watch.Stop()
    $processCountAfter = Get-RooIndustriesBackendProcessCount
    $stateEntryCount = Get-RooIndustriesBackendStateEntryCount $repoRoot.Path
    $residentProcess = $null
    $budgetEvaluation = $null
    if ($process) {
        if ($process.Exited) { throw 'The governor exited during the measurement.' }
        $after = Get-RooIndustriesGovernorMeasurement $process
        $delta = Get-RooIndustriesBackendFootprintDelta $before $after $watch.Elapsed.TotalSeconds
        $residentProcess = [pscustomobject]@{
            processId = $after.processId
            processName = $after.processName
            workingSetBytes = $after.workingSetBytes
            privateBytes = $after.privateBytes
            cpuTimeSecondsBefore = $before.cpuSeconds
            cpuTimeSecondsAfter = $after.cpuSeconds
            cpuTimeDeltaSeconds = $delta.cpuTimeDeltaSeconds
            averageCpuPercent = $delta.averageCpuPercent
            processorCount = $delta.processorCount
            handleCount = $after.handleCount
            handleCountAvailable = $after.handleCountAvailable
        }
        $budgetEvaluation = New-RooIndustriesBackendBudgetEvaluation `
            -BudgetProfile $budget.profile `
            -AverageCpuPercent $delta.averageCpuPercent `
            -PrivateBytes $after.privateBytes `
            -StateEntryCount $stateEntryCount `
            -PersistentUiProcessRequired:$false
    }

    $result = [pscustomobject]@{
        actionId = 'backend.measureFootprint'
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        capturedAtUtc = Get-RooIndustriesUtcStamp
        startedAtUtc = $startedAtUtc
        completedAtUtc = Get-RooIndustriesUtcStamp
        dryRun = $true
        status = 'completed'
        sampleDurationSeconds = $SampleDurationSeconds
        pollIntervalMilliseconds = $PollIntervalMilliseconds
        elapsedRuntimeSeconds = [math]::Round($watch.Elapsed.TotalSeconds, 3)
        currentProcessCount = $processCountAfter
        processCount = [pscustomobject]@{
            before = $processCountBefore
            after = $processCountAfter
            delta = ($processCountAfter - $processCountBefore)
        }
        residentProcess = $residentProcess
        budgetProfilePath = $budget.path
        budgetEvaluation = $budgetEvaluation
        state = [pscustomobject]@{
            backendStateEntryCount = $stateEntryCount
            wroteState = $false
        }
        samples = @($samples.ToArray())
        warnings = $warnings
        errors = @()
        logs = @((New-RooIndustriesLog 'Backend footprint measurement completed without system changes.'))
    }

    Write-RooIndustriesJsonOutput $result $OutputPath
} catch {
    $errorResult = [pscustomobject]@{
        actionId = 'backend.measureFootprint'
        schemaVersion = 1
        productName = $script:RooIndustriesProcessProductName
        capturedAtUtc = Get-RooIndustriesUtcStamp
        dryRun = $true
        status = 'failed'
        sampleDurationSeconds = $SampleDurationSeconds
        pollIntervalMilliseconds = $PollIntervalMilliseconds
        elapsedRuntimeSeconds = if ($watch) { [math]::Round($watch.Elapsed.TotalSeconds, 3) } else { $null }
        currentProcessCount = $null
        residentProcess = $null
        budgetProfilePath = $BudgetProfilePath
        budgetEvaluation = $null
        state = $null
        samples = @()
        warnings = @()
        errors = @((New-RooIndustriesIssue 'BACKEND_FOOTPRINT_MEASURE_FAILED' $_.Exception.Message 'error' 'backend.footprint' $PSCommandPath $true 'Review script permissions and retry.' $null))
        logs = @((New-RooIndustriesLog 'Backend footprint measurement failed.' 'error'))
    }
    Write-RooIndustriesJsonOutput $errorResult $OutputPath
    exit 1
} finally {
    if ($process) { $process.Dispose() }
}
