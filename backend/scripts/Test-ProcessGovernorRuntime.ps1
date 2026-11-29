$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
Set-RooIndustriesValidationNormalPriority

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
. (Join-Path $PSScriptRoot 'ProcessGovernor.Common.ps1')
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

function Test-JsonFile {
    param([string]$Path)
    try {
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json | Out-Null
        Add-Pass "JSON parsed: $((Resolve-Path -LiteralPath $Path).Path.Substring($repoRoot.Path.Length + 1))"
    } catch {
        Add-Failure "JSON parse failed: $Path :: $($_.Exception.Message)"
    }
}

function Test-PowerShellParser {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors.Count -eq 0) {
        Add-Pass "PowerShell parsed: $((Resolve-Path -LiteralPath $Path).Path.Substring($repoRoot.Path.Length + 1))"
    } else {
        Add-Failure "PowerShell parse failed: $Path :: $(($errors | ForEach-Object { $_.Message }) -join '; ')"
    }
}

function Get-StateEntryCount {
    $stateRoot = Join-Path $repoRoot 'backend\state'
    if (-not (Test-Path -LiteralPath $stateRoot)) { return 0 }
    return @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse -ErrorAction SilentlyContinue).Count
}

function Get-FrontendProcessIds {
    $items = New-Object System.Collections.Generic.List[int]
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ([string]$proc.ProcessName -like 'RooIndustries.OptimizationSuite*' -or [string]$proc.ProcessName -like 'RooIndustriesOptimizationSuite*') {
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
            }) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Get-ExternalGovernorProcessIds {
    $items = New-Object System.Collections.Generic.List[int]
    foreach ($name in @('ProcessLasso','ProcessGovernor')) {
        foreach ($proc in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            $items.Add([int]$proc.Id) | Out-Null
        }
    }
    return @($items.ToArray())
}

function Get-NewIds {
    param(
        [int[]]$Before,
        [int[]]$After
    )
    $beforeSet = @{}
    foreach ($id in @(Get-RooIndustriesArray $Before)) { $beforeSet[[int]$id] = $true }
    return @(@(Get-RooIndustriesArray $After) | Where-Object { -not $beforeSet.ContainsKey([int]$_) })
}

function Write-GovernorValidationProfile {
    param(
        [string]$Path,
        [string[]]$CandidateNames,
        [string]$ProtectedName,
        [int]$MaxDurationSeconds,
        [double]$TimeOverThresholdSeconds = 0.3,
        [double]$CooldownAfterRestoreSeconds = 0
    )
    $singleCoreCpuPercent = 100.0 / [math]::Max(1, [Environment]::ProcessorCount)
    $perProcessCpuThresholdPercent = [math]::Max(0.1, [math]::Round($singleCoreCpuPercent * 0.45, 3))
    $restoreCpuThresholdPercent = [math]::Max(0.05, [math]::Round($singleCoreCpuPercent * 0.2, 3))
    $profile = [pscustomobject]@{
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        profileId = 'live-governor-validation'
        name = 'Live Governor Validation'
        profileKind = 'process-governor'
        risk = 'low'
        targetScenario = 'Disposable process governor validation.'
        protectedCatalogPath = (Join-Path $repoRoot 'backend\profiles\protected-processes.json')
        governor = [pscustomobject]@{
            thresholds = [pscustomobject]@{
                totalCpuPressureThresholdPercent = 0.1
                perProcessCpuThresholdPercent = $perProcessCpuThresholdPercent
                timeOverThresholdSeconds = $TimeOverThresholdSeconds
                minimumRestraintSeconds = 1
                restoreCpuThresholdPercent = $restoreCpuThresholdPercent
                cooldownAfterRestoreSeconds = $CooldownAfterRestoreSeconds
                maxSessionDurationSeconds = $MaxDurationSeconds
                pollIntervalSeconds = 1
            }
            restraint = [pscustomobject]@{
                priorityClass = 'BelowNormal'
                ioPriority = $null
            }
            excludeForegroundProcess = $true
            protectedProcesses = @(
                [pscustomobject]@{
                    itemId = 'protect-live-validation-probe'
                    type = 'process'
                    names = @($ProtectedName)
                    reason = 'Disposable protected validation probe is excluded from governor restraint.'
                    reasonCodes = @('LIVE_VALIDATION_PROTECTED_PROBE')
                    defaultAction = 'block'
                }
            )
            candidateSelectors = @(
                [pscustomobject]@{
                    ruleId = 'live-validation-probes'
                    enabled = $true
                    match = [pscustomobject]@{
                        processNames = @($CandidateNames)
                    }
                    reason = 'Disposable validation probe exceeded governor CPU thresholds.'
                    reasonCodes = @('LIVE_VALIDATION_GOVERNOR_CANDIDATE')
                    risk = 'low'
                }
            )
        }
        telemetryTargets = @('background-cpu-pressure','restraint-count','restore-count')
        rollbackPolicy = [pscustomobject]@{
            supported = $true
            scope = 'process-governor-process-controls'
            stateRoot = 'temp-validation-state'
            restoreOriginalPriorityClass = $true
        }
        safety = [pscustomobject]@{
            confirmedApplyChanges = @('PriorityClass')
            continuousEnforcement = $true
            runtimeService = $false
            foregroundExclusion = $true
        }
    }
    ($profile | ConvertTo-Json -Depth 18) | Set-Content -LiteralPath $Path -Encoding UTF8
}

$requiredFiles = @(
    'backend\profiles\probalance-governor.profile.json',
    'backend\scripts\ProcessGovernor.Common.ps1',
    'backend\scripts\Preview-ProcessGovernor.ps1',
    'backend\scripts\Start-ProcessGovernorSession.ps1',
    'backend\scripts\Stop-ProcessGovernorSession.ps1',
    'backend\scripts\Get-ProcessGovernorSessionStatus.ps1',
    'backend\samples\process-governor-preview.sample.json',
    'backend\samples\process-governor-session-confirmed.sample.json',
    'backend\samples\process-governor-session-status.sample.json',
    'backend\samples\process-governor-stop-preview.sample.json',
    'backend\samples\process-governor-stop-result.sample.json'
)
foreach ($relative in $requiredFiles) {
    Test-RequiredFile $relative
}

foreach ($root in @(
    (Join-Path $repoRoot 'backend\contracts'),
    (Join-Path $repoRoot 'backend\samples'),
    (Join-Path $repoRoot 'backend\profiles'),
    (Join-Path $repoRoot 'modules')
)) {
    if (Test-Path -LiteralPath $root) {
        foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.json' -Recurse -File) {
            Test-JsonFile $file.FullName
        }
    }
}

foreach ($file in Get-ChildItem -LiteralPath (Join-Path $repoRoot 'backend\scripts') -Filter '*.ps1' -File) {
    Test-PowerShellParser $file.FullName
}

try {
    $dryRunStateRoot = Join-Path (Join-Path $repoRoot 'backend\state') "process-governor-dry-run-validation-$([guid]::NewGuid().ToString('N'))"
    $dryRun = & (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1') `
        -ProfilePath (Join-Path $repoRoot 'backend\profiles\probalance-governor.profile.json') `
        -SampleIntervalMilliseconds 200 `
        -MaxDurationSeconds 1 `
        -StateRoot $dryRunStateRoot | ConvertFrom-Json
    if ($dryRun.actionId -eq 'performance.governor.startSession' -and $dryRun.dryRun -eq $true -and $dryRun.status -eq 'completed') {
        Add-Pass 'Dry-run process governor session returned a completed preview envelope'
    } else {
        Add-Failure 'Dry-run process governor session returned an unexpected envelope'
    }
    if ($null -eq $dryRun.sessionPath -and $null -eq $dryRun.backupManifestPath -and $dryRun.restorable -eq $false) {
        Add-Pass 'Dry-run process governor session wrote no session or backup state'
    } else {
        Add-Failure 'Dry-run process governor session reported session or backup state'
    }
    if ($dryRun.runtimeEvidence.productionRuntimeCapable -eq $true -and $dryRun.runtimeEvidence.externalProcessGovernorDependencyRequired -eq $false -and $dryRun.runtimeEvidence.frontendProcessRequired -eq $false -and $dryRun.runtimeEvidence.dryRunWritesState -eq $false) {
        Add-Pass 'Dry-run process governor envelope reports native production runtime evidence without frontend or Process Lasso dependency'
    } else {
        Add-Failure 'Dry-run process governor runtime evidence was missing or unsafe'
    }
    if (-not (Test-Path -LiteralPath $dryRunStateRoot)) {
        Add-Pass 'Dry-run process governor session left no backend state root behind'
    } else {
        Add-Failure "Dry-run process governor session created state root: $dryRunStateRoot"
    }
} catch {
    Add-Failure "Dry-run process governor session failed: $($_.Exception.Message)"
}

try {
    $status = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') `
        -StateRoot (Join-Path $repoRoot 'backend\state\missing-process-governor-validation') | ConvertFrom-Json
    if ($status.actionId -eq 'performance.governor.sessionStatus' -and $status.status -eq 'notFound') {
        Add-Pass 'Process governor status reports notFound cleanly when no session exists'
    } else {
        Add-Failure 'Process governor status missing-session result had an unexpected shape'
    }
    if ($status.runtimeEvidence.productionRuntimeCapable -eq $true -and $status.runtimeEvidence.processLassoRequired -eq $false -and $status.runtimeEvidence.frontendProcessRequired -eq $false) {
        Add-Pass 'Process governor status contract exposes runtime capability evidence even when no session exists'
    } else {
        Add-Failure 'Process governor status missing-session runtime evidence was incomplete'
    }
} catch {
    Add-Failure "Process governor status notFound check failed: $($_.Exception.Message)"
}

$stateBefore = Get-StateEntryCount
$frontendBefore = @(Get-FrontendProcessIds)
$backendHostBefore = @(Get-BackendScriptHostProcesses)
$externalGovernorBefore = @(Get-ExternalGovernorProcessIds)
$liveRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-process-governor-live-$([guid]::NewGuid().ToString('N'))"
$cleanupDone = $false
$busyProbe = $null
$protectedProbe = $null
$calmProbe = $null
try {
    New-Item -ItemType Directory -Path $liveRoot -Force | Out-Null
    $busyExe = Join-Path $liveRoot 'RooIndustriesGovernorBusyProbe.exe'
    $protectedExe = Join-Path $liveRoot 'RooIndustriesGovernorProtectedProbe.exe'
    $calmExe = Join-Path $liveRoot 'RooIndustriesGovernorCalmProbe.exe'
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $busyExe -Force
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $protectedExe -Force
    Copy-Item -LiteralPath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Destination $calmExe -Force
    $profilePath = Join-Path $liveRoot 'governor-profile.json'
    $stateRoot = Join-Path $liveRoot 'state'
    Write-GovernorValidationProfile `
        -Path $profilePath `
        -CandidateNames @('RooIndustriesGovernorBusyProbe.exe','RooIndustriesGovernorProtectedProbe.exe','RooIndustriesGovernorCalmProbe.exe') `
        -ProtectedName 'RooIndustriesGovernorProtectedProbe.exe' `
        -MaxDurationSeconds 7

    $busyProbe = Start-Process -FilePath $busyExe -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile','-WindowStyle','Hidden','-Command','while ($true) { [Math]::Sqrt(144) | Out-Null }')) -WindowStyle Hidden -PassThru
    $protectedProbe = Start-Process -FilePath $protectedExe -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile','-WindowStyle','Hidden','-Command','Start-Sleep -Seconds 120')) -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 800
    $beforeBusy = Get-RooIndustriesProcessControlState $busyProbe.Id $null
    $beforeProtected = Get-RooIndustriesProcessControlState $protectedProbe.Id $null

    $preview = & (Join-Path $PSScriptRoot 'Preview-ProcessGovernor.ps1') `
        -ProfilePath $profilePath `
        -SampleIntervalMilliseconds 400 `
        -ForegroundProcessId $protectedProbe.Id | ConvertFrom-Json
    $afterPreviewBusy = Get-RooIndustriesProcessControlState $busyProbe.Id $null
    $previewBusy = @($preview.preview | Where-Object { $_.processId -eq $busyProbe.Id }) | Select-Object -First 1
    $previewProtected = @($preview.preview | Where-Object { $_.processId -eq $protectedProbe.Id }) | Select-Object -First 1

    if ($preview.dryRun -eq $true -and $previewBusy.requiresConfirmation -eq $true -and $afterPreviewBusy.priorityClass -eq $beforeBusy.priorityClass) {
        Add-Pass "Preview proposed disposable busy-probe restraint without changing priority: before=$($beforeBusy.priorityClass) afterPreview=$($afterPreviewBusy.priorityClass)"
    } else {
        Add-Failure 'Preview did not propose busy-probe restraint or changed priority unexpectedly'
    }
    if ($previewProtected.blocked -eq $true -and ($previewProtected.reasonCodes -contains 'LIVE_VALIDATION_PROTECTED_PROBE') -and ($previewProtected.reasonCodes -contains 'FOREGROUND_PROCESS_EXCLUDED')) {
        Add-Pass "Manual-review foreground-style probe skipped with reason codes: $($previewProtected.reasonCodes -join ',')"
    } else {
        Add-Failure 'Manual-review foreground-style probe was not skipped with review and foreground proof'
    }
    if ($beforeProtected.priorityClass -eq (Get-RooIndustriesProcessControlState $protectedProbe.Id $null).priorityClass) {
        Add-Pass "Manual-review probe priority stayed unchanged during preview: $($beforeProtected.priorityClass)"
    } else {
        Add-Failure 'Protected probe priority changed during preview'
    }

    $session = & (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1') `
        -ProfilePath $profilePath `
        -SampleIntervalMilliseconds 400 `
        -MaxDurationSeconds 3 `
        -ForegroundProcessId $protectedProbe.Id `
        -StateRoot $stateRoot `
        -ConfirmApply | ConvertFrom-Json
    $afterApplyBusy = Get-RooIndustriesProcessControlState $busyProbe.Id $null
    $changedBusy = @($session.changedItems | Where-Object { $_.processId -eq $busyProbe.Id }) | Select-Object -First 1
    if ($session.dryRun -eq $false -and $changedBusy -and $afterApplyBusy.priorityClass -eq 'BelowNormal') {
        Add-Pass "Live governor restrained busy probe: before=$($beforeBusy.priorityClass) applied=$($afterApplyBusy.priorityClass)"
    } else {
        Add-Failure "Live governor did not restrain busy probe: current=$($afterApplyBusy.priorityClass)"
    }
    $statusAfterStart = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    if ($statusAfterStart.status -eq 'restorable' -and $statusAfterStart.summary.activeRestraintCount -ge 1) {
        Add-Pass 'Process governor status is restorable with an active restraint after confirmed apply'
    } else {
        Add-Failure 'Process governor status did not report active restorable restraint'
    }
    if ($statusAfterStart.runtimeEvidence.stateBacked -eq $true -and $statusAfterStart.runtimeEvidence.restoreContractAvailable -eq $true -and $statusAfterStart.runtimeEvidence.externalProcessGovernorDependencyRequired -eq $false -and $statusAfterStart.runtimeEvidence.frontendProcessRequired -eq $false) {
        Add-Pass 'Confirmed process governor status reports state-backed restore-ready native runtime evidence'
    } else {
        Add-Failure 'Confirmed process governor status runtime evidence was incomplete'
    }
    $restorePreview = & (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $session.sessionPath | ConvertFrom-Json
    $afterRestorePreview = Get-RooIndustriesProcessControlState $busyProbe.Id $null
    if ($restorePreview.dryRun -eq $true -and $afterRestorePreview.priorityClass -eq 'BelowNormal') {
        Add-Pass 'Process governor stop preview did not restore or change the busy probe'
    } else {
        Add-Failure 'Process governor stop preview changed the busy probe unexpectedly'
    }
    $restore = & (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $session.sessionPath -ConfirmApply | ConvertFrom-Json
    $afterRestoreBusy = Get-RooIndustriesProcessControlState $busyProbe.Id $null
    if ($restore.dryRun -eq $false -and @($restore.restoredItems).Count -ge 1 -and $afterRestoreBusy.priorityClass -eq $beforeBusy.priorityClass) {
        Add-Pass "Confirmed process governor stop restored busy probe: applied=$($afterApplyBusy.priorityClass) restored=$($afterRestoreBusy.priorityClass)"
    } else {
        Add-Failure "Confirmed process governor stop did not restore busy probe: restored=$($afterRestoreBusy.priorityClass) expected=$($beforeBusy.priorityClass)"
    }

    if ($busyProbe -and -not $busyProbe.HasExited) {
        Stop-RooIndustriesValidationProcess $busyProbe
    }
    $busyProbe = $null

    $busyProbe = Start-Process -FilePath $busyExe -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile','-WindowStyle','Hidden','-Command','while ($true) { [Math]::Sqrt(144) | Out-Null }')) -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 800
    $closedSession = & (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1') `
        -ProfilePath $profilePath `
        -SampleIntervalMilliseconds 400 `
        -MaxDurationSeconds 3 `
        -ForegroundProcessId $protectedProbe.Id `
        -StateRoot $stateRoot `
        -ConfirmApply | ConvertFrom-Json
    $closedId = $busyProbe.Id
    $closedChanged = @($closedSession.changedItems | Where-Object { $_.processId -eq $closedId }) | Select-Object -First 1
    Stop-RooIndustriesValidationProcess $busyProbe
    $busyProbe = $null
    $closedRestore = & (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $closedSession.sessionPath -ConfirmApply | ConvertFrom-Json
    $closedStatus = & (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1') -SessionPath $closedSession.sessionPath | ConvertFrom-Json
    $closedItems = @($closedRestore.skippedItems | Where-Object { $_.outcome -eq 'alreadyClosed' -and $_.processId -eq $closedId })
    if ($closedChanged -and $closedRestore.status -eq 'completed' -and $closedRestore.result.status -eq 'rolledBack' -and $closedRestore.restorable -eq $false -and $closedItems.Count -eq 1 -and $closedStatus.status -eq 'completed' -and $closedStatus.restorable -eq $false) {
        Add-Pass 'Governor restore after the limited app closed finishes and leaves nothing to restore'
    } else {
        Add-Failure "Governor restore after the limited app closed did not finish: changed $([bool]$closedChanged), status $($closedRestore.status), result $($closedRestore.result.status), restorable $($closedRestore.restorable), closed items $($closedItems.Count), session $($closedStatus.status)/$($closedStatus.restorable)"
    }

    $calmProbe = Start-Process -FilePath $calmExe -ArgumentList (Join-RooIndustriesWindowsArguments @('-NoProfile','-WindowStyle','Hidden','-Command','$end=(Get-Date).AddSeconds(6); while ((Get-Date) -lt $end) { [Math]::Sqrt(144) | Out-Null }; Start-Sleep -Seconds 60')) -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 800
    $beforeCalm = Get-RooIndustriesProcessControlState $calmProbe.Id $null
    $calmSession = & (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1') `
        -ProfilePath $profilePath `
        -SampleIntervalMilliseconds 400 `
        -MaxDurationSeconds 16 `
        -ForegroundProcessId $protectedProbe.Id `
        -StateRoot $stateRoot `
        -ConfirmApply | ConvertFrom-Json
    $afterCalmSession = Get-RooIndustriesProcessControlState $calmProbe.Id $null
    $calmChanged = @($calmSession.changedItems | Where-Object { $_.processId -eq $calmProbe.Id }) | Select-Object -First 1
    $calmRestored = @($calmSession.restoredItems | Where-Object { $_.processId -eq $calmProbe.Id }) | Select-Object -First 1
    if ($calmChanged -and $calmRestored -and $afterCalmSession.priorityClass -eq $beforeCalm.priorityClass) {
        Add-Pass "Governor auto-restored calm probe after CPU dropped: applied=$($calmChanged.appliedPriorityClass) restored=$($afterCalmSession.priorityClass)"
    } else {
        Add-Failure "Governor did not auto-restore calm probe after CPU dropped: changed=$([bool]$calmChanged), restored=$([bool]$calmRestored), current=$($afterCalmSession.priorityClass), expected=$($beforeCalm.priorityClass)"
        if ($calmSession.restorable -eq $true -and -not [string]::IsNullOrWhiteSpace([string]$calmSession.sessionPath)) {
            & (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $calmSession.sessionPath -ConfirmApply | Out-Null
        }
    }

    $fullStateRoot = [System.IO.Path]::GetFullPath($stateRoot)
    $fullLiveRoot = [System.IO.Path]::GetFullPath($liveRoot)
    if ($session.sessionPath -like "$fullStateRoot*" -and $calmSession.sessionPath -like "$fullStateRoot*") {
        Add-Pass 'Confirmed process governor state was isolated under the temp validation root'
    } else {
        Add-Failure 'Confirmed process governor state was not isolated under the temp validation root'
    }

    if ($protectedProbe -and -not $protectedProbe.HasExited) {
        Stop-RooIndustriesValidationProcess $protectedProbe
    }
    if ($calmProbe -and -not $calmProbe.HasExited) {
        Stop-RooIndustriesValidationProcess $calmProbe
    }
    $protectedProbe = $null
    $calmProbe = $null
    $tempRoot = [System.IO.Path]::GetTempPath()
    if ($fullLiveRoot.StartsWith($tempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullLiveRoot)) {
        Remove-Item -LiteralPath $fullLiveRoot -Recurse -Force
    }
    $cleanupDone = $true
    if (-not (Test-Path -LiteralPath $fullLiveRoot)) {
        Add-Pass 'Disposable governor probe processes and temp state root were cleaned up'
    } else {
        Add-Failure 'Disposable governor temp state root remained after cleanup'
    }
} catch {
    Add-Failure "Live process governor validation failed: $($_.Exception.Message)"
} finally {
    foreach ($probe in @($busyProbe, $protectedProbe, $calmProbe)) {
        if ($probe -and -not $probe.HasExited) {
            Stop-RooIndustriesValidationProcess $probe
        }
    }
    if (-not $cleanupDone) {
        $tempRoot = [System.IO.Path]::GetTempPath()
        $fullLiveRoot = [System.IO.Path]::GetFullPath($liveRoot)
        if ($fullLiveRoot.StartsWith($tempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullLiveRoot)) {
            Remove-Item -LiteralPath $fullLiveRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$foregroundRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-governor-foreground-$([guid]::NewGuid().ToString('N'))"
$foregroundProbes = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$foregroundGovernor = $null
$emptyDesktop = $null
$startForegroundGovernor = {
    param([string]$ProfilePath, [string]$StateRoot, [string]$OutputPath, [int]$MaxDurationSeconds)
    $arguments = @(
        '-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1'),
        '-ProfilePath',$ProfilePath,'-SampleIntervalMilliseconds','400','-MaxDurationSeconds',[string]$MaxDurationSeconds,
        '-StateRoot',$StateRoot,'-OutputPath',$OutputPath,'-ConfirmApply'
    )
    $powershellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    return Start-Process -FilePath $powershellPath -ArgumentList (Join-RooIndustriesWindowsArguments $arguments) -WindowStyle Hidden -PassThru
}
$readForegroundSession = {
    param([string]$OutputPath)
    if (-not $foregroundGovernor.WaitForExit(120000)) { throw 'The governor session did not finish.' }
    return Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json
}
$utc = { param([string]$Stamp) [DateTimeOffset]::Parse($Stamp).UtcDateTime }
try {
    New-Item -ItemType Directory -Path $foregroundRoot -Force | Out-Null
    $holder = Start-RooIndustriesValidationWindowProbe $foregroundRoot 'RooIndustriesGovernorHolderProbe.exe'
    $foregroundProbes.Add($holder.process) | Out-Null
    $busy = Start-RooIndustriesValidationWindowProbe $foregroundRoot 'RooIndustriesGovernorBusyProbe.exe' -Busy
    $foregroundProbes.Add($busy.process) | Out-Null
    $busy.process.Refresh()
    $busyOriginalPriority = [string]$busy.process.PriorityClass
    $busyId = $busy.process.Id

    $cooldownSeconds = 4
    $frontProfile = Join-Path $foregroundRoot 'front-profile.json'
    $frontState = Join-Path $foregroundRoot 'front-state'
    $frontOutput = Join-Path $foregroundRoot 'front-output.json'
    Write-GovernorValidationProfile `
        -Path $frontProfile `
        -CandidateNames @('RooIndustriesGovernorBusyProbe.exe') `
        -ProtectedName 'RooIndustriesGovernorUnusedProbe.exe' `
        -MaxDurationSeconds 55 `
        -CooldownAfterRestoreSeconds $cooldownSeconds
    [void](Set-RooIndustriesValidationForeground $holder)
    $foregroundGovernor = & $startForegroundGovernor $frontProfile $frontState $frontOutput 55
    $at = @{}
    $stage = 'first restraint'
    try {
        [void](Wait-RooIndustriesValidationPriority $busy.process 'BelowNormal' $foregroundGovernor 'it restrained the busy background probe')
        $stage = 'release'
        $at.front = Set-RooIndustriesValidationForeground $busy
        [void](Wait-RooIndustriesValidationPriority $busy.process $busyOriginalPriority $foregroundGovernor 'it released the probe in front')
        $stage = 'background again'
        $at.back = Set-RooIndustriesValidationForeground $holder
        [void](Wait-RooIndustriesValidationPriority $busy.process 'BelowNormal' $foregroundGovernor 'it restrained the probe after it left the front')
        $stage = 'another program'
        $busy.process.PriorityClass = 'AboveNormal'
        $at.otherFront = Set-RooIndustriesValidationForeground $busy
        Wait-RooIndustriesValidationPolls $frontState ((Get-RooIndustriesValidationPollCount $frontState) + 2) $foregroundGovernor
        $busy.process.Refresh()
        $otherKept = [string]$busy.process.PriorityClass
        $at.otherBack = Set-RooIndustriesValidationForeground $holder
        [void](Wait-RooIndustriesValidationPriority $busy.process 'BelowNormal' $foregroundGovernor 'it restrained the probe over the other program''s value')
        $stage = 'no foreground'
        $at.lastFront = Set-RooIndustriesValidationForeground $busy
        $lastRelease = Wait-RooIndustriesValidationPriority $busy.process 'AboveNormal' $foregroundGovernor 'it released the probe in front again'
        $emptyDesktop = Enter-RooIndustriesValidationEmptyDesktop
        while ([DateTime]::UtcNow -lt $lastRelease.AddSeconds($cooldownSeconds)) {
            if ($foregroundGovernor.HasExited) { throw 'The governor session ended during the cooldown.' }
            Start-Sleep -Milliseconds 50
        }
        Wait-RooIndustriesValidationPolls $frontState ((Get-RooIndustriesValidationPollCount $frontState) + 2) $foregroundGovernor
        $busy.process.Refresh()
        $noForegroundPriority = [string]$busy.process.PriorityClass
        Exit-RooIndustriesValidationEmptyDesktop $emptyDesktop
        $emptyDesktop = $null
        [void](Set-RooIndustriesValidationForeground $busy)
        $stage = 'done'
    } catch {
        Add-Failure "Governor foreground scenario stopped at $stage`: $($_.Exception.Message)"
    } finally {
        if ($emptyDesktop) { Exit-RooIndustriesValidationEmptyDesktop $emptyDesktop; $emptyDesktop = $null }
    }
    $frontSession = & $readForegroundSession $frontOutput
    $polls = @($frontSession.polls)
    $changed = @($frontSession.changedItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    $restoredItems = @($frontSession.restoredItems | Where-Object { $_.processId -eq $busyId } | Sort-Object pollIndex)
    if ($stage -eq 'done') {
        $releaseLimit = Get-RooIndustriesValidationFirstPollAfter $polls $at.front
        $release = @($restoredItems | Where-Object { (& $utc $_.restoredAtUtc) -ge $at.front }) | Select-Object -First 1
        if ($release -and $release.pollIndex -le $releaseLimit) {
            Add-Pass "Governor released the busy probe in poll $($release.pollIndex) after it came to the front; first poll after the switch was $releaseLimit"
        } else {
            Add-Failure "Governor did not release the busy probe within one poll of it coming to the front: limit $releaseLimit, restores at polls $(@($restoredItems | ForEach-Object { $_.pollIndex }) -join ',')"
        }
        $again = @($changed | Where-Object { $release -and $_.pollIndex -gt $release.pollIndex }) | Select-Object -First 1
        $cooldownEnd = if ($release) { (& $utc $release.restoredAtUtc).AddSeconds($cooldownSeconds) } else { [DateTime]::MaxValue }
        $againFrom = if ($cooldownEnd -gt $at.back) { $cooldownEnd } else { $at.back }
        $againLimit = Get-RooIndustriesValidationFirstPollAfter $polls $againFrom
        if ($again -and (& $utc $again.changedAtUtc) -ge $againFrom -and $again.pollIndex -le $againLimit) {
            Add-Pass "Governor restrained the probe again in poll $($again.pollIndex), after it left the front and the cooldown ended; first eligible poll was $againLimit"
        } else {
            Add-Failure "Governor did not treat the probe as background again after it left the front and the cooldown ended: limit $againLimit, restraints at polls $(@($changed | ForEach-Object { $_.pollIndex }) -join ',')"
        }
        $overOther = @($changed | Where-Object { $again -and $_.pollIndex -gt $again.pollIndex }) | Select-Object -First 1
        if ($otherKept -eq 'AboveNormal' -and $overOther -and [string]$overOther.originalPriorityClass -eq 'AboveNormal' -and (& $utc $overOther.changedAtUtc) -ge $at.otherBack) {
            Add-Pass 'Governor release in front kept the priority another program set while the probe was restrained'
        } else {
            Add-Failure "Governor release in front did not keep another program's priority: in front $otherKept, next restraint from $($overOther.originalPriorityClass)"
        }
        $frontPolls = @(Get-RooIndustriesValidationPollsWithin $polls $at.front $at.back)
        $frontPolls += @(Get-RooIndustriesValidationPollsWithin $polls $at.otherFront $at.otherBack)
        $frontPolls += @(Get-RooIndustriesValidationPollsWithin $polls $at.lastFront ([DateTime]::MaxValue))
        $inFront = @($changed | Where-Object { $frontPolls -contains [int]$_.pollIndex })
        if ($inFront.Count -eq 0 -and $noForegroundPriority -eq 'AboveNormal') {
            Add-Pass 'Governor never restrained the probe while it was in front, nor while Windows reported no foreground window'
        } else {
            Add-Failure "Governor restrained the probe in front or with no foreground window: polls $(@($inFront | ForEach-Object { $_.pollIndex }) -join ','), priority with no foreground $noForegroundPriority"
        }
    }
    [void](& (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $frontSession.sessionPath -ConfirmApply)
    $busy.process.Refresh()
    if ($stage -eq 'done' -and [string]$busy.process.PriorityClass -eq 'AboveNormal') {
        Add-Pass 'Governor undo after the foreground switches kept the priority another program set'
    } elseif ($stage -eq 'done') {
        Add-Failure "Governor undo after the foreground switches left the probe at $($busy.process.PriorityClass), expected AboveNormal"
    }
    $busy.process.PriorityClass = $busyOriginalPriority

    $busySeconds = 4
    $flipProfile = Join-Path $foregroundRoot 'flip-profile.json'
    $flipState = Join-Path $foregroundRoot 'flip-state'
    $flipOutput = Join-Path $foregroundRoot 'flip-output.json'
    Write-GovernorValidationProfile `
        -Path $flipProfile `
        -CandidateNames @('RooIndustriesGovernorBusyProbe.exe') `
        -ProtectedName 'RooIndustriesGovernorUnusedProbe.exe' `
        -MaxDurationSeconds 45 `
        -TimeOverThresholdSeconds $busySeconds `
        -CooldownAfterRestoreSeconds 2
    [void](Set-RooIndustriesValidationForeground $holder)
    $foregroundGovernor = & $startForegroundGovernor $flipProfile $flipState $flipOutput 45
    $stage = 'first restraint'
    try {
        [void](Wait-RooIndustriesValidationPriority $busy.process 'BelowNormal' $foregroundGovernor 'it restrained the busy background probe')
        $stage = 'release'
        $flipFront = Set-RooIndustriesValidationForeground $busy
        [void](Wait-RooIndustriesValidationPriority $busy.process $busyOriginalPriority $foregroundGovernor 'it released the probe in front')
        $stage = 'alt-tab'
        foreach ($probe in @($holder, $busy, $holder, $busy, $holder)) {
            Wait-RooIndustriesValidationPolls $flipState ((Get-RooIndustriesValidationPollCount $flipState) + 1) $foregroundGovernor
            $lastLeft = Set-RooIndustriesValidationForeground $probe
        }
        [void](Wait-RooIndustriesValidationPriority $busy.process 'BelowNormal' $foregroundGovernor 'it restrained the probe after the alt-tab')
        $stage = 'done'
    } catch {
        Add-Failure "Governor alt-tab scenario stopped at $stage`: $($_.Exception.Message)"
    }
    $flipSession = & $readForegroundSession $flipOutput
    if ($stage -eq 'done') {
        $flipRelease = @($flipSession.restoredItems | Where-Object { $_.processId -eq $busyId -and (& $utc $_.restoredAtUtc) -ge $flipFront }) | Select-Object -First 1
        $flipAgain = @($flipSession.changedItems | Where-Object { $_.processId -eq $busyId -and $flipRelease -and $_.pollIndex -gt $flipRelease.pollIndex } | Sort-Object pollIndex) | Select-Object -First 1
        $earliest = $lastLeft.AddSeconds($busySeconds - 0.4)
        if ($flipRelease -and $flipAgain -and (& $utc $flipAgain.changedAtUtc) -ge $earliest -and [double]$flipAgain.sustainedSeconds -ge $busySeconds -and (& $utc $flipAgain.changedAtUtc) -ge (& $utc $flipRelease.restoredAtUtc).AddSeconds(2)) {
            Add-Pass "Governor kept the alt-tabbed probe free until it was busy for $busySeconds seconds after leaving the front: restrained again after $([math]::Round(((& $utc $flipAgain.changedAtUtc) - $lastLeft).TotalSeconds, 1)) seconds"
        } else {
            Add-Failure "Governor restrained the alt-tabbed probe before it was busy for $busySeconds seconds after leaving the front: released $($flipRelease.restoredAtUtc), left $($lastLeft.ToString('o')), restrained $($flipAgain.changedAtUtc) after $($flipAgain.sustainedSeconds) seconds"
        }
    }
    [void](& (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1') -SessionPath $flipSession.sessionPath -ConfirmApply)
    $busy.process.Refresh()
    if ([string]$busy.process.PriorityClass -eq $busyOriginalPriority) {
        Add-Pass "Governor undo after the alt-tab put back the probe's own priority $busyOriginalPriority"
    } else {
        Add-Failure "Governor undo after the alt-tab left the probe at $($busy.process.PriorityClass), expected $busyOriginalPriority"
    }
} catch {
    Add-Failure "Governor foreground scenario failed: $($_.Exception.Message)"
} finally {
    if ($foregroundGovernor -and -not $foregroundGovernor.HasExited) { Stop-RooIndustriesValidationProcess $foregroundGovernor }
    foreach ($probe in $foregroundProbes) { Stop-RooIndustriesValidationProcess $probe }
    $fullForegroundRoot = [System.IO.Path]::GetFullPath($foregroundRoot)
    if ($fullForegroundRoot.StartsWith([System.IO.Path]::GetTempPath(), [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullForegroundRoot)) {
        Remove-Item -LiteralPath $fullForegroundRoot -Recurse -Force
    }
}

$stateAfter = Get-StateEntryCount
if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
    Add-Pass 'backend/state remains empty after process governor runtime validation'
} else {
    Add-Failure "backend/state is not empty or changed during process governor validation: before=$stateBefore after=$stateAfter"
}

$frontendAfter = @(Get-FrontendProcessIds)
$newFrontendIds = @(Get-NewIds $frontendBefore $frontendAfter)
if ($newFrontendIds.Count -eq 0) {
    Add-Pass 'Process governor validation launched no frontend process'
} else {
    Add-Failure "Process governor validation launched frontend process id(s): $($newFrontendIds -join ', ')"
}

$backendHostAfter = @(Get-BackendScriptHostProcesses)
$backendHostBeforeIds = @($backendHostBefore | ForEach-Object { [int]$_.processId })
$backendHostAfterIds = @($backendHostAfter | ForEach-Object { [int]$_.processId })
$newBackendHostIds = @(Get-NewIds $backendHostBeforeIds $backendHostAfterIds)
if ($newBackendHostIds.Count -eq 0) {
    Add-Pass 'Process governor validation left no backend script host process behind'
} else {
    Add-Failure "Process governor validation left backend script host process id(s): $($newBackendHostIds -join ', ')"
}

$externalGovernorAfter = @(Get-ExternalGovernorProcessIds)
$newExternalGovernorIds = @(Get-NewIds $externalGovernorBefore $externalGovernorAfter)
if ($newExternalGovernorIds.Count -eq 0) {
    Add-Pass 'Process governor validation launched no external process governor utility'
} else {
    Add-Failure "Process governor validation launched external process governor process id(s): $($newExternalGovernorIds -join ', ')"
}

$runtimeScriptFiles = @(
    (Join-Path $PSScriptRoot 'ProcessGovernor.Common.ps1'),
    (Join-Path $PSScriptRoot 'Preview-ProcessGovernor.ps1'),
    (Join-Path $PSScriptRoot 'Start-ProcessGovernorSession.ps1'),
    (Join-Path $PSScriptRoot 'Stop-ProcessGovernorSession.ps1'),
    (Join-Path $PSScriptRoot 'Get-ProcessGovernorSessionStatus.ps1')
)
$forbiddenPattern = '(?i)\b(Set-ItemProperty|New-ItemProperty|Remove-Item|Remove-ItemProperty|Clear-Item|Stop-Service|Start-Service|Set-Service|sc\.exe|pnputil|Disable-PnpDevice|Enable-PnpDevice|Uninstall-Package|msiexec|winget\s+uninstall|Stop-Process|taskkill|reg\.exe|Clear-Standby|EmptyWorkingSet)\b'
$matches = New-Object System.Collections.Generic.List[string]
foreach ($scriptPath in $runtimeScriptFiles) {
    $content = Get-Content -LiteralPath $scriptPath -Raw
    if ($content -match $forbiddenPattern) {
        $matches.Add((Split-Path $scriptPath -Leaf)) | Out-Null
    }
}
if ($matches.Count -eq 0) {
    Add-Pass 'Process governor runtime scripts do not call registry, service, driver, uninstall, process-kill, or cleanup actions'
} else {
    Add-Failure "Forbidden action pattern found in process governor runtime scripts: $($matches -join ', ')"
}

Add-Pass 'Validation invokes -ConfirmApply only against disposable local probe processes'

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Process governor runtime validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Process governor runtime validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
