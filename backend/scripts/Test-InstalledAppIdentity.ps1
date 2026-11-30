$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'InstalledAppIdentity.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallOutcome.Common.ps1')
. (Join-Path $PSScriptRoot 'UninstallCleanup.Common.ps1')
. (Join-Path $PSScriptRoot 'BulkUninstall.Common.ps1')
function Assert([bool]$Condition,[string]$Message) {if(-not $Condition){throw $Message}; Write-Host "PASS $Message"}
function Read-Result($Lines) {return ($Lines -join [Environment]::NewLine)|ConvertFrom-Json}
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-app-identities-'+[guid]::NewGuid().ToString('N'))
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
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
    Assert ($stated -and $live.complete -eq $true) 'Every live Store record states its external location and the inventory stays complete'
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
    $unread=$forced.complete -eq $false -and @($forced.errors|Where-Object {$_ -like 'RooIndustries.MissingFixture*'}).Count -eq 1
    Assert $unread 'A Store package whose external location cannot be read leaves the inventory incomplete'
    $network=$null
    foreach($letter in @('R','Q','P','O','N')){if(-not(Test-Path ($letter+':\'))){$network=$letter+':';break}}
    $mapped=$false
    if($network){& net.exe use $network '\\localhost\C$' /persistent:no 2>&1|Out-Null;$mapped=($LASTEXITCODE -eq 0)}
    if(-not $mapped){Write-Host 'SKIP A network drive could not be mapped on this PC'}
    $tools=[IO.Directory]::CreateDirectory((Join-Path $root 'Fabrikam Calendar Tools')).FullName
    $plain=[IO.Directory]::CreateDirectory((Join-Path $root 'FabrikamPlain')).FullName
    $uninstaller=Join-Path $tools 'calendar-uninstall.exe'
    $quiet=Join-Path $tools 'quiet remover.exe'
    $repair=Join-Path $tools 'repair.exe'
    $tabbed=Join-Path $plain 'tabbed.exe'
    $library=Join-Path $plain 'calendar.dll'
    foreach($file in @($uninstaller,$quiet,$repair,$tabbed,$library)){[IO.File]::WriteAllText($file,'fixture')}
    $calendar=[pscustomobject]@{DisplayName='Fabrikam Calendar';Publisher='Fabrikam';PSChildName='FabrikamCalendar'}
    $calendar|Add-Member UninstallString ('"'+$uninstaller+'" /uninstall')
    $calendar|Add-Member QuietUninstallString ($quiet+' /S')
    $calendar|Add-Member ModifyPath ('"'+$repair+'" /modify')
    $calendar|Add-Member DisplayIcon ('"'+$uninstaller+'",0')
    $calendar|Add-Member SettingsIdentifier 'Fabrikam\Calendar\1.0'
    $wrapped=[pscustomobject]@{DisplayName='Fabrikam Wrapped';PSChildName='FabrikamWrapped'}
    $wrapped|Add-Member UninstallString ($tabbed+"`t/S")
    $wrapped|Add-Member QuietUninstallString ('cmd.exe /c "'+$uninstaller+'" /S')
    $wrapped|Add-Member ModifyPath ('rundll32.exe '+$library+',Remove')
    $share='\\192.0.2.139\RooIndustriesShare\uninstall.exe'
    $device=[pscustomobject]@{DisplayName='Fabrikam Device';PSChildName='FabrikamDevice'}
    $device|Add-Member UninstallString ('\\?\'+$quiet+' /S')
    $device|Add-Member QuietUninstallString ('"'+$share+'" /x')
    $device|Add-Member ModifyPath 'MsiExec.exe /X{12345678-1234-1234-1234-123456789012}'
    $notes=[ordered]@{DisplayName='Fabrikam Notes';Publisher='Fabrikam';PSChildName='FabrikamNotes';InstallLocation=$plain}
    $versions=[ordered]@{DisplayVersion='1.0';Version=65536;VersionMajor=1;VersionMinor=0
        MajorVersion=1;MinorVersion=0;EstimatedSize=10;InstallDate='20261101'}
    function Copy-Values {
        $copy=[ordered]@{}
        foreach($values in $args){foreach($key in $values.Keys){$copy[$key]=$values[$key]}}
        return [pscustomobject]$copy
    }
    $updated=[ordered]@{DisplayVersion='1.1';Version=65537;VersionMinor=1
        MinorVersion=1;EstimatedSize=12;InstallDate='20261130'}
    $result=Read-Result (& {
        . (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') | Out-Null
        $identity=New-RooIndustriesRegistryAppIdentity CurrentUser Registry32 'RooIndustriesArrayFixture' 'S-1-5-21-1'
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $deviceRecord=New-AppRecord $device 'registry' $identity
        $deviceMs=$clock.ElapsedMilliseconds
        $apps=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsApps'
        $package=@{Name='Contoso.Notes';Publisher='CN=Contoso';PackageFamilyName='Contoso.Notes_fixture'}
        $facts=@{packageType='Main';nonRemovable=$false;isFramework=$false;isResource=$false}
        $first=[pscustomobject]($package+@{InstallLocation=(Join-Path $apps 'Contoso.Notes_1.0.0.0_x64__fixture')})
        $second=[pscustomobject]($package+@{InstallLocation=(Join-Path $apps 'Contoso.Notes_1.0.1.0_x64__fixture')})
        $framework=[pscustomobject]($facts+@{dependencies=@('Microsoft.VCLibs.140.00_14.0.1.0_x64__8wekyb3d8bbwe')})
        $newer=[pscustomobject]($facts+@{dependencies=@('Microsoft.VCLibs.140.00_14.0.2.0_x64__8wekyb3d8bbwe')})
        $sideloaded=[pscustomobject]($package+@{InstallLocation=(Join-Path $root 'Contoso Notes')})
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
        $manager=[Windows.Management.Deployment.PackageManager]::new()
        $sample=@($manager.FindPackagesForUser(''))[0]
        $reflected=$null -ne $sample.GetType().GetProperty('EffectiveExternalPath')
        $mappedRecord=if($mapped){New-AppRecord ([pscustomobject]@{DisplayName='Fabrikam Mapped';PSChildName='FabrikamMapped';UninstallString=($network+'\Windows\System32\whoami.exe /all')}) 'registry' $identity}
        [pscustomobject]@{
            deviceMs=$deviceMs
            reads=$reads
            reflected=$reflected
            mapped=$mappedRecord
            records=@(
                (New-AppRecord ([pscustomobject]@{DisplayName='Roo Industries Note Editor';Publisher='Roo Industries';PSChildName='RooIndustriesArrayFixture'}) 'registry' $identity),
                (New-AppRecord ([pscustomobject]@{DisplayName='Roo Industries Windows Desktop Runtime';Publisher='Roo Industries';PSChildName='RooIndustriesArrayFixture'}) 'registry' $identity),
                (New-AppRecord $calendar 'registry' $identity),
                (New-AppRecord $wrapped 'registry' $identity),
                $deviceRecord,
                (New-AppRecord (Copy-Values $notes $versions) 'registry' $identity),
                (New-AppRecord (Copy-Values $notes $versions $updated) 'registry' $identity),
                (New-AppRecord (Copy-Values $notes $versions @{InstallLocation=$tools}) 'registry' $identity),
                (New-AppRecord (Copy-Values $notes $versions @{'Fabrikam Data Root'=$tools}) 'registry' $identity)
            )
            store=@((Get-AppxFingerprint $first $framework $sid $plain),(Get-AppxFingerprint $second $newer $sid $plain))
            external=@((Get-AppxFingerprint $first $framework $sid $plain),(Get-AppxFingerprint $second $newer $sid $tools))
            sideloaded=@((Get-AppxFingerprint $sideloaded $framework $sid),(Get-AppxFingerprint $first $framework $sid))
        } | ConvertTo-Json -Depth 12
    })
    $records=@($result.records)
    Assert ($records[0].protectionReasons -is [array] -and $records[0].protectionReasons.Count -eq 0) 'An ordinary app round-trips with an empty protection-reason array'
    Assert ($records[1].protectionReasons -is [array] -and $records[1].protectionReasons.Count -eq 1 -and $records[1].risk -eq 'advanced') 'A dependency round-trips with one review reason without becoming a scalar'
    $named=(@($records[2].commandPaths) -join '|') -ceq ($uninstaller+'|'+$quiet+'|'+$repair)
    Assert $named 'An app record names the programs its uninstall, quiet and modify commands run, quoted or not'
    $none=$records[0].commandPaths -is [array] -and @($records[0].commandPaths).Count -eq 0
    Assert $none 'An app without commands names no program'
    $declared=$records[2].displayIcon -ceq ('"'+$uninstaller+'",0')
    $declared=$declared -and $records[2].settingsIdentifier -ceq 'Fabrikam\Calendar\1.0'
    Assert $declared 'An app record keeps the icon and settings key its registration declares'
    $wrappedPaths=@($records[3].commandPaths)
    Assert ($wrappedPaths -ccontains $tabbed) 'A command whose switches follow a tab names its program'
    Assert ($wrappedPaths -ccontains $uninstaller) 'A command run through cmd /c names the program it starts'
    Assert ($wrappedPaths -ccontains $library) 'A command run through rundll32 names the library it loads'
    $device=(@($records[4].commandPaths) -join '|') -ceq $quiet
    Assert $device 'A device-path command names its program, and a network or MSI command names none'
    $quick=$result.deviceMs -lt 5000
    Assert $quick ('A network command is never probed, so its record is ready at once ('+$result.deviceMs+' ms)')
    $fingerprint=$records[5].fingerprint
    $registered=$records[5].registration -ceq $records[5].appId -and $fingerprint -match '^[0-9A-F]{64}$'
    Assert $registered 'An app record names its registration and fingerprint'
    $kept=$records[6].fingerprint -ceq $fingerprint
    Assert $kept 'An app update that changes only version, size and date fields keeps its fingerprint'
    Assert ($records[7].fingerprint -cne $fingerprint) 'An app that changes its install location changes its fingerprint'
    $added=$records[8].fingerprint -cne $fingerprint
    Assert $added 'A registration value the app did not have before changes its fingerprint'
    $store=$result.store[0] -ceq $result.store[1]
    Assert $store 'A Store update to a new version, WindowsApps folder and framework version keeps its fingerprint'
    $sideloaded=$result.sideloaded[0] -cne $result.sideloaded[1]
    Assert $sideloaded 'A Store package installed outside WindowsApps counts that location in its fingerprint'
    Assert ($result.external[0] -cne $result.external[1]) 'A Store package whose external location moves changes its fingerprint'
    $readable=(@($result.reads) -join '|') -ceq 'failed|failed|read:|failed'
    Assert $readable ('An external location read that throws, has no package or names an unknown package fails, and only an empty answer is absence: '+(@($result.reads) -join '|'))
    $build=[Environment]::OSVersion.Version.Build
    Assert ($build -lt 19041 -or $result.reflected) 'Store packages on this Windows expose their external location to the inventory'
    if($mapped){Assert (@($result.mapped.commandPaths).Count -eq 0) 'A command on a mapped network drive is not probed and names no program'}
} finally {
    if($mapped){& net.exe use $network /delete /y 2>&1|Out-Null}
    if(Test-Path $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
