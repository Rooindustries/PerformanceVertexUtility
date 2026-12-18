param(
    [string]$ScanPath = '',
    [string]$AppId = '',
    [string]$InventoryPath = '',
    [string[]]$ItemId = @(),
    [switch]$IncludeNonDefault,
    [string]$PolicyPath = '',
    [string]$OutputPath = '',
    [string]$FixtureDataRoot = '',
    [switch]$AllowFixtureExecution
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'FullLanguage.Common.ps1')

. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')

function Get-ScanResult {
    param(
        [string]$ScanPath,
        [string]$AppId,
        [string]$InventoryPath
    )
    if (-not [string]::IsNullOrWhiteSpace($ScanPath)) {
        return Read-RooIndustriesUninstallJsonFile (Resolve-RooIndustriesUninstallPath $ScanPath $ScanPath)
    }
    if ([string]::IsNullOrWhiteSpace($AppId)) {
        throw 'Either -ScanPath or -AppId is required.'
    }
    $args = @{ AppId = $AppId }
    if (-not [string]::IsNullOrWhiteSpace($InventoryPath)) { $args['InventoryPath'] = $InventoryPath }
    $output = & (Join-Path $PSScriptRoot 'Preview-LeftoverScan.ps1') @args
    return $output | ConvertFrom-Json
}

function Test-ItemIncluded {
    param(
        [object]$Item,
        [string[]]$ItemIds,
        [bool]$IncludeNonDefault
    )
    if ([bool](Get-RooIndustriesUninstallPropertyValue $Item 'protected' $false)) { return $false }
    if ($ItemIds.Count -gt 0) {
        return ($ItemIds -contains [string](Get-RooIndustriesUninstallPropertyValue $Item 'itemId' ''))
    }
    if ($IncludeNonDefault) { return $true }
    return [bool](Get-RooIndustriesUninstallPropertyValue $Item 'defaultSelected' $false)
}

function New-BackupRequirement {
    param(
        [object]$Item,
        [string]$Mode
    )
    return [pscustomobject]@{
        itemId = [string](Get-RooIndustriesUninstallPropertyValue $Item 'itemId' '')
        type = [string](Get-RooIndustriesUninstallPropertyValue $Item 'type' '')
        target = [string](Get-RooIndustriesUninstallPropertyValue $Item 'target' '')
        mode = $Mode
        required = $true
        completed = $false
        previewOnly = $true
    }
}

$currentStep = 'Validate fixture execution'
$currentItem = $null
try {
    if ($FixtureDataRoot -and -not $AllowFixtureExecution) { throw 'Fixture storage requires AllowFixtureExecution.' }
    $currentStep = 'Read uninstall policy'
    $policy = Read-RooIndustriesUninstallPolicy $PolicyPath
    $currentStep = 'Read leftover scan'
    $scan = Get-ScanResult $ScanPath $AppId $InventoryPath
    $currentStep = 'Initialize selected and excluded items'
    $selected = New-Object System.Collections.Generic.List[object]
    $excluded = New-Object System.Collections.Generic.List[object]
    $currentStep = 'Select scan items'
    foreach ($item in @(Get-RooIndustriesUninstallPropertyArray $scan 'items')) {
        $currentItem = $item
        if (Test-ItemIncluded $item $ItemId ([bool]$IncludeNonDefault)) {
            $selected.Add($item) | Out-Null
        } else {
            $excluded.Add([pscustomobject]@{
                itemId = [string](Get-RooIndustriesUninstallPropertyValue $item 'itemId' '')
                target = [string](Get-RooIndustriesUninstallPropertyValue $item 'target' '')
                reason = if ([bool](Get-RooIndustriesUninstallPropertyValue $item 'protected' $false)) { 'Shared runtime. Leave it alone unless you approve a dedicated runtime cleanup.' } else { 'Left out until you approve the cleanup.' }
            }) | Out-Null
        }
        $currentItem = $null
    }
    $currentItem = $null

    $currentStep = 'Validate fixture root'
    $dataRoot = if ($FixtureDataRoot) { Assert-RooIndustriesBulkFixtureRoot $FixtureDataRoot } else { '' }
    $fixtureOwner = Get-RooIndustriesFixtureOwner $dataRoot
    if ($fixtureOwner) {
        $inFixture = New-Object System.Collections.Generic.List[object]
        foreach ($item in @($selected.ToArray())) {
            if ($item.type -notin @('file','folder') -or $fixtureOwner.Equals((Get-RooIndustriesFixtureOwner ([string]$item.target)), [StringComparison]::OrdinalIgnoreCase)) { $inFixture.Add($item) | Out-Null }
            else { $excluded.Add([pscustomobject]@{ itemId = [string]$item.itemId; target = [string]$item.target; reason = 'Left out because it sits outside this test fixture.' }) | Out-Null }
        }
        $selected = $inFixture
    }
    $currentStep = 'Build file target list'
    $fileTargets = @($selected.ToArray() | Where-Object { $_.type -in @('file','folder') } | ForEach-Object { [string]$_.target })
    $currentStep = 'Check cleanup exclusions'
    Assert-RooIndustriesCleanupExclusions $fileTargets -DataRoot $dataRoot
    $currentStep = 'Initialize backup requirements'
    $fileBackups = New-Object System.Collections.Generic.List[object]
    $registryExports = New-Object System.Collections.Generic.List[object]
    $serviceBackups = New-Object System.Collections.Generic.List[object]
    $taskBackups = New-Object System.Collections.Generic.List[object]
    $startupBackups = New-Object System.Collections.Generic.List[object]

    $currentStep = 'Build backup requirements'
    foreach ($item in @($selected.ToArray())) {
        $currentItem = $item
        switch ([string](Get-RooIndustriesUninstallPropertyValue $item 'type' '')) {
            'file' { $fileBackups.Add((New-BackupRequirement $item 'copy-before-delete')) | Out-Null }
            'folder' { $fileBackups.Add((New-BackupRequirement $item 'copy-before-delete')) | Out-Null }
            'registryKey' { $registryExports.Add((New-BackupRequirement $item 'reg-export-before-delete')) | Out-Null }
            'registryValue' { $registryExports.Add((New-BackupRequirement $item 'reg-export-before-delete')) | Out-Null }
            'service' { $serviceBackups.Add((New-BackupRequirement $item 'service-cim-state-export')) | Out-Null }
            'scheduledTask' { $taskBackups.Add((New-BackupRequirement $item 'scheduled-task-export')) | Out-Null }
            'startupEntry' { $startupBackups.Add((New-BackupRequirement $item 'startup-registry-export')) | Out-Null }
        }
        $currentItem = $null
    }
    $currentItem = $null

    $currentStep = 'Build cleanup manifest'
    $manifestId = 'cleanup-manifest-preview-' + (ConvertTo-RooIndustriesStableId ([string](Get-RooIndustriesUninstallPropertyValue $scan 'appId' $AppId))) + '-' + (Get-RooIndustriesUninstallFileStamp)
    $backupRoot = [string](Get-RooIndustriesUninstallPropertyValue (Get-RooIndustriesUninstallPropertyValue $policy 'cleanupDeletion' $null) 'backupRoot' 'C:\ProgramData\RooIndustriesOptimizationSuite\backups\cleanup')
    $manifest = [pscustomobject]@{
        manifestId = $manifestId
        productName = $script:RooIndustriesUninstallProductName
        schemaVersion = 1
        appId = [string](Get-RooIndustriesUninstallPropertyValue $scan 'appId' $AppId)
        displayName = [string](Get-RooIndustriesUninstallPropertyValue $scan 'displayName' '')
        createdAtUtc = Get-RooIndustriesUninstallUtcStamp
        dryRun = $true
        executionMode = 'preview-only'
        sourceScanId = [string](Get-RooIndustriesUninstallPropertyValue $scan 'scanId' '')
        items = @($selected.ToArray())
        excludedItems = @($excluded.ToArray())
        rollback = [pscustomobject]@{
            backupRoot = (Join-Path $backupRoot $manifestId)
            rollbackActionId = [string](Get-RooIndustriesUninstallPropertyValue (Get-RooIndustriesUninstallPropertyValue $policy 'cleanupDeletion' $null) 'rollbackActionId' 'apps.rollbackCleanup')
            rollbackSupported = $true
            restorePoint = [pscustomobject]@{
                requiredBeforeFutureApply = $true
                created = $false
                previewOnly = $true
            }
            fileBackupRequirements = @($fileBackups.ToArray())
            registryExportRequirements = @($registryExports.ToArray())
            serviceStateBackupRequirements = @($serviceBackups.ToArray())
            scheduledTaskBackupRequirements = @($taskBackups.ToArray())
            startupEntryBackupRequirements = @($startupBackups.ToArray())
            manifestExportRequired = $true
        }
        summary = [pscustomobject]@{
            itemCount = $selected.Count
            excludedCount = $excluded.Count
            lowRiskCount = @($selected.ToArray() | Where-Object { $_.risk -eq 'low' }).Count
            mediumRiskCount = @($selected.ToArray() | Where-Object { $_.risk -eq 'medium' }).Count
            highRiskCount = @($selected.ToArray() | Where-Object { $_.risk -eq 'high' }).Count
            protectedCount = @($selected.ToArray() | Where-Object { $_.protected }).Count
            highConfidenceCount = @($selected.ToArray() | Where-Object { $_.confidence -eq 'high' }).Count
            mediumConfidenceCount = @($selected.ToArray() | Where-Object { $_.confidence -eq 'medium' }).Count
            requiresElevation = $true
            confirmationRequired = $true
            willDeleteOnApply = $false
            willEditRegistry = $false
            willEditServices = $false
            willEditScheduledTasks = $false
            dryRunWritesState = $false
        }
        warnings = @((New-RooIndustriesUninstallIssue 'CLEANUP_MANIFEST_PREVIEW_ONLY' 'Delete plan is review-only. No files, folders, registry keys, services, tasks, or startup entries were changed.' 'info' 'apps.cleanupManifest' ([string](Get-RooIndustriesUninstallPropertyValue $scan 'appId' $AppId)) $false 'Review the backup and restore-point plan before approving cleanup.' $null))
        errors = @()
    }

    $currentStep = 'Write cleanup manifest'
    Write-RooIndustriesUninstallJsonOutput $manifest $OutputPath
} catch {
    $failure = $_
    $exception = $null
    $exceptionType = 'unknown'
    $exceptionMessage = ''
    $invocation = $null
    $scriptLeaf = 'unknown'
    $scriptLine = 0
    $itemId = $null
    $target = $null
    if ($null -ne $failure) { $exception = $failure.Exception }
    if ($null -ne $exception) {
        $exceptionType = [string]$exception.GetType().FullName
        $exceptionMessage = [string]$exception.Message
    }
    if ($null -ne $failure) { $invocation = $failure.InvocationInfo }
    if ($null -ne $invocation) {
        $sourcePath = [string]$invocation.ScriptName
        if (-not $sourcePath -and $null -ne $invocation.MyCommand) {
            $sourcePath = [string]$invocation.MyCommand.Name
        }
        if ($sourcePath) {
            $sourceParts = $sourcePath -split '[\\/]'
            $scriptLeaf = [string]$sourceParts[$sourceParts.Length - 1]
        }
        $scriptLine = [int]$invocation.ScriptLineNumber
    }
    if ($null -ne $currentItem) {
        $itemId = [string](Get-RooIndustriesUninstallPropertyValue $currentItem 'itemId' '')
        $target = [string](Get-RooIndustriesUninstallPropertyValue $currentItem 'target' '')
    }
    $innerExceptions = New-Object System.Collections.Generic.List[object]
    $inner = if ($null -ne $exception) { $exception.InnerException } else { $null }
    while ($null -ne $inner) {
        $innerType = [string]$inner.GetType().FullName
        $innerMessage = [string]$inner.Message
        $innerExceptions.Add([pscustomobject]@{ type = $innerType; message = $innerMessage })
        $inner = $inner.InnerException
    }
    $messageParts = New-Object System.Collections.Generic.List[string]
    $messageParts.Add('Exception type: ' + $exceptionType)
    $messageParts.Add('Exception message: ' + $exceptionMessage)
    if ($innerExceptions.Count -gt 0) {
        $innerMessages = @($innerExceptions | ForEach-Object { $_.type + ': ' + $_.message })
        $messageParts.Add('Inner exceptions: ' + [string]::Join('; ', $innerMessages))
    }
    $messageParts.Add('Step: ' + [string]$currentStep)
    $messageParts.Add('Source: ' + $scriptLeaf + ':' + [string]$scriptLine)
    if ($null -ne $currentItem) {
        $messageParts.Add('Item: itemId=' + [string]$itemId + ', target=' + [string]$target)
    }
    $diagnosticMessage = [string]::Join('; ', $messageParts.ToArray())
    $issueTarget = if ($target) { $target } else { $AppId }
    $details = [pscustomobject]@{
        exceptionType = $exceptionType
        exceptionMessage = $exceptionMessage
        innerExceptions = @($innerExceptions.ToArray())
        step = [string]$currentStep
        script = $scriptLeaf
        line = $scriptLine
        itemId = $itemId
        target = $target
    }
    $issueArguments = @{
        Code = 'CLEANUP_MANIFEST_PREVIEW_FAILED'
        Message = $diagnosticMessage
        Severity = 'error'
        Source = 'apps.cleanupManifest'
        Target = $issueTarget
        Blocking = $true
        RecommendedAction = 'Check the leftover scan path or selected app id.'
        Details = $details
    }
    $errorIssue = New-RooIndustriesUninstallIssue @issueArguments
    $manifest = [pscustomobject]@{
        manifestId = 'cleanup-manifest-preview-' + (Get-RooIndustriesUninstallFileStamp)
        productName = $script:RooIndustriesUninstallProductName
        schemaVersion = 1
        appId = $AppId
        createdAtUtc = Get-RooIndustriesUninstallUtcStamp
        dryRun = $true
        executionMode = 'preview-only'
        items = @()
        excludedItems = @()
        rollback = [pscustomobject]@{
            rollbackSupported = $true
            fileBackupRequirements = @()
            registryExportRequirements = @()
            serviceStateBackupRequirements = @()
            scheduledTaskBackupRequirements = @()
            startupEntryBackupRequirements = @()
        }
        summary = [pscustomobject]@{ itemCount = 0; willDeleteOnApply = $false; dryRunWritesState = $false }
        warnings = @()
        errors = @($errorIssue)
    }
    Write-RooIndustriesUninstallJsonOutput $manifest $OutputPath
    exit 1
}
