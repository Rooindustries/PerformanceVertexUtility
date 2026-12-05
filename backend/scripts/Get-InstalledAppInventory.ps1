param(
    [switch]$IncludeWinget,
    [switch]$IncludeAllAppxUsers,
    [string]$FixtureUninstallKey='',
    [switch]$AllowFixtureExecution
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'InstalledAppIdentity.Common.ps1')
. (Join-Path $PSScriptRoot 'AppxInventory.Common.ps1')
Assert-RooIndustriesFixtureBuild @($FixtureUninstallKey, $AllowFixtureExecution)
$currentUserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($FixtureUninstallKey -and -not $AllowFixtureExecution) { throw 'Fixture storage requires AllowFixtureExecution.' }
if ($FixtureUninstallKey) { $FixtureUninstallKey = Assert-RooIndustriesFixtureKey $FixtureUninstallKey }

function Convert-ToStableId {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'unknown' }
    $id = $Value.ToLowerInvariant() -replace '[^a-z0-9]+','-'
    return $id.Trim('-')
}

function Convert-EstimatedSizeBytes {
    param([object]$EstimatedSizeKb)
    if ($null -eq $EstimatedSizeKb) { return $null }
    try { return [uint64]$EstimatedSizeKb * 1KB } catch { return $null }
}

function Get-AppRisk {
    param([string]$Name, [string]$Publisher)
    $text = (($Name + ' ' + $Publisher) -as [string]).ToLowerInvariant()
    if ($text -match 'visual c\+\+|redistributable|\.net|directx|webview2|windows desktop runtime|microsoft store|windows app runtime|graphics driver|audio driver|network driver|defender|security') { return 'advanced' }
    if ($text -match 'driver|nvidia|amd|intel|realtek|tailscale|vpn|anticheat|anti-cheat|battleye|easy anti-cheat|vanguard') { return 'medium' }
    if ($text -match 'overlay|overwolf|afterburner|rtss|uninstaller|cleanup') { return 'medium' }
    return 'low'
}

function Get-AppCategories {
    param([string]$Name, [string]$Publisher)
    $text = (($Name + ' ' + $Publisher) -as [string]).ToLowerInvariant()
    $tags = New-Object System.Collections.Generic.List[string]
    if ($text -match 'steam|battle\.net|epic games|riot|ubisoft|ea app|launcher') { $tags.Add('launcher') }
    if ($text -match 'obs|streamlabs|capture') { $tags.Add('capture') }
    if ($text -match 'discord|teamspeak|voice') { $tags.Add('voice-chat') }
    if ($text -match 'overwolf|overlay|geforce experience|nvidia app|rtss|afterburner') { $tags.Add('overlay') }
    if ($text -match 'intel|nvidia|amd|asus|realtek|samsung|logitech|razer') { $tags.Add('vendor-tool') }
    if ($text -match 'visual c\+\+|redistributable|\.net|directx|runtime|webview2') { $tags.Add('runtime') }
    if ($tags.Count -eq 0) { $tags.Add('application') }
    return @($tags.ToArray() | Select-Object -Unique)
}

function Get-StartupImpact {
    param([string]$Name, [string]$Publisher)
    $text = (($Name + ' ' + $Publisher) -as [string]).ToLowerInvariant()
    if ($text -match 'steam|epic|battle\.net|riot|discord|overwolf|teams|onedrive') { return 'high' }
    if ($text -match 'nvidia app|geforce|intel|asus|realtek|updater|launcher|overlay') { return 'medium' }
    if ($text -match 'runtime|redistributable|webview2|\.net|directx') { return 'none' }
    return 'unknown'
}

$script:VersionOnlyValues = @(
    'DisplayVersion', 'Version', 'VersionMajor', 'VersionMinor',
    'MajorVersion', 'MinorVersion', 'EstimatedSize', 'InstallDate'
)

function Get-RegistrationFingerprint {
    param([string]$Evidence)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Evidence))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Get-UninstallKeyFingerprint {
    param([Microsoft.Win32.RegistryKey]$Key)
    $values = [string[]]@(foreach ($name in $Key.GetValueNames()) {
        if ($script:VersionOnlyValues -contains $name) { continue }
        $data = $Key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        ConvertTo-Json -InputObject @($name, [string]$Key.GetValueKind($name), $data) -Depth 4 -Compress
    })
    [Array]::Sort($values, [StringComparer]::Ordinal)
    return Get-RegistrationFingerprint ($values -join "`n")
}

function Test-WindowsAppsLocation {
    param([string]$Path)
    $programs = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsApps'
    foreach ($root in @($programs, ([IO.Path]::GetPathRoot($Path) + 'WindowsApps'))) {
        if ($Path.TrimEnd('\') -ieq $root) { return $true }
        if ($Path.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

$script:AppxExternalLocations = @{}

function Get-AppxExternalPath {
    param([object]$Found)
    $path = $null
    $type = $Found.GetType()
    $direct = $type.GetProperty('EffectiveExternalPath')
    $location = $type.GetProperty('EffectiveExternalLocation')
    if ($direct) { $path = [string]$direct.GetValue($Found) }
    elseif ($location) {
        $folder = $location.GetValue($Found)
        if ($null -ne $folder) { $path = [string]$folder.GetType().GetProperty('Path').GetValue($folder) }
    }
    if ($path) { return $path }
    return $null
}

function Get-AppxExternalLocation {
    param([object]$Package, [string]$Sid)
    $user = if ($Sid -ceq $currentUserSid) { '' } else { $Sid }
    if (-not $script:AppxExternalLocations.ContainsKey($Sid)) {
        $null = [Windows.Management.Deployment.PackageManager, Windows.Management.Deployment, ContentType = WindowsRuntime]
        $script:AppxManager = [Windows.Management.Deployment.PackageManager]::new()
        $types = [Windows.Management.Deployment.PackageTypes]'Main, Framework, Resource, Bundle, Optional'
        $locations = @{}
        foreach ($found in $script:AppxManager.FindPackagesForUserWithPackageTypes($user, $types)) {
            $name = [string]$found.Id.FullName
            try { $locations[$name] = @{ path = Get-AppxExternalPath $found } }
            catch { $locations[$name] = @{ error = $_.Exception } }
        }
        $script:AppxExternalLocations[$Sid] = $locations
    }
    $name = [string]$Package.PackageFullName
    $entry = $script:AppxExternalLocations[$Sid][$name]
    if ($null -eq $entry) {
        $entry = @{ path = Get-AppxExternalPath $script:AppxManager.FindPackageForUser($user, $name) }
    }
    if ($entry.error) { throw $entry.error }
    return $entry.path
}

function Get-AppxFingerprint {
    param([object]$Package, [object]$Facts, [string]$Sid, [string]$External, [int]$Version = 2)
    $location = [string]$Package.InstallLocation
    $owned = if ($location -and -not (Test-WindowsAppsLocation $location)) { $location } else { $null }
    if ($Version -ge 2 -and $Facts.isFramework -and -not $owned -and -not $External) { return $null }
    $evidence = [ordered]@{
        name = [string]$Package.Name
        publisher = [string]$Package.Publisher
        family = [string]$Package.PackageFamilyName
        type = $Facts.packageType
        nonRemovable = $Facts.nonRemovable
        isFramework = $Facts.isFramework
        isResource = $Facts.isResource
        location = $owned
        external = if ($External) { $External } else { $null }
    }
    if ($Version -eq 1) {
        $families = foreach ($dependency in @($Facts.dependencies)) {
            $parts = ([string]$dependency) -split '_'
            $parts[0] + '_' + $parts[-1]
        }
        $evidence.dependencies = @($families | Sort-Object -Unique)
    }
    $evidence.user = $Sid
    return Get-RegistrationFingerprint (ConvertTo-Json -InputObject ([pscustomobject]$evidence) -Depth 4 -Compress)
}

function New-AppRecord {
    param([object]$Item, [string]$SourceType, [object]$Identity)
    $name = [string]$Item.DisplayName
    $publisher = if ($Item.Publisher) { [string]$Item.Publisher } else { $null }
    $risk = Get-AppRisk $name $publisher
    $isMsi = ($Item.WindowsInstaller -eq 1 -and [string]$Item.PSChildName -match '^\{[0-9a-fA-F-]{36}\}$')
    [pscustomobject]@{
        appId = $Identity.stableId
        sourceIdentity = $Identity
        displayName = $name
        publisher = $publisher
        version = if ($Item.DisplayVersion) { [string]$Item.DisplayVersion } else { $null }
        installLocation = if ($Item.InstallLocation) { [string]$Item.InstallLocation } else { $null }
        uninstallString = if ($Item.UninstallString) { [string]$Item.UninstallString } else { $null }
        quietUninstallString = if ($Item.QuietUninstallString) { [string]$Item.QuietUninstallString } else { $null }
        sourceType = if ($isMsi) { 'msi' } else { $SourceType }
        packageId = if ($Item.PSChildName) { [string]$Item.PSChildName } else { $null }
        estimatedSizeBytes = Convert-EstimatedSizeBytes $Item.EstimatedSize
        installDate = if ($Item.InstallDate) { [string]$Item.InstallDate } else { $null }
        categories = @(Get-AppCategories $name $publisher)
        risk = $risk
        protected = $false
        protectionReasons = @(if ($risk -eq 'advanced') { 'Shared runtime, driver-adjacent component, security component, or Windows dependency requiring manual review' })
        startupImpact = Get-StartupImpact $name $publisher
    }
}

$apps = New-Object System.Collections.Generic.List[object]
$sources = New-Object System.Collections.Generic.List[string]
$sourceErrors = New-Object System.Collections.Generic.List[string]
$registrations = New-Object System.Collections.Generic.List[object]
$firstVersionRegistrations = New-Object System.Collections.Generic.List[object]
$locationErrors = New-Object System.Collections.Generic.List[string]

$registryPath = 'Software\Microsoft\Windows\CurrentVersion\Uninstall'
$views = if ([Environment]::Is64BitOperatingSystem) { @('Registry64','Registry32') } else { @('Registry32') }
foreach ($hive in @(if ($FixtureUninstallKey) {'CurrentUser'} else {'LocalMachine','CurrentUser'})) {
    $hiveViews=if($hive -eq 'CurrentUser'){@('Registry32')}else{$views}
    $places=@(if ($FixtureUninstallKey) {,@('Registry32',$FixtureUninstallKey)} else {$hiveViews|ForEach-Object {,@($_,$registryPath)}})
    foreach ($place in $places) {
        $view,$path=$place
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::$hive, [Microsoft.Win32.RegistryView]::$view)
        $uninstall = $null
        try {
            $uninstall = $base.OpenSubKey($path, $false)
            if ($null -eq $uninstall) { continue }
            foreach ($keyName in $uninstall.GetSubKeyNames()) {
                $key = $uninstall.OpenSubKey($keyName, $false)
                if ($null -eq $key) { continue }
                try {
                    $record = @{PSChildName=$keyName}
                    foreach ($valueName in $key.GetValueNames()) {
                        $value = $key.GetValue($valueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                        if ($value -is [string] -and $key.GetValueKind($valueName) -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) { $value = Expand-RooIndustriesUserVariables $value }
                        $record[$valueName] = $value
                    }
                    $registration = 'registry:' + $hive + ':' + $view + ':' + $keyName
                    $fingerprint = Get-UninstallKeyFingerprint $key
                    $entry = [pscustomobject]@{ registration = $registration; fingerprint = $fingerprint }
                    $registrations.Add($entry) | Out-Null
                    $firstVersionRegistrations.Add($entry) | Out-Null
                    if ([string]::IsNullOrWhiteSpace([string]$record.DisplayName)) { continue }
                    $identity = New-RooIndustriesRegistryAppIdentity $hive $view $keyName $currentUserSid $path
                    $apps.Add((New-AppRecord ([pscustomobject]$record) 'registry' $identity)) | Out-Null
                    if (-not $sources.Contains('registry')) { $sources.Add('registry') | Out-Null }
                } finally { $key.Dispose() }
            }
        } finally { if ($null -ne $uninstall) {$uninstall.Dispose()}; $base.Dispose() }
    }
}

if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
    $appxErrors = @()
    $query=@{ErrorAction='SilentlyContinue';ErrorVariable='appxErrors';PackageTypeFilter=@('Main','Bundle','Framework')}
    if($FixtureUninstallKey){$query.Publisher='CN=RooIndustriesFixture-'+($FixtureUninstallKey -replace '^.*-')+'*'}
    if($IncludeAllAppxUsers){$query.AllUsers=$true}
    $appxItems = @(Get-AppxPackage @query)
    foreach($errorRecord in $appxErrors){$sourceErrors.Add([string]$errorRecord)}
    if ($appxItems.Count -gt 0) { $sources.Add('appx') | Out-Null }
    foreach ($pkg in $appxItems) {
        try {$facts=Get-RooIndustriesAppxFacts $pkg;$sids=if($IncludeAllAppxUsers){@(Get-RooIndustriesAppxInstalledSids $pkg)}else{@($currentUserSid)}}
        catch {$sourceErrors.Add([string]$pkg.PackageFullName+': '+$_.Exception.Message);continue}
        foreach($sid in $sids){
        try {$parent=Get-RooIndustriesAppxParentBundle $pkg $appxItems $sid -AllUsers:$IncludeAllAppxUsers}
        catch {$sourceErrors.Add($_.Exception.Message);continue}
        if($null -ne $parent){continue}
        $external=$null
        try {$external=Get-AppxExternalLocation $pkg $sid}
        catch {$locationErrors.Add([string]$pkg.PackageFullName+': '+$_.Exception.Message)}
        $scope=if($sid -ceq $currentUserSid){'current-user'}else{'registered-user'}
        $identity = New-RooIndustriesAppxIdentity $pkg.PackageFullName $pkg.PackageFamilyName $sid $scope
        $risk = Get-AppRisk $pkg.Name $pkg.Publisher
        $reviewRequired = ($risk -eq 'advanced' -or $pkg.Publisher -match 'Microsoft')
        $apps.Add([pscustomobject]@{
            appId = $identity.stableId
            sourceIdentity = $identity
            displayName = [string]$pkg.Name
            publisher = [string]$pkg.Publisher
            version = [string]$pkg.Version
            installLocation = if ($pkg.InstallLocation) { [string]$pkg.InstallLocation } else { $null }
            externalLocation = $external
            uninstallString = $null
            quietUninstallString = $null
            sourceType = 'appx'
            packageId = [string]$pkg.PackageFullName
            packageFamilyName = [string]$pkg.PackageFamilyName
            packageFacts = $facts
            estimatedSizeBytes = $null
            installDate = $null
            categories = @(Get-AppCategories $pkg.Name $pkg.Publisher)
            risk = if ($reviewRequired -and $risk -eq 'low') { 'advanced' } else { $risk }
            protected = ($facts.nonRemovable -or $facts.isFramework -or $facts.isResource)
            protectionReasons = @(if($facts.nonRemovable){'Windows marks this package as non-removable'}elseif($facts.isFramework -or $facts.isResource){'Shared package dependency'}elseif ($reviewRequired) { 'Appx package requires dependency review before removal' })
            startupImpact = Get-StartupImpact $pkg.Name $pkg.Publisher
        }) | Out-Null
        $fingerprint = Get-AppxFingerprint $pkg $facts $sid $external
        $registration = 'appx:' + [string]$pkg.PackageFamilyName + ':' + $sid
        $entry = [pscustomobject]@{ registration = $registration; fingerprint = $fingerprint }
        if ($fingerprint) { $registrations.Add($entry) | Out-Null }
        $firstPrint = Get-AppxFingerprint $pkg $facts $sid $external 1
        $first = [pscustomobject]@{ registration = $registration; fingerprint = $firstPrint }
        $firstVersionRegistrations.Add($first) | Out-Null
        }
    }
} elseif (-not $FixtureUninstallKey) {$sourceErrors.Add('The Appx inventory provider is unavailable.')}


if ($IncludeWinget -and -not $FixtureUninstallKey) {
    $winget = $null
    $installer = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1)
    if ($installer.Count -eq 1 -and $installer[0].InstallLocation) {
        $candidate = Join-Path $installer[0].InstallLocation 'winget.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $winget = $candidate }
    }
    if ($winget) {
        $sources.Add('winget') | Out-Null
        try {
            $wingetPath = [string]$winget
            $lines = @(& $wingetPath list --accept-source-agreements --disable-interactivity 2>$null)
            foreach ($line in $lines) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                if ($line -match '^\s*Name\s+Id\s+Version') { continue }
                if ($line -match '^\s*-{3,}') { continue }
                $parts = @($line.Trim() -split '\s{2,}')
                if ($parts.Count -lt 3) { continue }
                $name = $parts[0]
                $packageId = $parts[1]
                $version = $parts[2]
                $risk = Get-AppRisk $name ''
                $apps.Add([pscustomobject]@{
                    appId = 'winget:' + (Convert-ToStableId $packageId)
                    displayName = $name
                    publisher = $null
                    version = $version
                    installLocation = $null
                    uninstallString = $null
                    quietUninstallString = $null
                    sourceType = 'winget'
                    packageId = $packageId
                    estimatedSizeBytes = $null
                    installDate = $null
                    categories = @(Get-AppCategories $name '')
                    risk = $risk
                    protected = $false
                    protectionReasons = @(if ($risk -eq 'advanced') { 'Runtime or driver classification needs manual review' })
                    startupImpact = Get-StartupImpact $name ''
                }) | Out-Null
            }
        } catch {
        }
    }
}

$appArray = @($apps.ToArray() | Sort-Object appId -Unique | Sort-Object displayName, sourceType, appId)
$sources = @($sources.ToArray() + @($appArray | Select-Object -ExpandProperty sourceType) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
$summary = [pscustomobject]@{
    appCount = $appArray.Count
    normalAppCount = @($appArray | Where-Object { $_.risk -in @('safe','low') }).Count
    launcherCount = @($appArray | Where-Object { $_.categories -contains 'launcher' }).Count
    overlayCount = @($appArray | Where-Object { $_.categories -contains 'overlay' }).Count
    vendorToolCount = @($appArray | Where-Object { $_.categories -contains 'vendor-tool' }).Count
    protectedRuntimeCount = 0
    startupHeavyCount = @($appArray | Where-Object { $_.startupImpact -eq 'high' }).Count
    estimatedSizeBytes = [uint64](($appArray | Where-Object { $null -ne $_.estimatedSizeBytes } | Measure-Object estimatedSizeBytes -Sum).Sum)
}

[pscustomobject]@{
    schemaVersion = 1
    productName = 'Roo Industries Optimization Suite'
    capturedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    summary = $summary
    sources = @($sources)
    complete = ($sourceErrors.Count -eq 0)
    errors = @($sourceErrors.ToArray())
    locationErrors = @($locationErrors.ToArray())
    apps = $appArray
    registrations = @($registrations.ToArray())
    firstVersionRegistrations = @($firstVersionRegistrations.ToArray())
} | ConvertTo-Json -Depth 8
