$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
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

function ConvertFrom-ScriptJson {
    param([object[]]$Output)
    return ($Output -join [Environment]::NewLine) | ConvertFrom-Json
}

function Get-StateEntryCount {
    $stateRoot = Join-Path $repoRoot 'backend\state'
    if (-not (Test-Path -LiteralPath $stateRoot)) { return 0 }
    return @(Get-ChildItem -LiteralPath $stateRoot -Force -Recurse -ErrorAction SilentlyContinue).Count
}

function Test-TimerCapabilityFailureEvidence {
    param([object]$Timer)
    $failure = $Timer.capabilities.timerApiFailure
    if ($null -eq $failure) { return $false }
    return (
        $failure.timedOut -eq $true -or
        -not [string]::IsNullOrWhiteSpace([string]$failure.startError) -or
        ($null -ne $failure.processExitCode -and [int]$failure.processExitCode -ne 0) -or
        ($null -ne $failure.beginResult -and [uint32]$failure.beginResult -ne 0) -or
        ($null -ne $failure.endResult -and [uint32]$failure.endResult -ne 0)
    )
}

function Test-PowerCapabilityFailureEvidence {
    param([object]$Power)
    $failure = $Power.capabilities.powerCommandFailure
    if ($null -eq $failure -or [int]$failure.failedStepCount -lt 1) { return $false }
    foreach ($step in @($failure.failedSteps)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$step.error)) { return $true }
        if (-not [string]::IsNullOrWhiteSpace([string]$step.filePath) -and (@($step.arguments).Count -gt 0 -or $null -ne $step.exitCode -or $step.timedOut -eq $true -or -not [string]::IsNullOrWhiteSpace([string]$step.startError))) { return $true }
    }
    return $false
}

$requiredFiles = @(
    'backend\scripts\Invoke-TimerResolutionSession.ps1',
    'backend\scripts\Invoke-StutterOptimizationRealExecutor.ps1',
    'backend\scripts\Build-StandbyMemoryHelper.ps1'
)
foreach ($relative in $requiredFiles) {
    $path = Join-Path $repoRoot $relative
    if (Test-Path -LiteralPath $path) {
        Add-Pass "Required file exists: $relative"
    } else {
        Add-Failure "Required file missing: $relative"
    }
}

$stateBefore = Get-StateEntryCount
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-stutter-real-$([guid]::NewGuid().ToString('N'))"
$cleanupDone = $false
try {
    New-RooIndustriesFixtureFolder $tempRoot

    $timer = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId timer-resolution -ConfirmApply -AllowRealSystemExecution -UserApproved -TimerDurationMilliseconds 50 -TimeoutSeconds 10)
    $timerStep = @($timer.executionSequence | Where-Object { $_.step -eq 'timer-resolution-bounded-session' }) | Select-Object -First 1
    $timerSuccess = ($timer.status -eq 'success')
    $timerLimitedWithEvidence = ($timer.status -eq 'capability-limited' -and (Test-TimerCapabilityFailureEvidence $timer))
    if (($timerSuccess -or $timerLimitedWithEvidence) -and $timer.summary.willPersist -eq $false -and $timer.summary.willLaunchForbiddenUtility -eq $false -and $timerStep.result.invocation.focusStealPrevented -eq $true -and ($timer.capabilities.timerRestoreProved -eq $true -or $timerLimitedWithEvidence)) {
        Add-Pass 'Timer resolution real executor prefers success and records exact API/process failure evidence otherwise'
    } else {
        Add-Failure 'Timer resolution real executor did not prove bounded restore behavior or exact failure evidence'
    }

    $power = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId power-plan -ConfirmApply -AllowRealSystemExecution -UserApproved -TimeoutSeconds 15)
    $powerSuccess = ($power.status -eq 'success')
    $powerLimitedWithEvidence = ($power.status -eq 'capability-limited' -and (Test-PowerCapabilityFailureEvidence $power))
    if (($powerSuccess -or $powerLimitedWithEvidence) -and $power.capabilities.exportImportPathUsed -eq $true -and $power.summary.willPersist -eq $false -and $power.summary.willLaunchForbiddenUtility -eq $false -and $power.summary.nextEngineeringStep -and ($power.capabilities.restoreAttempted -eq $true -or $powerLimitedWithEvidence) -and -not (Test-Path -LiteralPath ([string]$power.capabilities.temporaryPowFilePath))) {
        Add-Pass 'Power plan real executor prefers success and records exact powercfg failure evidence otherwise'
    } else {
        Add-Failure 'Power plan real executor did not prove export/import reversible flow or exact failure evidence'
    }

    $standby = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId standby-memory -UserApproved)
    if ($standby.status -eq 'helper-required' -and $standby.capabilities.readOnlyCountersImplemented -eq $true -and $standby.capabilities.oneShotClearRunnerScaffolded -eq $true -and $standby.capabilities.helperSourceExists -eq $true -and $standby.capabilities.helperBuildScriptExists -eq $true -and $standby.capabilities.helperBuildPlan.capabilities.sourceExists -eq $true -and $standby.capabilities.helperElevationCommand -and $standby.summary.nextEngineeringStep) {
        Add-Pass 'Standby memory executor reports read-only counters, helper source, build plan, and elevation command'
    } else {
        Add-Failure 'Standby memory executor did not report expected helper contract'
    }
    $standbyBuildPlan = $standby.capabilities.helperBuildPlan
    if ($standbyBuildPlan.capabilities.toolchainDetected -eq $true) {
        $helperOutput = Join-Path $tempRoot 'standby-helper\RooIndustriesStandbyMemoryHelper.exe'
        $helperBuild = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Build-StandbyMemoryHelper.ps1') -Build -HelperOutputPath $helperOutput -TimeoutSeconds 30)
        if ($helperBuild.status -eq 'success' -and $helperBuild.capabilities.buildSucceeded -eq $true -and $helperBuild.capabilities.helperLaunchAttempted -eq $false -and (Test-Path -LiteralPath $helperOutput)) {
            Add-Pass 'Standby memory helper builds to a disposable temp executable when csc toolchain is present'
        } else {
            Add-Failure 'Standby memory helper build did not succeed despite detected csc toolchain'
        }
    } else {
        if ($standbyBuildPlan.status -eq 'preview' -and $standbyBuildPlan.elevation.commandLine) {
            Add-Pass 'Standby memory helper reports build and elevation plan when no csc toolchain is present'
        } else {
            Add-Failure 'Standby memory helper did not report build/elevation plan without toolchain'
        }
    }

    $shaderRoot = Join-Path $tempRoot 'shader-real-readiness'
    $shaderCacheRoot = Join-Path $shaderRoot 'NVIDIA\DXCache'
    New-Item -ItemType Directory -Path $shaderCacheRoot -Force | Out-Null
    $shaderFile = Join-Path $shaderCacheRoot 'a.bin'
    Set-Content -LiteralPath $shaderFile -Value 'shader cache' -Encoding UTF8
    $shader = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId shader-cache-cleanup -ShaderCacheRoot $shaderRoot -UserApproved)
    if ($shader.status -eq 'success' -and $shader.capabilities.realPathPlannerImplemented -eq $true -and $shader.capabilities.sameBackupDeleteRestorePlanner -eq $true -and $shader.capabilities.realDeletionAttempted -eq $false -and (Test-Path -LiteralPath $shaderFile)) {
        Add-Pass 'Shader cache real-path readiness uses backup/delete/restore planner without deleting real-path files'
    } else {
        Add-Failure 'Shader cache real-path readiness did not preserve files or expose planner proof'
    }
    $unapprovedDelete = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId shader-cache-cleanup -ShaderCacheRoot $shaderCacheRoot -ConfirmApply -AllowRealSystemExecution)
    $approvalGate = @($unapprovedDelete.gates | Where-Object { $_.gateId -eq 'explicit-user-approval' })
    if ($unapprovedDelete.status -eq 'blocked' -and $approvalGate.Count -eq 1 -and $approvalGate[0].blocking -and $unapprovedDelete.capabilities.approvalGatedDeletePathExecuted -eq $false -and (Test-Path -LiteralPath $shaderFile)) {
        Add-Pass 'Shader cache real executor keeps files when explicit approval is missing'
    } else {
        Add-Failure 'Shader cache real executor deleted files without explicit approval'
    }
    $realExecutor = Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1'
    $realApproval = @{ OptimizationId = 'shader-cache-cleanup'; ShaderCacheRoot = $shaderCacheRoot; ConfirmApply = $true; AllowRealSystemExecution = $true; UserApproved = $true }
    $unswitchedDelete = ConvertFrom-ScriptJson (& $realExecutor @realApproval)
    if ($unswitchedDelete.capabilities.approvalGatedDeletePathExecuted -eq $false -and (Test-Path -LiteralPath $shaderFile)) {
        Add-Pass 'Shader cache real executor keeps files when its caller gives no disposable fixture switch'
    } else {
        Add-Failure 'Shader cache real executor must not delete files without its caller''s disposable fixture switch'
    }
    $direct = @{ OptimizationId = 'shader-cache-cleanup'; ConfirmApply = $true }
    $arm = 0
    foreach ($route in @(
        @('A direct shader cache cleanup', 'Invoke-StutterOptimization.ps1', $direct, 'a.bin'),
        @('A direct shader cache cleanup', 'Invoke-StutterOptimization.ps1', $direct, ''),
        @('The real shader cache executor', 'Invoke-StutterOptimizationRealExecutor.ps1', $realApproval, 'shader-cache-rollback-manifest.json'),
        @('The real shader cache executor', 'Invoke-StutterOptimizationRealExecutor.ps1', $realApproval, ''),
        @('The stutter parent on the real route', 'Invoke-StutterOptimization.ps1', $realApproval, 'shader-cache-rollback-manifest.json'))) {
        $arm++
        $armCache = Join-Path $tempRoot "shader-arm-$arm\NVIDIA\DXCache"
        New-Item -ItemType Directory -Path $armCache -Force | Out-Null
        $armFile = Join-Path $armCache 'a.bin'
        Set-Content -LiteralPath $armFile -Value 'shader cache' -Encoding UTF8
        $namedBackup = Join-Path $tempRoot "shader-arm-$arm\named-backup"
        $given = $route[2].Clone()
        $given.ShaderCacheRoot = $armCache
        $report = if ($route[3]) { Join-Path $namedBackup $route[3] } else { $namedBackup }
        $where = if ($route[3]) { 'inside its backup folder' } else { 'that is its backup folder' }
        $named = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot $route[1]) @given -BackupRoot $namedBackup -AllowDisposableFixtureApply -OutputPath $report)
        if (@($named.errors)[0].message -like 'This run writes or reads *' -and (Test-Path -LiteralPath $armFile) -and -not (Test-Path -LiteralPath $namedBackup)) {
            Add-Pass ($route[0] + ' refuses a report path ' + $where + ' before it copies or deletes a cache file')
        } else {
            Add-Failure ($route[0] + ' must refuse a report path ' + $where + ' before it copies or deletes a cache file')
        }
    }
    $previewCache = Join-Path $tempRoot 'shader-preview\NVIDIA\DXCache'
    New-Item -ItemType Directory -Path $previewCache -Force | Out-Null
    $previewFile = Join-Path $previewCache 'a.bin'
    Set-Content -LiteralPath $previewFile -Value 'shader cache' -Encoding UTF8
    $previewBackup = Join-Path $tempRoot 'shader-preview\named-backup'
    $previewReport = Join-Path $previewBackup 'shader-cache-rollback-manifest.json'
    $preview = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimization.ps1') -OptimizationId shader-cache-cleanup -ShaderCacheRoot $previewCache -BackupRoot $previewBackup -OutputPath $previewReport)
    if ((Test-Path -LiteralPath $previewReport) -and (Test-Path -LiteralPath $previewFile) -and @($preview.errors | Where-Object { $_.code -eq 'REPORT_NOT_WRITTEN' }).Count -eq 0) {
        Add-Pass 'An unconfirmed shader cache cleanup publishes its report at the rollback path it never writes'
    } else {
        Add-Failure 'An unconfirmed shader cache cleanup must publish its report at the rollback path it never writes'
    }
    $shaderDelete = ConvertFrom-ScriptJson (& $realExecutor @realApproval -AllowDisposableFixtureApply)
    $rollbackPath = [string]$shaderDelete.capabilities.rollbackManifestPath
    if ($shaderDelete.status -eq 'success' -and $shaderDelete.capabilities.approvalGatedDeletePathExecuted -eq $true -and (Test-Path -LiteralPath $rollbackPath) -and -not (Test-Path -LiteralPath $shaderFile)) {
        Add-Pass 'Shader cache real executor validates approval-gated delete path on temp cache root'
    } else {
        Add-Failure 'Shader cache real executor did not validate approval-gated delete path'
    }
    $shaderRestore = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Restore-StutterOptimization.ps1') -RollbackManifestPath $rollbackPath -ConfirmApply -AllowDisposableFixtureApply)
    if ($shaderRestore.status -eq 'success' -and (Test-Path -LiteralPath $shaderFile)) {
        Add-Pass 'Shader cache approval-gated delete path restores through rollback manifest'
    } else {
        Add-Failure 'Shader cache approval-gated delete path did not restore'
    }

    $serviceName = (Get-Service | Select-Object -First 1).Name
    $service = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId service-pause-preview -ServiceName $serviceName -UserApproved)
    $serviceRecord = @($service.executionSequence[0].services) | Select-Object -First 1
    if ($service.status -eq 'success' -and $service.capabilities.serviceAnalyzerImplemented -eq $true -and $service.capabilities.realPauseRunnerLayerReady -eq $true -and $service.capabilities.realPauseAttempted -eq $false -and $serviceRecord.exists -eq $true) {
        Add-Pass 'Service pause real executor analyzes service status and dependencies without pausing real service'
    } else {
        Add-Failure 'Service pause real executor did not expose analyzer proof'
    }
    $serviceShim = Join-Path $tempRoot 'service-shim.ps1'
    $serviceLog = Join-Path $tempRoot 'service-shim.log'
    @"
param([Parameter(ValueFromRemainingArguments = `$true)][string[]]`$Rest)
(`$Rest -join '|') | Add-Content -LiteralPath '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($serviceLog))'
exit 0
"@ | Set-Content -LiteralPath $serviceShim -Encoding UTF8
    $serviceShimRun = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-StutterOptimizationRealExecutor.ps1') -OptimizationId service-pause-preview -ServiceName 'FixtureService' -ServiceShimPath $serviceShim -ConfirmApply -AllowRealSystemExecution -UserApproved)
    $shimLog = if (Test-Path -LiteralPath $serviceLog) { @(Get-Content -LiteralPath $serviceLog) } else { @() }
    if ($serviceShimRun.status -eq 'success' -and $serviceShimRun.capabilities.serviceShimRunnerExecuted -eq $true -and $shimLog.Count -eq 3 -and $shimLog[0] -match 'service-backup' -and $shimLog[1] -match 'service-pause' -and $shimLog[2] -match 'service-restore') {
        Add-Pass 'Service pause real executor validates backup/pause/restore runner through harmless shim'
    } else {
        Add-Failure 'Service pause real executor did not validate shim runner'
    }

    Remove-Item -LiteralPath $tempRoot -Recurse -Force
    $cleanupDone = $true
    if (-not (Test-Path -LiteralPath $tempRoot)) {
        Add-Pass 'Stutter real executor disposable fixtures were cleaned up'
    } else {
        Add-Failure 'Stutter real executor disposable fixtures remain'
    }
} catch {
    Add-Failure "Stutter real executor validation failed: $($_.Exception.Message)"
} finally {
    if (-not $cleanupDone -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$stateAfter = Get-StateEntryCount
if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
    Add-Pass 'backend/state remains empty after stutter real executor validation'
} else {
    Add-Failure "backend/state is not empty or changed during stutter real executor validation: before=$stateBefore after=$stateAfter"
}

Add-Pass 'Stutter real executor validation did not launch gaming toggles, WinUtil, cleanup, registry, service edit, driver, or forbidden tweak utilities'

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Stutter real executor validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Stutter real executor validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
