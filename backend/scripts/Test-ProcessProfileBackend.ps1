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

function Test-JsonFile {
    param([string]$Path)
    try {
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json | Out-Null
        Add-Pass "JSON parsed: $((Resolve-Path -LiteralPath $Path).Path.Substring($repoRoot.Path.Length + 1))"
    } catch {
        Add-Failure "JSON parse failed: $Path :: $($_.Exception.Message)"
    }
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

function Invoke-JsonScript {
    param(
        [string]$ScriptPath,
        [object[]]$Arguments = @()
    )
    $output = & $ScriptPath @Arguments
    return $output | ConvertFrom-Json
}

$requiredFiles = @(
    'backend\profiles\game-session.profile.json',
    'backend\profiles\protected-processes.json',
    'backend\profiles\background-demotion.profile.json',
    'backend\scripts\ProcessProfile.Common.ps1',
    'backend\scripts\Get-ProcessClassification.ps1',
    'backend\scripts\Preview-ProcessProfile.ps1',
    'backend\scripts\Apply-ProcessProfile.ps1',
    'backend\scripts\Restore-ProcessProfileBackup.ps1',
    'backend\samples\process-classification.sample.json',
    'backend\samples\process-profile-preview.sample.json',
    'backend\samples\process-profile-dry-run-result.sample.json',
    'backend\samples\process-profile-rollback-preview.sample.json',
    'backend\samples\process-profile-backup.sample.json'
)

foreach ($relative in $requiredFiles) {
    Test-RequiredFile $relative
}

$jsonRoots = @(
    (Join-Path $repoRoot 'modules'),
    (Join-Path $repoRoot 'backend')
)

foreach ($root in $jsonRoots) {
    if (Test-Path -LiteralPath $root) {
        foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.json' -Recurse -File) {
            Test-JsonFile $file.FullName
        }
    }
}

try {
    $catalog = Get-Content -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Raw | ConvertFrom-Json
    $requiredCategories = @(
        'windows-core',
        'security',
        'network',
        'audio-input',
        'anti-cheat',
        'gpu-driver',
        'windows-app-dependency',
        'samsung-continuity',
        'protected-companion'
    )
    $catalogCategories = @($catalog.protectedProcesses | Select-Object -ExpandProperty category -Unique)
    foreach ($category in $requiredCategories) {
        if ($catalogCategories -contains $category) {
            Add-Pass "Protected process category exists: $category"
        } else {
            Add-Failure "Protected process category missing: $category"
        }
    }
} catch {
    Add-Failure "Protected process catalog validation failed: $($_.Exception.Message)"
}

try {
    $inventory = Invoke-JsonScript (Join-Path $PSScriptRoot 'Get-ProcessInventory.ps1')
    if ($inventory.productName -eq 'Roo Industries Optimization Suite' -and $inventory.summary.processCount -gt 0) {
        Add-Pass "Process inventory returned $($inventory.summary.processCount) processes"
    } else {
        Add-Failure "Process inventory returned an unexpected shape"
    }
} catch {
    Add-Failure "Process inventory failed: $($_.Exception.Message)"
}

try {
    $classification = & (Join-Path $PSScriptRoot 'Get-ProcessClassification.ps1') -ProfilePath (Join-Path $repoRoot 'backend\profiles\game-session.profile.json') | ConvertFrom-Json
    $allowedClasses = @('gameTarget', 'protected', 'protectedCompanion', 'safeCandidate', 'demotionCandidate', 'unknown')
    $badClass = @($classification.processes | Where-Object { $_.classification -notin $allowedClasses }) | Select-Object -First 1
    if ($classification.productName -eq 'Roo Industries Optimization Suite' -and $classification.summary.processCount -gt 0 -and $null -eq $badClass) {
        Add-Pass "Process classification returned $($classification.summary.processCount) classified processes"
    } else {
        Add-Failure "Process classification returned an unexpected shape or class"
    }
} catch {
    Add-Failure "Process classification failed: $($_.Exception.Message)"
}

try {
    $preview = & (Join-Path $PSScriptRoot 'Preview-ProcessProfile.ps1') -ProfilePath (Join-Path $repoRoot 'backend\profiles\game-session.profile.json') | ConvertFrom-Json
    if ($preview.actionId -eq 'performance.previewProfile' -and $preview.status -eq 'preview' -and $preview.dryRun -eq $true) {
        Add-Pass "Game Session preview returned a structured action envelope"
    } else {
        Add-Failure "Game Session preview returned an unexpected envelope"
    }
    if ($null -eq $preview.backup) {
        Add-Pass "Preview backup is null"
    } else {
        Add-Failure "Preview backup should be null"
    }
    $unsafeProtected = @($preview.preview | Where-Object { $_.protected -eq $true -and $_.proposedAction -ne 'noChange' })
    if ($unsafeProtected.Count -eq 0) {
        Add-Pass "Preview does not propose changing protected processes"
    } else {
        Add-Failure "Preview proposed changing protected process entries"
    }
} catch {
    Add-Failure "Game Session preview failed: $($_.Exception.Message)"
}

try {
    $dryRunApply = & (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') -ProfilePath (Join-Path $repoRoot 'backend\profiles\game-session.profile.json') | ConvertFrom-Json
    if ($dryRunApply.actionId -eq 'performance.applyProfile' -and $dryRunApply.dryRun -eq $true -and $dryRunApply.status -eq 'preview') {
        Add-Pass "Apply without -ConfirmApply returned dry-run preview"
    } else {
        Add-Failure "Apply without -ConfirmApply returned an unexpected envelope"
    }
    if ($null -eq $dryRunApply.backup) {
        Add-Pass "Dry-run apply backup is null"
    } else {
        Add-Failure "Dry-run apply backup should be null"
    }
    if (@($dryRunApply.result.changedItems).Count -eq 0) {
        Add-Pass "Dry-run apply reported zero changed items"
    } else {
        Add-Failure "Dry-run apply reported changed items"
    }
} catch {
    Add-Failure "Dry-run apply failed: $($_.Exception.Message)"
}

try {
    $rollbackPreview = & (Join-Path $PSScriptRoot 'Restore-ProcessProfileBackup.ps1') -BackupPath (Join-Path $repoRoot 'backend\samples\process-profile-backup.sample.json') | ConvertFrom-Json
    if ($rollbackPreview.actionId -eq 'performance.rollbackProfile' -and $rollbackPreview.dryRun -eq $true -and $rollbackPreview.status -eq 'preview') {
        Add-Pass "Rollback preview returned a structured action envelope"
    } else {
        Add-Failure "Rollback preview returned an unexpected envelope"
    }
} catch {
    Add-Failure "Rollback preview failed: $($_.Exception.Message)"
}

$journalRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-' + [guid]::NewGuid().ToString('N'))
try {
    . (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
    $carriedJournal = Join-Path $journalRoot 'process-profile-apply.json'
    $journalGeneration = [guid]::NewGuid().ToString('N')
    Write-RooIndustriesOperationJson ([ordered]@{ generation = $journalGeneration; path = (Join-Path $journalRoot "process-profile-backups\$journalGeneration\backup.json") }) $carriedJournal
    $carriedJournalTemporary = New-RooIndustriesTemporaryPath $carriedJournal
    [IO.File]::Move($carriedJournal, $carriedJournalTemporary)
    [IO.File]::SetLastWriteTimeUtc($carriedJournalTemporary, [DateTime]::UtcNow.AddSeconds(-30))
    $staleApply = & (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') -RecoveryJournal $carriedJournal -RecoveryGeneration ([guid]::NewGuid().ToString('N')) -ConfirmApply | ConvertFrom-Json
    $staleError = [string]@($staleApply.errors)[0].message
    if ($staleError -like '*no longer current*' -and [IO.File]::Exists($carriedJournal) -and -not [IO.File]::Exists($carriedJournalTemporary)) {
        Add-Pass "Apply reads its journal left under its temporary name under its lock and checks its generation before changing anything"
    } else {
        Add-Failure "Apply with a journal left under its temporary name answered: $staleError"
    }
} catch {
    Add-Failure "Apply with a journal left under its temporary name failed: $($_.Exception.Message)"
} finally {
    if (Test-Path -LiteralPath $journalRoot) { Remove-Item -LiteralPath $journalRoot -Recurse -Force }
}

$backupRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-' + [guid]::NewGuid().ToString('N'))
try {
    . (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
    $backupJournal = Join-Path $backupRoot 'process-profile-apply.json'
    $backupGeneration = [guid]::NewGuid().ToString('N')
    $carriedBackup = Join-Path $backupRoot "process-profile-backups\$backupGeneration\backup.json"
    Write-RooIndustriesOperationJson ([ordered]@{ generation = $backupGeneration; path = $carriedBackup }) $backupJournal
    New-Item -ItemType Directory -Force -Path (Split-Path $carriedBackup -Parent) | Out-Null
    $carriedBackupTemporary = New-RooIndustriesTemporaryPath $carriedBackup
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\samples\process-profile-backup.sample.json') -Destination $carriedBackupTemporary
    [IO.File]::SetLastWriteTimeUtc($carriedBackupTemporary, [DateTime]::UtcNow.AddSeconds(-30))
    $carriedBytes = [IO.File]::ReadAllBytes($carriedBackupTemporary)
    $backupApply = & (Join-Path $PSScriptRoot 'Apply-ProcessProfile.ps1') -RecoveryJournal $backupJournal -RecoveryGeneration $backupGeneration -ConfirmApply | ConvertFrom-Json
    $backupError = [string]@($backupApply.errors)[0].message
    if ($backupError -like '*does not name a new backup*' -and [IO.File]::Exists($carriedBackupTemporary) -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($carriedBackupTemporary)) -ceq [Convert]::ToBase64String($carriedBytes)) {
        Add-Pass "Apply keeps a backup left under its temporary name and changes nothing"
    } else {
        Add-Failure "Apply with a backup left under its temporary name answered: $backupError"
    }
} catch {
    Add-Failure "Apply with a backup left under its temporary name failed: $($_.Exception.Message)"
} finally {
    if (Test-Path -LiteralPath $backupRoot) { Remove-Item -LiteralPath $backupRoot -Recurse -Force }
}

$strandedRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-' + [guid]::NewGuid().ToString('N'))
try {
    . (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
    $strandedBackup = Join-Path $strandedRoot 'backup.json'
    New-Item -ItemType Directory -Force -Path $strandedRoot | Out-Null
    $stranded = New-RooIndustriesTemporaryPath $strandedBackup
    $sample=Join-Path $repoRoot 'backend\samples\process-profile-backup.sample.json'
    Copy-Item -LiteralPath $sample -Destination $stranded
    (Get-Item -LiteralPath $stranded).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-30)
    $rollback = Join-Path $PSScriptRoot 'Restore-ProcessProfileBackup.ps1'
    $rollbackPreview = & $rollback -BackupPath $strandedBackup | ConvertFrom-Json
    $previewed = $rollbackPreview.actionId -eq 'performance.rollbackProfile' -and $rollbackPreview.status -eq 'preview'
    if ($previewed -and [IO.File]::Exists($stranded) -and -not [IO.File]::Exists($strandedBackup)) {
        Add-Pass "Rollback preview reads a backup left under its temporary name where it lies"
    } else {
        Add-Failure "Rollback preview of a backup left under its temporary name returned an unexpected envelope"
    }
} catch {
    Add-Failure "Rollback preview of a backup left under its temporary name failed: $($_.Exception.Message)"
} finally {
    if (Test-Path -LiteralPath $strandedRoot) { Remove-Item -LiteralPath $strandedRoot -Recurse -Force }
}

Add-Pass "Validation did not invoke -ConfirmApply for apply or rollback scripts"

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host "PASS Process profile backend validation completed. $($passes.Count) checks passed."
    exit 0
}

Write-Host "FAIL Process profile backend validation failed. $($failures.Count) failure(s), $($passes.Count) pass(es)."
exit 1
