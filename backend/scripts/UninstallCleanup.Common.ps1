. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
$script:RooIndustriesUninstallProductName = 'Roo Industries Optimization Suite'

function Get-RooIndustriesUninstallUtcStamp {
    return (Get-Date).ToUniversalTime().ToString('o')
}

function Get-RooIndustriesUninstallFileStamp {
    return (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
}

function ConvertTo-RooIndustriesStableId {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'unknown' }
    $id = $Value.ToLowerInvariant() -replace '[^a-z0-9]+','-'
    return $id.Trim('-')
}

function Resolve-RooIndustriesUninstallPath {
    param(
        [string]$Path,
        [string]$DefaultPath
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return [System.IO.Path]::GetFullPath($DefaultPath)
    }
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location) $Path))
}

function Get-RooIndustriesFinalPath {
    param([string]$Path)
    $handle = $null
    try {
        if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return $null }
        if (-not ('RooIndustries.FinalPathName' -as [type])) {
            Add-Type -Namespace RooIndustries -Name FinalPathName -ErrorAction Stop -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string path, uint desiredAccess, uint shareMode, System.IntPtr securityAttributes, uint creationDisposition, uint flagsAndAttributes, System.IntPtr templateFile);
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
public static extern uint GetFinalPathNameByHandleW(Microsoft.Win32.SafeHandles.SafeFileHandle handle, System.Text.StringBuilder path, uint length, uint flags);
'@
        }
        $fullPath = (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName
        $handle = [RooIndustries.FinalPathName]::CreateFileW($fullPath, 0, 7, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
        if ($null -eq $handle -or $handle.IsInvalid) { return $null }
        $buffer = New-Object System.Text.StringBuilder 512
        while ($true) {
            $length = [RooIndustries.FinalPathName]::GetFinalPathNameByHandleW($handle, $buffer, [uint32]$buffer.Capacity, 0)
            if ($length -eq 0) { return $null }
            if ($length -lt $buffer.Capacity) { break }
            $buffer.Capacity = [int]$length + 1
        }
        $finalPath = $buffer.ToString()
        if ($finalPath.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { $finalPath = '\\' + $finalPath.Substring(8) }
        elseif ($finalPath.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) { $finalPath = $finalPath.Substring(4) }
        return $finalPath.TrimEnd('\')
    } catch {
        return $null
    } finally {
        if ($null -ne $handle) { $handle.Dispose() }
    }
}

function Get-RooIndustriesLongPath {
    param([string]$Path)
    $long = Get-RooIndustriesFinalPath $Path
    try {
        if ($null -eq $long -and $Path -match '^(?:[A-Za-z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+(?:[\\/]|$))') {
            $current = [System.IO.Path]::GetFullPath($Path)
            if ($current.Length -gt 3) { $current = $current.TrimEnd('\') }
            $tail = ''
            while ($null -eq $long) {
                $parent = [System.IO.Path]::GetDirectoryName($current)
                if ([string]::IsNullOrEmpty($parent)) { break }
                $tail = '\' + [System.IO.Path]::GetFileName($current) + $tail
                $current = $parent
                $final = Get-RooIndustriesFinalPath $current
                if ($final) { $long = $final + $tail }
            }
        }
    } catch { }
    if ($long -match '^[A-Za-z]:$') { $long += '\' }
    return $long
}

function Read-RooIndustriesUninstallJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "JSON file not found: $Path"
    }
    $text = Read-RooIndustriesSharedText $Path
    if ([string]::IsNullOrWhiteSpace($text)) { throw "JSON file is empty: $Path" }
    return $text | ConvertFrom-Json
}

function Write-RooIndustriesCleanupJournal {
    param([object]$Value, [string]$Path)
    Write-RooIndustriesOperationJson $Value $Path
}

function Test-RooIndustriesCleanupPathWithin {
    param([string]$Path, [string]$Root)
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Root)) { return $false }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $parent = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    return ($full.Equals($parent, [System.StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($parent + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase))
}

function Join-RooIndustriesCleanupEntryPath {
    param([string]$Root, [string]$Relative)
    if (-not $Relative) { return $Root }
    $path = Join-Path $Root $Relative
    if (-not (Test-RooIndustriesCleanupPathWithin $path $Root)) { throw "A cleanup entry escaped its saved folder: $path" }
    return $path
}

function Test-RooIndustriesCleanupSameFile {
    param([string]$Left, [string]$Right)
    if (-not (Test-Path -LiteralPath $Left -PathType Leaf) -or -not (Test-Path -LiteralPath $Right -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $Left -Force).Length -ne (Get-Item -LiteralPath $Right -Force).Length) { return $false }
    return (Get-FileHash -LiteralPath $Left -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $Right -Algorithm SHA256).Hash
}

function Get-RooIndustriesCleanupRestoreConflicts {
    param([string]$Source, [string]$Target, [string]$Type, [string]$FixtureOwner='', [string]$BackupOwner=$FixtureOwner)
    if ($FixtureOwner) { Assert-RooIndustriesFixtureEntry $BackupOwner @($Source); Assert-RooIndustriesFixtureEntry $FixtureOwner @($Target) }
    if ($Type -eq 'file') {
        if (Test-Path -LiteralPath $Target -PathType Container) {
            [pscustomobject]@{ target = $Target; reason = 'A folder now exists where this file was.' }
        } elseif ((Test-Path -LiteralPath $Target -PathType Leaf) -and -not (Test-RooIndustriesCleanupSameFile $Source $Target)) {
            [pscustomobject]@{ target = $Target; reason = 'This file changed after cleanup.' }
        }
    } elseif ($Type -eq 'folder') {
        if (Test-Path -LiteralPath $Target -PathType Leaf) {
            [pscustomobject]@{ target = $Target; reason = 'A file now exists where this folder was.' }
            return
        }
        $sourceRoot = [IO.Path]::GetFullPath($Source).TrimEnd('\', '/')
        foreach ($child in Get-ChildItem -LiteralPath $Source -Force -Recurse:(!$FixtureOwner)) {
            $relative = $child.FullName.Substring($sourceRoot.Length).TrimStart('\', '/')
            $destination = Join-Path $Target $relative
            if ($FixtureOwner -and $child.PSIsContainer) { Get-RooIndustriesCleanupRestoreConflicts $child.FullName $destination 'folder' $FixtureOwner $BackupOwner; continue }
            if ($FixtureOwner) { Assert-RooIndustriesFixtureEntry $BackupOwner @($child.FullName); Assert-RooIndustriesFixtureEntry $FixtureOwner @($destination) }
            if ($child.PSIsContainer) {
                if (Test-Path -LiteralPath $destination -PathType Leaf) {
                    [pscustomobject]@{ target = $destination; reason = 'A file now exists where this folder was.' }
                }
            } else {
                Get-RooIndustriesCleanupRestoreConflicts $child.FullName $destination 'file'
            }
        }
    }
}

function Copy-RooIndustriesCleanupRestoreTree {
    param([string]$Source, [string]$Target, [string]$FixtureOwner='', [string]$BackupOwner=$FixtureOwner)
    if ((Test-RooIndustriesCleanupReparsePath $Source) -or (Test-RooIndustriesCleanupReparsePath $Target)) { throw 'Restore encountered a reparse path.' }
    if (Test-Path -LiteralPath $Target -PathType Leaf) { throw "Restore target changed after cleanup: $Target" }
    $alreadyPresent = Test-Path -LiteralPath $Target -PathType Container
    Ensure-RooIndustriesUninstallDirectory $Target
    foreach ($child in Get-ChildItem -LiteralPath $Source -Force) {
        if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Restore encountered a reparse path.' }
        $destination = Join-Path $Target $child.Name
        if ($FixtureOwner) { Assert-RooIndustriesFixtureEntry $BackupOwner @($child.FullName); Assert-RooIndustriesFixtureEntry $FixtureOwner @($destination) }
        if ($child.PSIsContainer) {
            if (-not (Copy-RooIndustriesCleanupRestoreTree $child.FullName $destination $FixtureOwner $BackupOwner)) { $alreadyPresent = $false }
        } else {
            if (Test-RooIndustriesCleanupReparsePath $destination) { throw 'Restore encountered a reparse path.' }
            if (Test-Path -LiteralPath $destination) {
                if (-not (Test-RooIndustriesCleanupSameFile $child.FullName $destination)) { throw "Restore target changed after cleanup: $destination" }
            } else {
                [IO.File]::Copy($child.FullName, $destination, $false)
                $alreadyPresent = $false
            }
        }
    }
    return $alreadyPresent
}

function Ensure-RooIndustriesUninstallDirectory {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Write-RooIndustriesUninstallJsonOutput {
    param(
        [object]$Value,
        [string]$OutputPath
    )
    $json = $Value | ConvertTo-Json -Depth 32
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        $resolved = Resolve-RooIndustriesUninstallPath $OutputPath (Join-Path (Get-Location) $OutputPath)
        Ensure-RooIndustriesUninstallDirectory (Split-Path $resolved -Parent)
        $json | Set-Content -LiteralPath $resolved -Encoding UTF8
    }
    return $json
}

function Get-RooIndustriesUninstallArray {
    param([object]$Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function Get-RooIndustriesUninstallPropertyArray {
    param(
        [object]$Object,
        [string]$Name
    )
    if ($null -eq $Object) { return @() }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return @() }
    return @(Get-RooIndustriesUninstallArray $prop.Value)
}

function Get-RooIndustriesUninstallPropertyValue {
    param(
        [object]$Object,
        [string]$Name,
        [object]$DefaultValue = $null
    )
    if ($null -eq $Object) { return $DefaultValue }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $DefaultValue }
    if ($null -eq $prop.Value) { return $DefaultValue }
    return $prop.Value
}

function New-RooIndustriesUninstallIssue {
    param(
        [string]$Code,
        [string]$Message,
        [string]$Severity = 'warning',
        [string]$Source = 'apps.uninstallCleanup',
        [string]$Target = $null,
        [bool]$Blocking = $false,
        [string]$RecommendedAction = $null,
        [object]$Details = $null
    )
    return [pscustomobject]@{
        code = $Code
        message = $Message
        severity = $Severity
        source = $Source
        target = $Target
        blocking = $Blocking
        recommendedAction = $RecommendedAction
        details = $Details
    }
}

function New-RooIndustriesUninstallLog {
    param(
        [string]$Message,
        [string]$Level = 'info'
    )
    return [pscustomobject]@{
        timestampUtc = Get-RooIndustriesUninstallUtcStamp
        level = $Level
        message = $Message
    }
}

function Get-RooIndustriesUninstallPolicyPath {
    param([string]$PolicyPath)
    return Resolve-RooIndustriesUninstallPath $PolicyPath (Join-Path $PSScriptRoot '..\uninstall\uninstall-policy.json')
}

function Get-RooIndustriesProtectedAppsPath {
    param([string]$ProtectedAppsPath)
    return Resolve-RooIndustriesUninstallPath $ProtectedAppsPath (Join-Path $PSScriptRoot '..\uninstall\protected-apps.json')
}

function Get-RooIndustriesLeftoverRulesPath {
    param([string]$RulesPath)
    return Resolve-RooIndustriesUninstallPath $RulesPath (Join-Path $PSScriptRoot '..\uninstall\leftover-scan-rules.json')
}

function Read-RooIndustriesUninstallPolicy {
    param([string]$PolicyPath)
    return Read-RooIndustriesUninstallJsonFile (Get-RooIndustriesUninstallPolicyPath $PolicyPath)
}

function Read-RooIndustriesProtectedAppsCatalog {
    param([string]$ProtectedAppsPath)
    return Read-RooIndustriesUninstallJsonFile (Get-RooIndustriesProtectedAppsPath $ProtectedAppsPath)
}

function Read-RooIndustriesLeftoverRules {
    param([string]$RulesPath)
    return Read-RooIndustriesUninstallJsonFile (Get-RooIndustriesLeftoverRulesPath $RulesPath)
}

function Test-RooIndustriesPatternMatch {
    param(
        [string]$Value,
        [object[]]$Patterns
    )
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    foreach ($pattern in @(Get-RooIndustriesUninstallArray $Patterns)) {
        $p = [string]$pattern
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ($Value -like $p) { return $true }
    }
    return $false
}

function Test-RooIndustriesAnyExactOrPatternMatch {
    param(
        [string]$Value,
        [object[]]$Patterns
    )
    return Test-RooIndustriesPatternMatch $Value $Patterns
}

function Test-RooIndustriesAnyCategoryMatch {
    param(
        [object]$App,
        [object[]]$Tags
    )
    $categories = @(Get-RooIndustriesUninstallPropertyArray $App 'categories')
    foreach ($tag in @(Get-RooIndustriesUninstallArray $Tags)) {
        foreach ($category in $categories) {
            if ([string]$category -ieq [string]$tag) { return $true }
        }
    }
    return $false
}

function Test-RooIndustriesAppMatch {
    param(
        [object]$App,
        [object]$Match
    )
    if ($null -eq $App -or $null -eq $Match) { return $false }

    $hasPrimarySelector = $false
    $primaryMatched = $false
    $publisherMatched = $false
    $displayName = [string](Get-RooIndustriesUninstallPropertyValue $App 'displayName' '')
    $publisher = [string](Get-RooIndustriesUninstallPropertyValue $App 'publisher' '')
    $packageId = [string](Get-RooIndustriesUninstallPropertyValue $App 'packageId' '')
    $sourceType = [string](Get-RooIndustriesUninstallPropertyValue $App 'sourceType' '')

    $displayNamePatterns = Get-RooIndustriesUninstallPropertyArray $Match 'displayNamePatterns'
    if ($displayNamePatterns.Count -gt 0) {
        $hasPrimarySelector = $true
        if (Test-RooIndustriesAnyExactOrPatternMatch $displayName $displayNamePatterns) { $primaryMatched = $true }
    }

    $publisherPatterns = Get-RooIndustriesUninstallPropertyArray $Match 'publisherPatterns'
    if ($publisherPatterns.Count -gt 0) {
        if (Test-RooIndustriesAnyExactOrPatternMatch $publisher $publisherPatterns) { $publisherMatched = $true }
    }

    $packageIdPatterns = Get-RooIndustriesUninstallPropertyArray $Match 'packageIdPatterns'
    if ($packageIdPatterns.Count -gt 0) {
        $hasPrimarySelector = $true
        if ((Test-RooIndustriesAnyExactOrPatternMatch $packageId $packageIdPatterns) -or
            (Test-RooIndustriesAnyExactOrPatternMatch ([string](Get-RooIndustriesUninstallPropertyValue $App 'packageFamilyName' '')) $packageIdPatterns)) { $primaryMatched = $true }
    }

    $sourceTypes = Get-RooIndustriesUninstallPropertyArray $Match 'sourceTypes'
    if ($sourceTypes.Count -gt 0) {
        $hasPrimarySelector = $true
        foreach ($candidate in $sourceTypes) {
            if ($sourceType -ieq [string]$candidate) { $primaryMatched = $true }
        }
    }

    $categoryTags = Get-RooIndustriesUninstallPropertyArray $Match 'categoryTags'
    if ($categoryTags.Count -gt 0) {
        $hasPrimarySelector = $true
        if (Test-RooIndustriesAnyCategoryMatch $App $categoryTags) { $primaryMatched = $true }
    }

    if ($hasPrimarySelector) {
        if (-not $primaryMatched) { return $false }
        if ($publisherPatterns.Count -gt 0 -and -not $publisherMatched) { return $false }
        return $true
    }

    if ($publisherPatterns.Count -gt 0) { return $publisherMatched }
    return $false
}

function Get-RooIndustriesInstalledAppInventory {
    param([string]$InventoryPath,[switch]$IncludeAllAppxUsers,[string]$FixtureUninstallKey='',[switch]$AllowFixtureExecution)
    if ($FixtureUninstallKey -and -not $AllowFixtureExecution) { throw 'Fixture storage requires AllowFixtureExecution.' }
    if ($FixtureUninstallKey) { $FixtureUninstallKey = Assert-RooIndustriesFixtureKey $FixtureUninstallKey }
    if (-not [string]::IsNullOrWhiteSpace($InventoryPath)) {
        $resolved = Resolve-RooIndustriesUninstallPath $InventoryPath $InventoryPath
        return Read-RooIndustriesUninstallJsonFile $resolved
    }
    $output = & (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') -IncludeAllAppxUsers:$IncludeAllAppxUsers -FixtureUninstallKey $FixtureUninstallKey -AllowFixtureExecution:$AllowFixtureExecution
    return $output | ConvertFrom-Json
}

function Find-RooIndustriesInstalledApp {
    param(
        [object]$Inventory,
        [string]$AppId
    )
    $matches=@(Get-RooIndustriesUninstallPropertyArray $Inventory 'apps' | Where-Object { [string](Get-RooIndustriesUninstallPropertyValue $_ 'appId' '') -eq $AppId })
    if($matches.Count -gt 1){throw "Inventory contains multiple records for app ID $AppId. Refresh inventory before selecting a removal target."}
    if($matches.Count -eq 1){return $matches[0]}
    return $null
}

function Get-RooIndustriesProtectedAppMatches {
    param(
        [object]$App,
        [object]$ProtectedCatalog
    )
    $matches = New-Object System.Collections.Generic.List[object]
    foreach ($item in @(Get-RooIndustriesUninstallPropertyArray $ProtectedCatalog 'protectedApps')) {
        if (Test-RooIndustriesAppMatch $App (Get-RooIndustriesUninstallPropertyValue $item 'match' $null)) {
            $matches.Add($item) | Out-Null
        }
    }
    return @($matches.ToArray())
}

function Get-RooIndustriesDerivedAppType {
    param([object]$App)
    $name = [string](Get-RooIndustriesUninstallPropertyValue $App 'displayName' '')
    $publisher = [string](Get-RooIndustriesUninstallPropertyValue $App 'publisher' '')
    $packageId = [string](Get-RooIndustriesUninstallPropertyValue $App 'packageId' '')
    $sourceType = [string](Get-RooIndustriesUninstallPropertyValue $App 'sourceType' '')
    $text = ($name + ' ' + $publisher + ' ' + $packageId).ToLowerInvariant()
    $categories = @(Get-RooIndustriesUninstallPropertyArray $App 'categories' | ForEach-Object { ([string]$_).ToLowerInvariant() })

    if ($text -match 'easy anti-cheat|easyanticheat|battleye|battl[e]?eye|vanguard|faceit') { return 'anti-cheat' }
    if ($text -match 'defender|security|firewall|tailscale|wireguard|openvpn|zerotier|vpn|network driver|wi-fi driver|ethernet driver') { return 'security-network-component' }
    if ($text -match 'webview2|microsoft store|gaming services|xbox|windows app runtime|vclibs|ui\.xaml') { return 'store-webview2' }
    if ($sourceType -eq 'appx' -and $publisher -match 'Microsoft') { return 'windows-component' }
    if ($text -match 'visual c\+\+|redistributable|microsoft \.net|\.net runtime|asp\.net|windows desktop runtime|directx|\bruntime\b') { return 'shared-runtime' }
    if ($text -match 'driver.*support assistant|support assistant|updater|update-helper') { return 'vendor-tool' }
    if ($text -match 'graphics driver|display driver|audio driver|bluetooth driver|chipset driver|realtek|nvidia.*driver|amd.*driver|intel.*driver') { return 'driver' }
    if ($text -match 'obs studio|discord' -or $categories -contains 'stream-companion' -or $categories -contains 'target-scenario') { return 'obs-discord-dependency' }
    if ($categories -contains 'overlay' -or $text -match 'overwolf|overlay|rtss|rivatuner|afterburner|nvidia app|geforce experience') { return 'overlay' }
    if ($categories -contains 'launcher' -or $text -match 'steam|battle\.net|epic games launcher|riot client|ubisoft connect|ea app|launcher') { return 'launcher' }
    if ($categories -contains 'vendor-tool' -or $text -match 'asus|armoury|intel driver.*support assistant|logitech|razer|samsung|corsair|steelseries') { return 'vendor-tool' }
    return 'normal-app'
}

function Get-RooIndustriesAppTypeRank {
    param([string]$AppType)
    switch ($AppType) {
        'normal-app' { return 0 }
        'launcher' { return 1 }
        'overlay' { return 1 }
        'vendor-tool' { return 1 }
        'windows-component' { return 2 }
        'protected-windows-component' { return 2 }
        'shared-runtime' { return 3 }
        'driver' { return 3 }
        'security-network-component' { return 3 }
        'store-webview2' { return 4 }
        'anti-cheat' { return 4 }
        'obs-discord-dependency' { return 4 }
        default { return 0 }
    }
}

function Get-RooIndustriesRiskRank {
    param([string]$Risk)
    switch ($Risk) {
        'safe' { return 0 }
        'low' { return 1 }
        'medium' { return 2 }
        'high' { return 3 }
        'advanced' { return 4 }
        'protected' { return 4 }
        default { return 2 }
    }
}

function Select-RooIndustriesHigherRisk {
    param(
        [string]$Left,
        [string]$Right
    )
    if ((Get-RooIndustriesRiskRank $Right) -gt (Get-RooIndustriesRiskRank $Left)) { return $Right }
    return $Left
}

function Get-RooIndustriesAppClassification {
    param(
        [object]$App,
        [object]$ProtectedCatalog,
        [object]$Policy
    )
    $appType = Get-RooIndustriesDerivedAppType $App
    $protectedMatches = @(Get-RooIndustriesProtectedAppMatches $App $ProtectedCatalog)
    $risk = [string](Get-RooIndustriesUninstallPropertyValue $App 'risk' 'low')
    if ([string]::IsNullOrWhiteSpace($risk)) { $risk = 'low' }
    $reviewRequired = [bool](Get-RooIndustriesUninstallPropertyValue $App 'protected' $false)
    $protected = $false
    $blockByDefault = $false
    $reasonCodes = New-Object System.Collections.Generic.List[string]
    $reasons = New-Object System.Collections.Generic.List[string]
    $matchedRuleIds = New-Object System.Collections.Generic.List[string]
    $recommendedAction = 'Eligible for uninstall queue preview. Official uninstall must be reviewed before any future execution.'

    foreach ($reason in @(Get-RooIndustriesUninstallPropertyArray $App 'protectionReasons')) {
        if (-not [string]::IsNullOrWhiteSpace([string]$reason)) { $reasons.Add([string]$reason) | Out-Null }
    }

    foreach ($match in $protectedMatches) {
        $reviewRequired = $true
        $matchRisk = [string](Get-RooIndustriesUninstallPropertyValue $match 'risk' 'advanced')
        if ($matchRisk -eq 'protected') { $matchRisk = 'advanced' }
        $risk = Select-RooIndustriesHigherRisk $risk $matchRisk
        $matchedRuleIds.Add([string](Get-RooIndustriesUninstallPropertyValue $match 'itemId' '')) | Out-Null
        $reasons.Add([string](Get-RooIndustriesUninstallPropertyValue $match 'reason' 'Manual review required by uninstall catalog.')) | Out-Null
        $matchedAppType = [string](Get-RooIndustriesUninstallPropertyValue $match 'appType' $appType)
        if ((Get-RooIndustriesAppTypeRank $matchedAppType) -ge (Get-RooIndustriesAppTypeRank $appType)) {
            $appType = $matchedAppType
        }
    }

    if ($reviewRequired) {
        if ($risk -eq 'protected') { $risk = 'advanced' }
        $recommendedAction = 'Needs manual review before apply. Queue preview can still show the route and cleanup list.'
    }

    if ($protectedMatches.Count -gt 0) {
        $reasonCodes.Add('MANUAL_REVIEW_CATALOG_MATCH') | Out-Null
    }
    if ($reviewRequired -and $reasonCodes.Count -eq 0) {
        $reasonCodes.Add('INVENTORY_REVIEW_REQUIRED') | Out-Null
    }
    if ($reasonCodes.Count -eq 0) {
        $reasonCodes.Add('APP_CLASSIFIED') | Out-Null
    }

    return [pscustomobject]@{
        appId = [string](Get-RooIndustriesUninstallPropertyValue $App 'appId' '')
        displayName = [string](Get-RooIndustriesUninstallPropertyValue $App 'displayName' '')
        publisher = Get-RooIndustriesUninstallPropertyValue $App 'publisher' $null
        sourceType = [string](Get-RooIndustriesUninstallPropertyValue $App 'sourceType' '')
        packageId = Get-RooIndustriesUninstallPropertyValue $App 'packageId' $null
        categories = @(Get-RooIndustriesUninstallPropertyArray $App 'categories')
        primaryClassification = $appType
        risk = $risk
        protected = $false
        blockByDefault = $blockByDefault
        reviewRequired = $reviewRequired
        matchedProtectedRuleIds = @($matchedRuleIds.ToArray() | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
        reasonCodes = @($reasonCodes.ToArray() | Select-Object -Unique)
        protectionReasons = @($reasons.ToArray() | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
        recommendedAction = $recommendedAction
        uninstallSafety = [pscustomobject]@{
            officialUninstallPreviewOnly = $true
            queueAllowedByDefault = $true
            leftoverDeletionPreviewOnly = $true
            confirmedExecutionEnabled = $false
        }
    }
}

function Get-RooIndustriesMsiUninstallArguments {
    param([guid]$ProductCode,[switch]$Quiet)
    $code = $ProductCode.ToString('B').ToUpperInvariant()
    if ($Quiet) { return "/x $code /qn /norestart" }
    return "/x $code /norestart"
}

function Get-RooIndustriesUninstallCommandLine {
    param([string]$Executable, [string]$Arguments)
    return '"' + $Executable + '"' + $(if ($Arguments) { ' ' + $Arguments } else { '' })
}

function Get-RooIndustriesReviewedUninstallCommandLine {
    param([string]$Executable, [string]$Arguments)
    try {
        if ([string]::IsNullOrWhiteSpace($Executable) -or -not [IO.Path]::IsPathRooted($Executable)) { return $null }
        return Get-RooIndustriesUninstallCommandLine ([IO.Path]::GetFullPath($Executable)) $Arguments
    } catch { return $null }
}

function Get-RooIndustriesUninstallExecutableFacts {
    param([string]$Executable)
    try {
        if ([string]::IsNullOrWhiteSpace($Executable) -or -not [IO.Path]::IsPathRooted($Executable)) { return [pscustomobject]@{ state = 'unresolved'; sha256 = $null } }
        $full = [IO.Path]::GetFullPath($Executable)
        if (-not [IO.File]::Exists($full)) { return [pscustomobject]@{ state = 'missing'; sha256 = $null } }
        return [pscustomobject]@{ state = 'present'; sha256 = (Get-FileHash -LiteralPath $full -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant() }
    } catch { return [pscustomobject]@{ state = 'unreadable'; sha256 = $null } }
}

function Get-RooIndustriesReviewedUninstallExecutableHash {
    param([string]$Executable)
    return (Get-RooIndustriesUninstallExecutableFacts $Executable).sha256
}

function Split-RooIndustriesUninstallCommandLine {
    param([string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return [pscustomobject]@{ executable = $null; arguments = $null; rawCommand = $null }
    }
    $trimmed = $CommandLine.Trim()
    $executable = $trimmed
    $arguments = ''
    if ($trimmed.StartsWith('"')) {
        $end = $trimmed.IndexOf('"', 1)
        if ($end -gt 0) {
            $executable = $trimmed.Substring(1, $end - 1)
            $arguments = $trimmed.Substring($end + 1).Trim()
        }
    } else {
        $firstSpace = $trimmed.IndexOf(' ')
        if ($firstSpace -gt 0) {
            $executable = $trimmed.Substring(0, $firstSpace)
            $arguments = $trimmed.Substring($firstSpace + 1).Trim()
        }
    }
    return [pscustomobject]@{
        executable = $executable
        arguments = if ([string]::IsNullOrWhiteSpace($arguments)) { $null } else { $arguments }
        rawCommand = $trimmed
    }
}

function Resolve-RooIndustriesUninstallCommandLine {
    param([string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    $trimmed = $CommandLine.Trim()
    if ($trimmed.StartsWith('"')) {
        $parsed = Split-RooIndustriesUninstallCommandLine $trimmed
        $candidates = @([pscustomobject]@{ path = [string]$parsed.executable; arguments = [string]$parsed.arguments })
    } else {
        $candidates = @()
        $index = 0
        while ($index -le $trimmed.Length) {
            $space = $trimmed.IndexOf(' ', $index)
            if ($space -lt 0) { $space = $trimmed.Length }
            $candidates += [pscustomobject]@{ path = $trimmed.Substring(0, $space); arguments = $trimmed.Substring($space).Trim() }
            $index = $space + 1
        }
    }
    foreach ($candidate in $candidates) {
        $path = Expand-RooIndustriesUserVariables $candidate.path
        try {
            if ([IO.Path]::GetExtension($path) -eq '') { $path += '.exe' }
            if ([IO.Path]::IsPathRooted($path) -and [IO.File]::Exists($path)) {
                return [pscustomobject]@{ executable = [IO.Path]::GetFullPath($path); arguments = if ([string]::IsNullOrWhiteSpace($candidate.arguments)) { $null } else { $candidate.arguments } }
            }
        } catch [ArgumentException] { }
    }
    return $null
}

function Resolve-RooIndustriesEnvironmentPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    return Expand-RooIndustriesUserVariables $Path
}

function Test-RooIndustriesProtectedPath {
    param(
        [string]$Path,
        [object]$Rules
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $true }
    $expandedPath = Resolve-RooIndustriesEnvironmentPath $Path
    $longPath = Get-RooIndustriesLongPath $expandedPath
    foreach ($item in @(Get-RooIndustriesUninstallPropertyArray $Rules 'protectedPaths')) {
        $pattern = Resolve-RooIndustriesEnvironmentPath ([string](Get-RooIndustriesUninstallPropertyValue $item 'pathPattern' ''))
        if (-not [string]::IsNullOrWhiteSpace($pattern) -and ($expandedPath -like $pattern -or ($longPath -and $longPath -like $pattern))) { return $true }
    }
    return $false
}

function New-RooIndustriesLeftoverItem {
    param(
        [string]$ItemId,
        [string]$Type,
        [string]$Target,
        [string[]]$MatchedBy,
        [string]$Confidence,
        [string]$Risk,
        [bool]$DefaultSelected,
        [bool]$Protected,
        [string]$Reason,
        [object]$Metadata = $null
    )
    return [pscustomobject]@{
        itemId = $ItemId
        type = $Type
        target = $Target
        matchedBy = @(Get-RooIndustriesUninstallArray $MatchedBy)
        confidence = $Confidence
        risk = $Risk
        defaultSelected = ($DefaultSelected -and -not $Protected)
        protected = $Protected
        reason = $Reason
        metadata = $Metadata
    }
}
function Assert-RooIndustriesBulkFixtureRoot {
    param([string]$Root)
    $full=[IO.Path]::GetFullPath($Root)
    if (-not (Test-RooIndustriesFixturePath $full -Recurse)) {
        throw 'Fixture execution requires a marked test fixture folder beneath the user temp folder, without reparse paths.'
    }
    return $full
}

function Assert-RooIndustriesCleanupExclusions {
    param([string[]]$Targets,[string]$DataRoot='',[string]$CheckedTreeOwner='')
    if(@($Targets).Count -eq 0){return}
    $fixtureDataRoot = ''
    $owner=Get-RooIndustriesFixtureOwner $DataRoot
    if(-not $DataRoot){$DataRoot=Get-RooIndustriesLocalDataRoot -Protected}
    elseif($owner){
        foreach($target in $Targets){
            $targetOwner=Get-RooIndustriesFixtureOwner $target
            if(-not $targetOwner){throw 'Cleanup targets for a test fixture must stay in a test fixture folder.'}
            if(-not $owner.Equals($targetOwner,[StringComparison]::OrdinalIgnoreCase)){throw 'Cleanup targets and exclusions must belong to the same test fixture.'}
            if(-not $owner.Equals($CheckedTreeOwner,[StringComparison]::OrdinalIgnoreCase) -and (Test-RooIndustriesCleanupReparsePath $target -Recurse -FixtureOwner $owner)){throw 'A cleanup folder contains a link or could not be checked.'}
        }
        $fixtureDataRoot = $DataRoot
    }
    $policy=Join-Path $DataRoot 'cleanup-exclusions.json'
    try {Get-Item -LiteralPath $policy -Force -ErrorAction Stop|Out-Null}
    catch [System.Management.Automation.ItemNotFoundException] {return}
    $saved=$null
    try {$saved=Read-RooIndustriesSharedText $policy|ConvertFrom-Json} catch {$saved=$null}
    if($null -ne $saved -and $saved.schemaVersion -eq 1 -and $null -ne $saved.owner -and [string]$saved.owner.userSid -ceq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -and [string]$saved.owner.machine -ieq $env:COMPUTERNAME -and $null -ne $saved.exclusions -and $null -ne $saved.exclusions.paths -and $null -ne $saved.exclusions.registry -and @($saved.exclusions.paths).Count -eq 0 -and @($saved.exclusions.registry).Count -eq 0){return}
    $checkArguments = @{
        Action = 'Check'
        FileTarget = $Targets
        FixtureDataRoot = $fixtureDataRoot
    }
    & (Join-Path $PSScriptRoot 'Invoke-CleanupExclusions.ps1') @checkArguments|Out-Null
}
