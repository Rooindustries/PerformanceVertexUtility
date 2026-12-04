$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'InstalledAppIdentity.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallOutcome.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
function Assert([bool]$Condition,[string]$Message) {if(-not $Condition){throw $Message}; Write-Host "PASS $Message"}
function Read-Result($Lines) {return ($Lines -join [Environment]::NewLine)|ConvertFrom-Json}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-app-identities-'+[guid]::NewGuid().ToString('N'))
$registered=$false
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    $dotnet=if($env:ROO_INDUSTRIES_DOTNET_EXE){$env:ROO_INDUSTRIES_DOTNET_EXE}else{'dotnet.exe'}
    $scripts=New-RooIndustriesTestBackend (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) (Join-Path $root 'app') $dotnet
    $identities=@(
        (New-RooIndustriesRegistryAppIdentity LocalMachine Registry64 SameKey ''),
        (New-RooIndustriesRegistryAppIdentity LocalMachine Registry32 SameKey ''),
        (New-RooIndustriesRegistryAppIdentity CurrentUser Registry64 SameKey 'S-1-5-21-1'),
        (New-RooIndustriesRegistryAppIdentity CurrentUser Registry64 SameKey 'S-1-5-21-2')
    )
    Assert (@($identities.stableId|Select-Object -Unique).Count -eq 4) 'Registry app IDs distinguish hive, view and Windows owner even for identical names and subkeys'
    Assert ((New-RooIndustriesRegistryAppIdentity LocalMachine Registry64 samekey '').stableId -ceq $identities[0].stableId) 'Registry case changes do not change the identity'
    Assert ((New-RooIndustriesRegistryAppIdentity CurrentUser Registry32 SameKey 'S-1-5-21-1').stableId -ceq $identities[2].stableId) 'The shared HKCU uninstall key has one identity across WOW64 views'
    $pkg='RooIndustries.Fixture_1.2.3.4_x64__abc123'
    $first=New-RooIndustriesAppxIdentity $pkg 'RooIndustries.Fixture_abc123' 'S-1-5-21-1'
    $second=New-RooIndustriesAppxIdentity $pkg 'RooIndustries.Fixture_abc123' 'S-1-5-21-2'
    Assert ($first.stableId -ne $second.stableId -and $first.packageFullName -eq $pkg) 'Appx selection retains full package identity and separates users'
    Assert (Test-RooIndustriesAppMatch ([pscustomobject]@{packageId=$pkg;packageFamilyName='RooIndustries.Fixture_abc123'}) ([pscustomobject]@{packageIdPatterns=@('RooIndustries.Fixture_abc123')})) 'Family-based dependency rules still match after removal identity uses the full package name'
    $duplicateRejected=$false;try {Find-RooIndustriesInstalledApp ([pscustomobject]@{apps=@([pscustomobject]@{appId='duplicate'},[pscustomobject]@{appId='duplicate'})}) 'duplicate'|Out-Null} catch {$duplicateRejected=$true}
    Assert $duplicateRejected 'Imported inventory with duplicate app IDs cannot silently select the first record'
    $savedApp=[pscustomobject]@{sourceIdentity=@{kind='registry'};displayName='Previous version';sourceType='registry'}
    $bindingRejected=$false;try {Assert-RooIndustriesBulkInventoryBinding $savedApp ([pscustomobject]@{displayValues=@{DisplayName='New version'}})} catch {$bindingRejected=$true}
    Assert $bindingRejected 'A saved inventory cannot authorize an old remover against a newer registration snapshot'
    $apps=@(
        @{appId=$first.stableId; displayName='Roo Industries Fixture'; sourceType='appx'; sourceIdentity=$first; packageId=$pkg; risk='low'; protected=$false},
        @{appId='msi:fixture'; displayName='Roo Industries MSI Fixture'; sourceType='msi'; packageId='{11111111-2222-3333-4444-555555555555}'; uninstallString='MsiExec.exe /I{11111111-2222-3333-4444-555555555555}'; risk='low'; protected=$false}
    )
    $inventory=Join-Path $root 'inventory.json'
    @{schemaVersion=1; apps=$apps}|ConvertTo-Json -Depth 12|Set-Content $inventory -Encoding UTF8
    $preview=Read-Result (& (Join-Path $PSScriptRoot 'Preview-OfficialUninstall.ps1') -AppId @($first.stableId,'msi:fixture') -InventoryPath $inventory)
    Assert ($preview.commands.Count -eq 2 -and $preview.commands[0].metadata.packageFullName -eq $pkg -and $preview.commands[0].rawCommand -like "*-User 'S-1-5-21-1' -Package '$pkg' -ErrorAction Stop") 'Appx removal preview binds the exact full name, not the family name'
    Assert ($preview.commands[1].arguments -match '(?i)/x ' -and $preview.commands[1].arguments -match '(?i)/norestart' -and $preview.commands[1].arguments -notmatch '(?i)/i') 'MSI preview derives uninstall from ProductCode and prevents automatic restart'
    foreach($code in @(3010,1641,1605,1614)) {
        Assert ((Get-RooIndustriesUninstallOutcome windows-installer $code).success -and -not (Get-RooIndustriesUninstallOutcome generic $code).success) "MSI exit $code is interpreted only for Windows Installer"
    }
    Assert ((Get-RooIndustriesUninstallOutcome windows-installer 1618).state -eq 'installer-busy' -and (Get-RooIndustriesUninstallOutcome windows-installer 1602).state -eq 'canceled') 'Installer busy and user cancellation remain distinct from success'
    $live=Read-Result (& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1'))
    Assert ($live.apps.Count -gt 0 -and @($live.apps.appId|Select-Object -Unique).Count -eq $live.apps.Count) 'Read-only live inventory yields unique app selections'
    Assert (@($live.apps|Where-Object {$_.sourceType -eq 'appx' -and $_.packageId -cne $_.sourceIdentity.packageFullName}).Count -eq 0) 'Every live Appx record uses its full package name for removal'
    Assert (@($live.apps|Where-Object {$_.sourceType -in @('msi','registry') -and $null -eq $_.sourceIdentity}).Count -eq 0) 'Every live registry record retains hive, view and ownership evidence'
    Assert (@($live.apps|Where-Object {$_.protectionReasons -isnot [array]}).Count -eq 0) 'Live inventory keeps protection reasons as JSON arrays'
    $stated=@($live.apps|Where-Object {$_.sourceType -eq 'appx' -and $null -eq $_.PSObject.Properties['externalLocation']}).Count -eq 0
    Assert ($stated -and $live.complete -eq $true -and @($live.locationErrors).Count -eq 0) 'Every live Store record states its external location and the inventory stays complete'
    $known=@($live.registrations|ForEach-Object {$_.registration})
    $listed=@($live.apps|Where-Object {$_.sourceType -in @('msi','registry','appx')}|Where-Object {
        $id=$_.sourceIdentity
        $quiet=$_.sourceType -eq 'appx' -and $_.packageFacts.isFramework -and -not $_.externalLocation
        $quiet=$quiet -and $_.installLocation -like '*\WindowsApps\*'
        $name='registry:'+$id.hive+':'+$id.view+':'+($id.keyPath -replace '^.*\\')
        if($_.sourceType -eq 'appx'){$name='appx:'+$_.packageFamilyName+':'+$id.userSid}
        ($known -ccontains $name) -eq $quiet
    }).Count -eq 0
    $message='Every live registry and Store record has a fingerprint, except frameworks only in WindowsApps'
    Assert $listed $message
    $missing=[pscustomobject]@{Name='RooIndustries.MissingFixture';Publisher='CN=RooIndustriesFixture';Version='1.0.0.0'
        PackageFullName='RooIndustries.MissingFixture_1.0.0.0_x64__fixture00000';PackageFamilyName='RooIndustries.MissingFixture_fixture00000'
        InstallLocation=$null;IsFramework=$false;IsResourcePackage=$false;IsBundle=$false;NonRemovable=$false;Dependencies=@()}
    $forced=Read-Result (& {
        function Get-AppxPackage {
            [CmdletBinding()]
            param([string[]]$PackageTypeFilter,[switch]$AllUsers)
            Appx\Get-AppxPackage -PackageTypeFilter $PackageTypeFilter
            $missing
        }
        & (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1')
    })
    $unread=$forced.complete -eq $true -and @($forced.locationErrors|Where-Object {$_ -like 'RooIndustries.MissingFixture*'}).Count -eq 1
    Assert $unread 'A Store package whose external location cannot be read is reported as a location error while the inventory stays complete'
    $plain=[IO.Directory]::CreateDirectory((Join-Path $root 'FabrikamPlain')).FullName
    $moved=[IO.Directory]::CreateDirectory((Join-Path $root 'Fabrikam Moved')).FullName
    $fixtureKey='Software\RooIndustriesInventoryFixture-'+[guid]::NewGuid().ToString('N')
    $keyName='Fabrikam Viewer'
    $keyPath=$fixtureKey+'\'+$keyName
    $icon='%SystemRoot%\fabrikam.ico'
    $key=[Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($keyPath);$registered=$true
    try {
        $key.SetValue('DisplayName','Fabrikam Viewer');$key.SetValue('Publisher','Fabrikam');$key.SetValue('InstallLocation',$plain)
        $key.SetValue('NoModify',1,'DWord');$key.SetValue('DisplayIcon',$icon,'ExpandString')
        $key.SetValue('DisplayVersion','1.0');$key.SetValue('Version',65536,'DWord');$key.SetValue('VersionMajor',1,'DWord');$key.SetValue('VersionMinor',0,'DWord')
        $key.SetValue('MajorVersion',1,'DWord');$key.SetValue('MinorVersion',0,'DWord');$key.SetValue('EstimatedSize',10,'DWord');$key.SetValue('InstallDate','20261101')
    } finally {$key.Dispose()}
    $result=Read-Result (& {
        . (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') | Out-Null
        $identity=New-RooIndustriesRegistryAppIdentity CurrentUser Registry32 'RooIndustriesArrayFixture' 'S-1-5-21-1'
        $apps=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsApps'
        $package=@{Name='Contoso.Notes';Publisher='CN=Contoso';PackageFamilyName='Contoso.Notes_fixture'}
        $facts=@{packageType='Main';nonRemovable=$false;isFramework=$false;isResource=$false}
        $first=[pscustomobject]($package+@{InstallLocation=(Join-Path $apps 'Contoso.Notes_1.0.0.0_x64__fixture')})
        $second=[pscustomobject]($package+@{InstallLocation=(Join-Path $apps 'Contoso.Notes_1.0.1.0_x64__fixture')})
        $framework=[pscustomobject]($facts+@{dependencies=@('Microsoft.VCLibs.140.00_14.0.1.0_x64__8wekyb3d8bbwe')})
        $newer=[pscustomobject]($facts+@{dependencies=@('Microsoft.VCLibs.140.00_14.0.2.0_x64__8wekyb3d8bbwe')})
        $sideloaded=[pscustomobject]($package+@{InstallLocation=(Join-Path $root 'Contoso Notes')})
        $native=@('Microsoft.VCLibs.140.00_14.0.1.0_x64__8wekyb3d8bbwe')
        $native+='Microsoft.NET.Native.Framework.2.2_2.2.29512.0_x64__8wekyb3d8bbwe'
        $native+='Microsoft.NET.Native.Runtime.2.2_2.2.28604.0_x64__8wekyb3d8bbwe'
        $needing=[pscustomobject]($facts+@{dependencies=$native})
        $runtimeFacts=@{packageType='Framework';nonRemovable=$false;isFramework=$true;isResource=$false}
        $runtimeFacts=[pscustomobject]($runtimeFacts+@{dependencies=@()})
        $runtime=@{Name='Microsoft.NET.Native.Runtime.2.2';Publisher='CN=Microsoft Corporation'}
        $runtime+=@{PackageFamilyName='Microsoft.NET.Native.Runtime.2.2_8wekyb3d8bbwe'}
        $packaged=[pscustomobject]($runtime+@{InstallLocation=(Join-Path $apps $native[2])})
        $unpacked=[pscustomobject]($runtime+@{InstallLocation=(Join-Path $root 'NET Native Runtime')})
        $fake='RooIndustries.NET.Native.Framework.2.2'
        $lookalike=@{Name=$fake;Publisher='CN=Roo Industries Fixture';PackageFamilyName=($fake+'_fixture')}
        $lookalike=[pscustomobject]($lookalike+@{InstallLocation=(Join-Path $apps ($fake+'_1.0.0.0_x64__fixture'))})
        $sid='S-1-5-21-1'
        $reads=@()
        Add-Type -TypeDefinition @'
public class RooIndustriesUnreadablePackage { public string EffectiveExternalPath { get { throw new System.UnauthorizedAccessException(); } } }
public class RooIndustriesUnplacedPackage { public string EffectiveExternalPath { get { return ""; } } }
'@
        foreach($package in @([RooIndustriesUnreadablePackage]::new(),$null,[RooIndustriesUnplacedPackage]::new())){
            try {$reads+=('read:'+[string](Get-AppxExternalPath $package))}catch{$reads+='failed'}
        }
        try {$null=Get-AppxExternalLocation $missing $currentUserSid;$reads+='read'}catch{$reads+='failed'}
        $prints=[ordered]@{}
        $key=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyPath,$true)
        try {
            $prints.base=Get-UninstallKeyFingerprint $key
            $key.SetValue('DisplayVersion','1.1');$key.SetValue('Version',65537,'DWord');$key.SetValue('VersionMinor',1,'DWord')
            $key.SetValue('MinorVersion',1,'DWord');$key.SetValue('EstimatedSize',12,'DWord');$key.SetValue('InstallDate','20261130')
            $prints.updated=Get-UninstallKeyFingerprint $key
            $key.SetValue('NoModify',[long]1,'QWord');$prints.qword=Get-UninstallKeyFingerprint $key;$key.SetValue('NoModify',1,'DWord')
            $key.SetValue('DisplayIcon',(Expand-RooIndustriesUserVariables $icon),'String');$prints.expanded=Get-UninstallKeyFingerprint $key
            $key.SetValue('DisplayIcon',(Expand-RooIndustriesUserVariables $icon),'ExpandString');$prints.raw=Get-UninstallKeyFingerprint $key;$key.SetValue('DisplayIcon',$icon,'ExpandString')
            $key.SetValue('InstallLocation',$moved);$prints.moved=Get-UninstallKeyFingerprint $key;$key.SetValue('InstallLocation',$plain)
            $key.SetValue('Fabrikam Data Root',$moved);$prints.added=Get-UninstallKeyFingerprint $key;$key.DeleteValue('Fabrikam Data Root')
            $prints.restored=Get-UninstallKeyFingerprint $key
            $key.DeleteValue('DisplayName');$prints.hidden=Get-UninstallKeyFingerprint $key
        } finally {$key.Dispose()}
        $withoutNative=Get-AppxFingerprint $first $framework $sid $plain
        $withNative=Get-AppxFingerprint $first $needing $sid $plain
        $frameworkPrints=@(Get-AppxFingerprint $packaged $runtimeFacts $sid '')
        $frameworkPrints+=Get-AppxFingerprint $unpacked $runtimeFacts $sid ''
        $frameworkPrints+=Get-AppxFingerprint $packaged $runtimeFacts $sid $plain
        $frameworkPrints+=Get-AppxFingerprint $lookalike $facts $sid ''
        $manager=[Windows.Management.Deployment.PackageManager]::new()
        $sample=@($manager.FindPackagesForUser(''))[0]
        $reflected=$null -ne $sample.GetType().GetProperty('EffectiveExternalPath')
        [pscustomobject]@{
            reads=$reads
            reflected=$reflected
            prints=$prints
            records=@(
                (New-AppRecord ([pscustomobject]@{DisplayName='Roo Industries Note Editor';Publisher='Roo Industries';PSChildName='RooIndustriesArrayFixture'}) 'registry' $identity),
                (New-AppRecord ([pscustomobject]@{DisplayName='Roo Industries Windows Desktop Runtime';Publisher='Roo Industries';PSChildName='RooIndustriesArrayFixture'}) 'registry' $identity)
            )
            store=@((Get-AppxFingerprint $first $framework $sid $plain),(Get-AppxFingerprint $second $newer $sid $plain))
            external=@((Get-AppxFingerprint $first $framework $sid $plain),(Get-AppxFingerprint $second $newer $sid $moved))
            sideloaded=@((Get-AppxFingerprint $sideloaded $framework $sid),(Get-AppxFingerprint $first $framework $sid))
            dependencies=@($withoutNative,$withNative)
            frameworks=$frameworkPrints
        } | ConvertTo-Json -Depth 12
    })
    $records=@($result.records)
    Assert ($records[0].protectionReasons -is [array] -and $records[0].protectionReasons.Count -eq 0) 'An ordinary app round-trips with an empty protection-reason array'
    Assert ($records[1].protectionReasons -is [array] -and $records[1].protectionReasons.Count -eq 1 -and $records[1].risk -eq 'advanced') 'A dependency round-trips with one review reason without becoming a scalar'
    $prints=$result.prints
    $kept=$prints.base -match '^[0-9A-F]{64}$' -and $prints.updated -ceq $prints.base -and $prints.restored -ceq $prints.base
    Assert $kept 'An app update that changes only version, size and date fields keeps its fingerprint'
    Assert ($prints.qword -cne $prints.base) 'A value that changes from REG_DWORD 1 to REG_QWORD 1 changes the fingerprint'
    Assert ($prints.expanded -cne $prints.base) 'An expandable string replaced by its expanded text changes the fingerprint'
    Assert ($prints.raw -cne $prints.base) 'An expandable string whose raw text changes but still expands the same changes the fingerprint'
    Assert ($prints.moved -cne $prints.base) 'An app that changes its install location changes its fingerprint'
    Assert ($prints.added -cne $prints.base) 'A registration value the app did not have before changes its fingerprint'
    Assert ($prints.hidden -cne $prints.base) 'A key that loses its display name changes its fingerprint'
    $fixtureApps=@{FixtureUninstallKey=$fixtureKey;AllowFixtureExecution=$true}
    $hidden=Read-Result (& (Join-Path $scripts 'Get-InstalledAppInventory.ps1') @fixtureApps)
    $kept=@($hidden.registrations|Where-Object {$_.registration -ceq ('registry:CurrentUser:Registry32:'+$keyName) -and $_.fingerprint -ceq $prints.hidden}).Count -eq 1
    Assert ($kept -and @($hidden.apps|Where-Object {$_.packageId -ceq $keyName}).Count -eq 0) 'A live uninstall key without a display name keeps its registration while the app list leaves it out'
    $store=$result.store[0] -ceq $result.store[1]
    Assert $store 'A Store update to a new version, WindowsApps folder and framework version keeps its fingerprint'
    $sideloaded=$result.sideloaded[0] -cne $result.sideloaded[1]
    Assert $sideloaded 'A Store package installed outside WindowsApps counts that location in its fingerprint'
    Assert ($result.external[0] -cne $result.external[1]) 'A Store package whose external location moves changes its fingerprint'
    $needs=$result.dependencies[0] -ceq $result.dependencies[1]
    Assert $needs 'A Store package whose dependency list gains two framework packages keeps its fingerprint'
    $packaged,$unpacked,$external,$lookalike=@($result.frameworks)
    Assert ($null -eq $packaged) 'A package its manifest marks as a framework, only in WindowsApps, has no fingerprint'
    Assert ($unpacked -match '^[0-9A-F]{64}$') 'A framework package with a folder outside WindowsApps has a fingerprint'
    Assert ($external -match '^[0-9A-F]{64}$') 'A framework package with an external location keeps a fingerprint'
    $message='A package named like a framework but not one by its manifest has a fingerprint'
    Assert ($lookalike -match '^[0-9A-F]{64}$') $message
    $readable=(@($result.reads) -join '|') -ceq 'failed|failed|read:|failed'
    Assert $readable ('An external location read that throws, has no package or names an unknown package fails, and only an empty answer is absence: '+(@($result.reads) -join '|'))
    $build=[Environment]::OSVersion.Version.Build
    Assert ($build -lt 19041 -or $result.reflected) 'Store packages on this Windows expose their external location to the inventory'
} finally {
    if($registered){[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($fixtureKey,$false)}
    if(Test-Path $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
