param(
    [string]$InventoryPath = '',
    [string]$AppId = '',
    [string]$PolicyPath = '',
    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')

Assert-RooIndustriesFixtureBuild $PSBoundParameters 'InventoryPath','PolicyPath'
try {
    $RooIndustriesOperationFiles = { $InventoryPath, $PolicyPath }; Assert-RooIndustriesDistinctOperationPaths (& $RooIndustriesOperationFiles) $OutputPath
    $inventory = Get-RooIndustriesInstalledAppInventory $InventoryPath
    $policy = Read-RooIndustriesUninstallPolicy $PolicyPath
    $protectedCatalog = Read-RooIndustriesProtectedAppsCatalog
    $apps = New-Object System.Collections.Generic.List[object]

    foreach ($app in @(Get-RooIndustriesUninstallPropertyArray $inventory 'apps')) {
        if (-not [string]::IsNullOrWhiteSpace($AppId) -and [string](Get-RooIndustriesUninstallPropertyValue $app 'appId' '') -ne $AppId) { continue }
        $apps.Add((Get-RooIndustriesAppClassification $app $protectedCatalog $policy)) | Out-Null
    }

    if (-not [string]::IsNullOrWhiteSpace($AppId) -and $apps.Count -eq 0) {
        throw "App id not found in inventory: $AppId"
    }

    $appArray = @($apps.ToArray())
    $summary = [pscustomobject]@{
        appCount = $appArray.Count
        normalAppCount = @($appArray | Where-Object { $_.primaryClassification -eq 'normal-app' }).Count
        launcherCount = @($appArray | Where-Object { $_.primaryClassification -eq 'launcher' }).Count
        overlayCount = @($appArray | Where-Object { $_.primaryClassification -eq 'overlay' }).Count
        vendorToolCount = @($appArray | Where-Object { $_.primaryClassification -eq 'vendor-tool' }).Count
        sharedRuntimeCount = @($appArray | Where-Object { $_.primaryClassification -eq 'shared-runtime' }).Count
        driverCount = @($appArray | Where-Object { $_.primaryClassification -eq 'driver' }).Count
        securityNetworkComponentCount = @($appArray | Where-Object { $_.primaryClassification -eq 'security-network-component' }).Count
        storeWebView2Count = @($appArray | Where-Object { $_.primaryClassification -eq 'store-webview2' }).Count
        antiCheatCount = @($appArray | Where-Object { $_.primaryClassification -eq 'anti-cheat' }).Count
        obsDiscordDependencyCount = @($appArray | Where-Object { $_.primaryClassification -eq 'obs-discord-dependency' }).Count
        protectedWindowsComponentCount = @($appArray | Where-Object { $_.primaryClassification -eq 'protected-windows-component' }).Count
        protectedCount = @($appArray | Where-Object { $_.protected }).Count
        blockedByDefaultCount = @($appArray | Where-Object { $_.blockByDefault }).Count
    }

    $result = [pscustomobject]@{
        schemaVersion = 1
        productName = $script:RooIndustriesUninstallProductName
        capturedAtUtc = Get-RooIndustriesUninstallUtcStamp
        source = 'local-read-only'
        inventoryPath = if ([string]::IsNullOrWhiteSpace($InventoryPath)) { $null } else { (Resolve-RooIndustriesUninstallPath $InventoryPath $InventoryPath) }
        protectedCatalogPath = Get-RooIndustriesProtectedAppsPath
        policyPath = Get-RooIndustriesUninstallPolicyPath $PolicyPath
        summary = $summary
        apps = $appArray
    }

    Write-RooIndustriesUninstallJsonOutput $result $OutputPath
} catch {
    $result = [pscustomobject]@{
        schemaVersion = 1
        productName = $script:RooIndustriesUninstallProductName
        capturedAtUtc = Get-RooIndustriesUninstallUtcStamp
        source = 'local-read-only'
        inventoryPath = if ([string]::IsNullOrWhiteSpace($InventoryPath)) { $null } else { $InventoryPath }
        protectedCatalogPath = Get-RooIndustriesProtectedAppsPath
        policyPath = Get-RooIndustriesUninstallPolicyPath $PolicyPath
        summary = [pscustomobject]@{ appCount = 0; protectedCount = 0; blockedByDefaultCount = 0 }
        apps = @()
        errors = @((New-RooIndustriesUninstallIssue 'APP_CLASSIFICATION_FAILED' $_.Exception.Message 'error' 'apps.classification' $AppId $true 'Check the inventory and uninstall profile paths.' $null))
    }
    Write-RooIndustriesUninstallJsonOutput $result $OutputPath
    exit 1
}
