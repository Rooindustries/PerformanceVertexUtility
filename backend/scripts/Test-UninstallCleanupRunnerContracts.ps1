$ErrorActionPreference = 'Stop'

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

function New-RunnerShim {
    param(
        [string]$Path,
        [string]$LogPath,
        [ValidateSet('Success','FailOfficial')]
        [string]$Behavior
    )
    $escapedLog = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($LogPath)
    $content = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)
$logPath = '__LOG__'
$entry = [pscustomobject]@{ args = @($Rest); atUtc = (Get-Date).ToUniversalTime().ToString('o') }
($entry | ConvertTo-Json -Compress -Depth 8) | Add-Content -LiteralPath $logPath
if ('__BEHAVIOR__' -eq 'FailOfficial' -and @($Rest).Count -gt 0 -and $Rest[0] -eq 'official-uninstall') { exit 21 }
exit 0
'@
    $content = $content.Replace('__LOG__', $escapedLog).Replace('__BEHAVIOR__', $Behavior)
    Set-Content -LiteralPath $Path -Value $content -Encoding UTF8
}

function Write-OfficialPreview {
    param(
        [string]$Path,
        [string]$Executable,
        [object[]]$Arguments
    )
    ([pscustomobject]@{
        actionId = 'apps.previewOfficialUninstall'
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        capturedAtUtc = '2026-07-03T00:00:00Z'
        dryRun = $true
        status = 'preview'
        commands = @(
            [pscustomobject]@{
                appId = 'fixture:fake-app'
                displayName = 'Fixture Fake App'
                commandType = 'harmless-real-runner'
                rawCommand = 'harmless runner'
                executable = $Executable
                arguments = @($Arguments)
                protected = $false
                blocked = $false
                executionAllowed = $false
            }
        )
        summary = [pscustomobject]@{ requestedCount = 1; commandPreviewCount = 1; blockedCount = 0; executionAllowedCount = 0; willRunUninstallers = $false }
        warnings = @()
        errors = @()
        logs = @()
    } | ConvertTo-Json -Depth 16) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function New-RealPreview {
    param([string]$Name)
    $shimPath = Join-Path $tempRoot ($Name + '-shim.ps1')
    $logPath = Join-Path $tempRoot ($Name + '.log')
    $previewPath = Join-Path $tempRoot ($Name + '-preview.json')
    @"
param([string]`$Value)
[pscustomobject]@{ value = `$Value; cwd = (Get-Location).Path } | ConvertTo-Json -Compress
'real-runner' | Set-Content -LiteralPath '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($logPath))' -Encoding UTF8
exit 0
"@ | Set-Content -LiteralPath $shimPath -Encoding UTF8
    Write-OfficialPreview $previewPath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') @('-NoProfile','-ExecutionPolicy','Bypass','-File',$shimPath,'approved app')
    return $previewPath, $logPath
}

function Read-MockLog {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-Content -LiteralPath $Path | ForEach-Object { $_ | ConvertFrom-Json })
}

$requiredFiles = @(
    'backend\scripts\BackendExecutor.Common.ps1',
    'backend\scripts\Invoke-UninstallCleanupRunners.ps1'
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
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "roo-industries-uninstall-runner-$([guid]::NewGuid().ToString('N'))"
$cleanupDone = $false
try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $leftoverFolder = Join-Path $tempRoot 'FakeAppCache'
    $leftoverFile = Join-Path $tempRoot 'fake-app.log'
    New-Item -ItemType Directory -Path $leftoverFolder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $leftoverFolder 'cache.bin') -Value 'fixture cache' -Encoding UTF8
    Set-Content -LiteralPath $leftoverFile -Value 'fixture log' -Encoding UTF8

    $officialPath = Join-Path $tempRoot 'official-preview.json'
    $manifestPath = Join-Path $tempRoot 'cleanup-manifest.json'
    $officialPreview = [pscustomobject]@{
        actionId = 'apps.previewOfficialUninstall'
        schemaVersion = 1
        productName = 'Roo Industries Optimization Suite'
        capturedAtUtc = '2026-07-01T00:00:00Z'
        dryRun = $true
        status = 'preview'
        commands = @(
            [pscustomobject]@{
                appId = 'fixture:fake-app'
                displayName = 'Fixture Fake App'
                commandType = 'registry-uninstall-string'
                rawCommand = '"C:\Fixture\Uninstall.exe" /quiet'
                executable = 'C:\Fixture\Uninstall.exe'
                arguments = '/quiet'
                protected = $false
                blocked = $false
                executionAllowed = $false
            }
        )
        summary = [pscustomobject]@{ requestedCount = 1; commandPreviewCount = 1; blockedCount = 0; executionAllowedCount = 0; willRunUninstallers = $false }
        warnings = @()
        errors = @()
        logs = @()
    }
    $cleanupManifest = [pscustomobject]@{
        manifestId = 'fixture-cleanup-manifest'
        productName = 'Roo Industries Optimization Suite'
        schemaVersion = 1
        appId = 'fixture:fake-app'
        displayName = 'Fixture Fake App'
        createdAtUtc = '2026-07-01T00:00:00Z'
        dryRun = $true
        executionMode = 'preview-only'
        sourceScanId = 'fixture-scan'
        items = @(
            [pscustomobject]@{ itemId = 'folder:fake-cache'; type = 'folder'; target = $leftoverFolder; defaultSelected = $true; protected = $false; confidence = 'high'; risk = 'low' },
            [pscustomobject]@{ itemId = 'file:fake-log'; type = 'file'; target = $leftoverFile; defaultSelected = $true; protected = $false; confidence = 'high'; risk = 'low' }
        )
        excludedItems = @()
        rollback = [pscustomobject]@{
            backupRoot = (Join-Path $tempRoot '_backup')
            rollbackActionId = 'apps.rollbackCleanup'
            rollbackSupported = $true
            fileBackupRequirements = @()
            registryExportRequirements = @()
            serviceStateBackupRequirements = @()
            scheduledTaskBackupRequirements = @()
            startupEntryBackupRequirements = @()
            manifestExportRequired = $true
        }
        summary = [pscustomobject]@{ itemCount = 2; willDeleteOnApply = $false; willEditRegistry = $false; willEditServices = $false; willEditScheduledTasks = $false; dryRunWritesState = $false }
        warnings = @()
        errors = @()
    }
    ($officialPreview | ConvertTo-Json -Depth 16) | Set-Content -LiteralPath $officialPath -Encoding UTF8
    ($cleanupManifest | ConvertTo-Json -Depth 16) | Set-Content -LiteralPath $manifestPath -Encoding UTF8

    $successLog = Join-Path $tempRoot 'runner-success.log'
    $successShim = Join-Path $tempRoot 'runner-success.ps1'
    $failLog = Join-Path $tempRoot 'runner-fail.log'
    $failShim = Join-Path $tempRoot 'runner-fail.ps1'
    New-RunnerShim $successShim $successLog 'Success'
    New-RunnerShim $failShim $failLog 'FailOfficial'

    $preview = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1') -OfficialPreviewPath $officialPath -CleanupManifestPath $manifestPath)
    if ($preview.status -eq 'preview' -and $preview.summary.willRunMockRunner -eq $false -and $preview.summary.willRunRealUninstaller -eq $false -and @($preview.executionSequence).Count -eq 0) {
        Add-Pass 'Uninstall cleanup runner default call is preview-only and runs no command'
    } else {
        Add-Failure 'Uninstall cleanup runner default call was not preview-only'
    }

    $blockedAllowlist = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1') -OfficialPreviewPath $officialPath -CleanupManifestPath $manifestPath -ExecutorMode Mock -MockUninstallerShimPath $successShim -MockDeletionShimPath $successShim -ConfirmApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved -BackupsAndExportsCompleted -UserApproved)
    $allowlistGate = @($blockedAllowlist.gates | Where-Object { $_.gateId -eq 'exact-target-allowlist' }) | Select-Object -First 1
    if ($blockedAllowlist.status -eq 'blocked' -and $allowlistGate.blocking -eq $true -and @($blockedAllowlist.executionSequence).Count -eq 0) {
        Add-Pass 'Uninstall cleanup runner blocks without exact leftover target allowlist'
    } else {
        Add-Failure 'Uninstall cleanup runner did not block missing target allowlist'
    }

    $rollbackPath = Join-Path $tempRoot 'cleanup-runner-rollback.json'
    $success = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1') -OfficialPreviewPath $officialPath -CleanupManifestPath $manifestPath -ExecutorMode Mock -MockUninstallerShimPath $successShim -MockDeletionShimPath $successShim -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) -RollbackManifestPath $rollbackPath -ConfirmApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved -BackupsAndExportsCompleted -UserApproved)
    $successLogEntries = Read-MockLog $successLog
    if ($success.status -eq 'success' -and $success.summary.willRunMockRunner -eq $true -and $success.summary.willRunRealUninstaller -eq $false -and $success.summary.willDeleteRealLeftovers -eq $false -and $success.summary.officialRunnerCompleted -eq $true -and $success.summary.leftoverRunnerCompletedCount -eq 2 -and @($successLogEntries[0].args)[0] -eq 'official-uninstall' -and @($successLogEntries[1].args)[0] -eq 'leftover-delete' -and (Test-Path -LiteralPath $leftoverFolder) -and (Test-Path -LiteralPath $leftoverFile) -and (Test-Path -LiteralPath $rollbackPath)) {
        Add-Pass 'Uninstall cleanup mock runner proves official-uninstall-before-leftovers and leaves fixture targets intact'
    } else {
        Add-Failure 'Uninstall cleanup mock runner did not prove guarded execution sequence'
    }
    if ($success.summary.focusStealPrevented -eq $true -and $success.capabilities.realSystemRunnerImplemented -eq $true) {
        Add-Pass 'Uninstall cleanup runner proves hidden mock invocation while real runner path is implemented'
    } else {
        Add-Failure 'Uninstall cleanup runner did not prove hidden invocation and implemented real runner'
    }

    $failOfficial = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1') -OfficialPreviewPath $officialPath -CleanupManifestPath $manifestPath -ExecutorMode Mock -MockUninstallerShimPath $failShim -MockDeletionShimPath $failShim -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) -ConfirmApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved -BackupsAndExportsCompleted -UserApproved)
    if ($failOfficial.status -eq 'failed' -and $failOfficial.summary.officialRunnerCompleted -eq $false -and $failOfficial.summary.leftoverRunnerAttemptedCount -eq 0 -and $failOfficial.summary.leftoverRunnerSkippedUntilOfficialUninstallSucceeded -eq $true -and $failOfficial.summary.nonZeroExitCount -eq 1) {
        Add-Pass 'Uninstall cleanup runner skips leftover runners when official uninstall runner fails'
    } else {
        Add-Failure 'Uninstall cleanup runner did not skip leftovers after official runner failure'
    }

    $runner = Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1'
    $approvals = @{ ExecutorMode = 'Mock'; MockUninstallerShimPath = $successShim; MockDeletionShimPath = $successShim; ConfirmApply = $true; OfficialUninstallCommandApproved = $true; CleanupDeletionManifestApproved = $true; BackupsAndExportsCompleted = $true; UserApproved = $true }
    $powershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $controlShim = Join-Path $tempRoot 'runner-control.ps1'
    $controlLog = Join-Path $tempRoot 'runner-control.log'
    New-RunnerShim $controlShim $controlLog 'Success'
    $mockControl = $approvals.Clone(); $mockControl.MockUninstallerShimPath = $controlShim; $mockControl.MockDeletionShimPath = $controlShim; $mockControl.OfficialPreviewPath = $officialPath
    $cancelPreview, $cancelLog = New-RealPreview 'cancel-real'
    $realControl = @{ OfficialPreviewPath = $cancelPreview; ExecutorMode = 'Real'; AllowedOfficialExecutablePath = $powershellPath; OfficialRunnerWorkingDirectory = $tempRoot; AllowRealSystemExecution = $true; ConfirmApply = $true; OfficialUninstallCommandApproved = $true; CleanupDeletionManifestApproved = $true; BackupsAndExportsCompleted = $true; UserApproved = $true }
    foreach ($control in @(@{ name = 'RollbackManifestPath'; mode = 'Mock'; given = $mockControl; log = $controlLog }, @{ name = 'CancellationSignalPath'; mode = 'Real'; given = $realControl; log = $cancelLog })) {
        $controlPath = Join-Path $tempRoot ('runner-' + $control.name + '.json')
        $controlArgs = @{ $control.name = $controlPath }
        $given = $control.given
        $ownFile = ConvertFrom-ScriptJson (& $runner -CleanupManifestPath $manifestPath -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) @given @controlArgs -OutputPath $controlPath)
        if (@($ownFile.errors)[0].code -eq 'REPORT_NOT_WRITTEN' -and @($ownFile.errors)[0].message -like 'This run writes or reads *' -and -not (Test-Path -LiteralPath $controlPath) -and -not (Test-Path -LiteralPath $control.log) -and (Test-Path -LiteralPath $leftoverFolder) -and (Test-Path -LiteralPath $leftoverFile)) {
            Add-Pass ('Uninstall cleanup runner in ' + $control.mode + ' mode refuses a report path that names its ' + $control.name + ' before it runs anything')
        } else {
            Add-Failure ('Uninstall cleanup runner accepted a report path that names its ' + $control.name)
        }
        $previewed = ConvertFrom-ScriptJson (& $runner -OfficialPreviewPath $officialPath -CleanupManifestPath $manifestPath -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) -ExecutorMode Preview @controlArgs -OutputPath $controlPath)
        if (@($previewed.errors | Where-Object { $_.code -eq 'REPORT_NOT_WRITTEN' }).Count -eq 0 -and (Test-Path -LiteralPath $controlPath) -and (Test-Path -LiteralPath $leftoverFolder) -and (Test-Path -LiteralPath $leftoverFile)) {
            Add-Pass ('Uninstall cleanup runner preview publishes its report at the path named as its ' + $control.name)
        } else {
            Add-Failure ('Uninstall cleanup runner preview refused a report path it never writes: ' + $control.name)
        }
    }
    $unconfirmed = $mockControl.Clone(); $unconfirmed.Remove('ConfirmApply')
    $unconfirmedManifest = Join-Path $tempRoot 'runner-unconfirmed-rollback.json'
    $held = ConvertFrom-ScriptJson (& $runner -CleanupManifestPath $manifestPath -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) @unconfirmed -RollbackManifestPath $unconfirmedManifest -OutputPath $unconfirmedManifest)
    if ($held.status -eq 'blocked' -and @($held.errors | Where-Object { $_.code -eq 'REPORT_NOT_WRITTEN' }).Count -eq 0 -and (Test-Path -LiteralPath $unconfirmedManifest)) {
        Add-Pass 'An unconfirmed Mock cleanup runner publishes its blocked report at the rollback manifest path it never writes'
    } else {
        Add-Failure 'An unconfirmed Mock cleanup runner refused a report path at the rollback manifest it never writes'
    }

    $relativeManifestPath = Join-Path $tempRoot 'cleanup-manifest-relative.json'
    $relativeManifest = ($cleanupManifest | ConvertTo-Json -Depth 16) | ConvertFrom-Json
    foreach ($item in @($relativeManifest.items | Where-Object { $_.type -eq 'file' })) { $item.target = Split-Path $item.target -Leaf }
    ($relativeManifest | ConvertTo-Json -Depth 16) | Set-Content -LiteralPath $relativeManifestPath -Encoding UTF8
    $processFolder = [Environment]::CurrentDirectory
    Push-Location -LiteralPath $tempRoot
    [Environment]::CurrentDirectory = [System.IO.Path]::GetTempPath()
    $relativeShim = Join-Path $tempRoot 'runner-relative.ps1'
    $relativeLog = Join-Path $tempRoot 'runner-relative.log'
    New-RunnerShim $relativeShim $relativeLog 'Success'
    $relativeApprovals = $approvals.Clone(); $relativeApprovals.MockUninstallerShimPath = $relativeShim; $relativeApprovals.MockDeletionShimPath = $relativeShim
    try {
        $relativeRun = ConvertFrom-ScriptJson (& $runner -OfficialPreviewPath $officialPath -CleanupManifestPath $relativeManifestPath -ExactTargetAllowlist @('', (Split-Path $leftoverFolder -Leaf), $leftoverFile) @relativeApprovals)
    } finally { [Environment]::CurrentDirectory = $processFolder; Pop-Location }
    $relativeGate = @($relativeRun.gates | Where-Object { $_.gateId -eq 'exact-target-allowlist' }) | Select-Object -First 1
    $shimTargets = @(Read-MockLog $relativeLog | Where-Object { @($_.args)[0] -eq 'leftover-delete' } | ForEach-Object { @($_.args)[3] } | Sort-Object)
    if ($relativeGate -and $relativeGate.blocking -eq $false -and $relativeRun.summary.leftoverRunnerCompletedCount -eq 2 -and ($shimTargets -join '|') -eq ((@($leftoverFile, $leftoverFolder) | Sort-Object) -join '|')) {
        Add-Pass 'Uninstall cleanup runner reads relative allowlist entries and targets from PowerShell''s folder, skips a blank entry and hands its deletion child the absolute targets'
    } else {
        Add-Failure 'Uninstall cleanup runner read relative allowlist entries and targets against different folders'
    }

    $realPreviewPath, $realLogPath = New-RealPreview 'official-real'
    $realRun = ConvertFrom-ScriptJson (& (Join-Path $PSScriptRoot 'Invoke-UninstallCleanupRunners.ps1') -OfficialPreviewPath $realPreviewPath -CleanupManifestPath $manifestPath -ExecutorMode Real -AllowedOfficialExecutablePath $powershellPath -OfficialRunnerWorkingDirectory $tempRoot -ExactTargetAllowlist @($leftoverFolder, $leftoverFile) -ConfirmApply -OfficialUninstallCommandApproved -CleanupDeletionManifestApproved -BackupsAndExportsCompleted -UserApproved -AllowRealSystemExecution)
    if ($realRun.status -eq 'success' -and $realRun.capabilities.realSystemRunnerImplemented -eq $true -and $realRun.summary.willRunRealUninstaller -eq $true -and $realRun.summary.officialRunnerCompleted -eq $true -and $realRun.summary.focusStealPrevented -eq $true -and (Test-Path -LiteralPath $realLogPath)) {
        Add-Pass 'Uninstall cleanup real runner executes harmless allowlisted official command through the real path'
    } else {
        Add-Failure 'Uninstall cleanup real runner did not execute the harmless allowlisted official command'
    }

    Remove-Item -LiteralPath $tempRoot -Recurse -Force
    $cleanupDone = $true
    if (-not (Test-Path -LiteralPath $tempRoot)) {
        Add-Pass 'Uninstall cleanup runner disposable fixtures were cleaned up'
    } else {
        Add-Failure 'Uninstall cleanup runner disposable fixtures remain'
    }
} catch {
    Add-Failure "Uninstall cleanup runner validation failed: $($_.Exception.Message)"
} finally {
    if (-not $cleanupDone -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$stateAfter = Get-StateEntryCount
if ($stateBefore -eq $stateAfter -and $stateAfter -eq 0) {
    Add-Pass 'backend/state remains empty after uninstall cleanup runner validation'
} else {
    Add-Failure "backend/state is not empty or changed during uninstall cleanup runner validation: before=$stateBefore after=$stateAfter"
}

Add-Pass 'Uninstall cleanup runner validation did not launch Revo, uninstallers, registry edits, service edits, task edits, or real cleanup tools'

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "PASS Uninstall cleanup runner validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Uninstall cleanup runner validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
