param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[switch]$SharedQueuePaths,[ValidateSet('','RequestFiles')][string]$Scenario='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$DotNetPath=(Get-Command -Name $DotNetPath -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$caseId=[Guid]::NewGuid().ToString('N')
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-contract-'+$caseId)
$hostDirectory=Join-Path $root 'host'
$operations=Join-Path $root 'operations'
$registrationRoot='Software\RooIndustriesHostUninstallFixture-'+$caseId
$dataRoot='Software\RooIndustriesHostFixture-'+$caseId
$unmarked=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-unmarked-'+$caseId)
$apps=@();$reviews=@();$reviewPaths=@()
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $PSScriptRoot 'AppxInventory.Common.ps1')
$dataFolder=Join-Path $root 'data'
$exclusionPath=Join-Path $dataFolder 'cleanup-exclusions.json'
$reviewMaps=Join-Path $dataFolder 'cleanup-reviews'
$storePattern='CN=RooIndustriesFixture-'+$caseId+'*'
$storePublisher='CN=RooIndustriesFixture-'+$caseId+', OID.2.25.311729368913984317654407730594956997722=1'
$kits=Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$tools=@(Get-ChildItem -LiteralPath $kits -Directory -ErrorAction SilentlyContinue|Sort-Object Name -Descending)
$makeappx=@($tools|ForEach-Object {Join-Path $_.FullName 'x64\makeappx.exe'}|Where-Object {Test-Path $_})[0]
$hive=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser,[Microsoft.Win32.RegistryView]::Registry64)
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
function New-FixturePackage([string]$Name,[string]$Version,[switch]$Framework,[string[]]$Needs=@()){
    $folder=[IO.Directory]::CreateDirectory((Join-Path $root ('store\'+$Name+'-'+$Version))).FullName
    $logo='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='
    [IO.File]::WriteAllBytes((Join-Path $folder 'logo.png'),[Convert]::FromBase64String($logo))
    $xml='<?xml version="1.0" encoding="utf-8"?>'
    $xml+='<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"'
    $xml+=' xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"'
    $xml+=' xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"'
    $xml+=' IgnorableNamespaces="uap rescap"><Identity Name="'+$Name+'" Publisher="'+$storePublisher+'"'
    $xml+=' Version="'+$Version+'"'
    $xml+=' ProcessorArchitecture="x64"/><Properties>'+$(if($Framework){'<Framework>true</Framework>'})
    $xml+='<DisplayName>'+$Name+'</DisplayName><PublisherDisplayName>Roo Industries Fixture</PublisherDisplayName>'
    $xml+='<Logo>logo.png</Logo>'
    $xml+='</Properties><Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0"'
    $xml+=' MaxVersionTested="10.0.26100.0"/>'
    foreach($need in $Needs){
        $xml+='<PackageDependency Name="'+$need+'" Publisher="'+$storePublisher+'" MinVersion="1.0.0.0"/>'
    }
    $xml+='</Dependencies><Resources><Resource Language="en-us"/></Resources>'
    if(-not $Framework){
        Copy-Item (Join-Path $env:SystemRoot 'System32\whoami.exe') (Join-Path $folder 'fixture.exe')
        $xml+='<Applications><Application Id="App" Executable="fixture.exe" EntryPoint="Windows.FullTrustApplication">'
        $xml+='<uap:VisualElements DisplayName="'+$Name+'" Description="Fixture" BackgroundColor="transparent"'
        $xml+=' Square150x150Logo="logo.png" Square44x44Logo="logo.png"/></Application></Applications>'
        $xml+='<Capabilities><rescap:Capability Name="runFullTrust"/></Capabilities>'
    }
    [IO.File]::WriteAllText((Join-Path $folder 'AppxManifest.xml'),$xml+'</Package>')
    $package=$folder+'.msix'
    $null=& $makeappx pack /d $folder /p $package /o
    if($LASTEXITCODE -ne 0){throw ('makeappx could not build the fixture package '+$Name+'.')}
    Add-AppxPackage -Path $package -AllowUnsigned
}
function Remove-FixturePackages {
    $installed=@(Get-AppxPackage -PackageTypeFilter Main,Framework -Publisher $storePattern|Sort-Object IsFramework)
    foreach($package in $installed){Remove-AppxPackage -Package $package.PackageFullName}
}
function Get-TextHash([string]$Text){
    $sha=[Security.Cryptography.SHA256]::Create()
    try {[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-','')}
    finally {$sha.Dispose()}
}
function Set-EarlierBuildFingerprints([string]$ReviewHash){
    $path=Join-Path $reviewMaps ($ReviewHash.ToLowerInvariant()+'.registrations.json')
    $map=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json
    $saved=[ordered]@{}
    foreach($entry in $map.registrations.PSObject.Properties){$saved[$entry.Name]=$entry.Value}
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    foreach($package in @(Get-AppxPackage -PackageTypeFilter Main,Framework -Publisher $storePattern)){
        $facts=Get-RooIndustriesAppxFacts $package
        $families=foreach($dependency in @($facts.dependencies)){
            $parts=$dependency -split '_'
            $parts[0]+'_'+$parts[-1]
        }
        $evidence=[pscustomobject]@{name=[string]$package.Name;publisher=[string]$package.Publisher
            family=[string]$package.PackageFamilyName;type=$facts.packageType;nonRemovable=$facts.nonRemovable
            isFramework=$facts.isFramework;isResource=$facts.isResource;location=$null;external=$null
            dependencies=@($families|Sort-Object -Unique);user=$sid}
        $print=Get-TextHash (ConvertTo-Json -InputObject $evidence -Depth 4 -Compress)
        $saved['appx:'+$package.PackageFamilyName+':'+$sid]=Get-TextHash $print
    }
    Write-RooIndustriesOperationJson ([ordered]@{schemaVersion=1;reviewHash=$map.reviewHash;registrations=$saved}) $path
}
function Get-HostHooks([string]$Directory){
    $text=foreach($name in 'Optimizer.Core.dll','Optimizer.Host.dll'){
        $bytes=[IO.File]::ReadAllBytes((Join-Path $Directory $name))
        [Text.Encoding]::Unicode.GetString($bytes)+[Text.Encoding]::Unicode.GetString($bytes,1,$bytes.Length-1)
    }
    $settings='ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','roo-industries-fixture.marker','-AllowFixtureExecution'
    return @($settings|Where-Object {($text -join '').Contains($_)})
}
if($Scenario -eq 'RequestFiles'){
    $caseRoot=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-request-files-'+[Guid]::NewGuid().ToString('N'))
    $dottedInstall='\\?\'+$caseRoot+'\inst.'
    $stdinOnly='Requests must be passed on standard input.'
    $failed=[Collections.Generic.List[string]]::new()
    function Assert([bool]$Condition,[string]$Message){if($Condition){Write-Output ('PASS '+$Message)}else{$failed.Add($Message);Write-Output ('FAIL '+$Message)}}
    $netNames=@(Get-ChildItem Env:|Where-Object {$_.Name -match '^(DOTNET_|COMPlus_|CORECLR_|COR_|COREHOST_)'}|ForEach-Object {[pscustomobject]@{name=$_.Name;value=$_.Value}})
    foreach($item in $netNames){Remove-Item -LiteralPath ('Env:\'+$item.name)}
    function Invoke-HostRaw([string]$Dll,[string]$HostAction,[string]$Argument,[string]$Body,[string[]]$Extra=@()){
        $ErrorActionPreference='Continue'
        $output=@(if($Argument -eq '-'){$Body|& $DotNetPath $Dll $HostAction '-' @Extra 2>&1}else{& $DotNetPath $Dll $HostAction $Argument @Extra 2>&1})
        $code=$LASTEXITCODE
        $text=@($output|Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}) -join "`n"
        $diagnostics=@($output|Where-Object {$_ -is [Management.Automation.ErrorRecord]}|ForEach-Object {[string]$_}) -join "`n"
        $parsed=$null
        try {$parsed=$text|ConvertFrom-Json}catch{}
        return [pscustomobject]@{exit=$code;status=$parsed.status;message=$parsed.error.message;text=$text;stderr=$diagnostics}
    }
    function Get-GovernorRoots{
        $ErrorActionPreference='Continue'
        $export=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-roots-'+[Guid]::NewGuid().ToString('N')+'.reg')
        try {
            try {Get-Item -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots' -ErrorAction Stop|Out-Null} catch [Management.Automation.ItemNotFoundException] {return 'absent'}
            $exported=@(& reg.exe export 'HKLM\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots' $export /y 2>&1)
            if($LASTEXITCODE -ne 0){throw ('The governor roots registry key exists but could not be exported: '+($exported -join ' '))}
            return [Convert]::ToBase64String([IO.File]::ReadAllBytes($export))
        } finally {if(Test-Path -LiteralPath $export){Remove-Item -LiteralPath $export -Force}}
    }
    $governorRoots=Get-GovernorRoots
    $undo=[Collections.Generic.List[scriptblock]]::new()
    try {
        [IO.Directory]::CreateDirectory($caseRoot)|Out-Null
        $install=Join-Path $caseRoot 'install'
        $releaseHost=Join-Path $install 'backend\bin\optimizer'
        $build=Join-Path $caseRoot 'build'
        Publish-RooIndustriesValidationHost $DotNetPath $repoRoot $build $releaseHost @('-p:RooIndustriesRelease=true')
        $dll=Join-Path $releaseHost 'Optimizer.Host.dll'
        $applyActions=@('tweak-apply','tweak-restore','tweak-recover','process-apply','process-restore','cleanup-apply','cleanup-restore','cleanup-batch-apply','cleanup-batch-restore','cleanup-exclusions-save','rule-save','policy-stop','tweak-preview','tweak-catalog')
        [IO.Directory]::CreateDirectory((Join-Path $install 'backend\profiles'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination (Join-Path $install 'backend\profiles')
        $otherRoot='The request names a folder other than this helper''s installation folder.'
        $other=Join-Path $caseRoot 'other'
        [IO.Directory]::CreateDirectory((Join-Path $other 'backend\profiles'))|Out-Null
        [IO.Directory]::CreateDirectory((Join-Path $other 'backend\scripts'))|Out-Null
        [IO.File]::WriteAllText((Join-Path $other 'backend\profiles\protected-processes.json'),'{"protectedProcesses":[]}')
        $ran=Join-Path $other 'backend\scripts\ran.txt'
        [IO.File]::WriteAllText((Join-Path $other 'backend\scripts\Get-CleanupAuthority.ps1'),"[IO.File]::WriteAllText((Join-Path `$PSScriptRoot 'ran.txt'),'ran')`r`n'{}'`r`n")
        $catalogRoute=Invoke-HostRaw $dll 'process-status' '-' (@{schemaVersion=1;repoRoot=$other;processId=$PID}|ConvertTo-Json -Compress)
        Assert ($catalogRoute.exit -ne 0 -and $catalogRoute.message -ceq $otherRoot) 'An installed helper refuses a request that names another folder for its protected process list'
        $scriptRoute=Invoke-HostRaw $dll 'cleanup-authority' '-' (@{schemaVersion=1;repoRoot=$other;queueJournalPath=(Join-Path $caseRoot 'queue.json');appId='fixture'}|ConvertTo-Json -Compress)
        Assert ($scriptRoute.exit -ne 0 -and $scriptRoute.message -ceq $otherRoot -and -not(Test-Path -LiteralPath $ran)) 'An installed helper refuses a request that names another folder for its provider script and starts no script'
        function Get-Status([string]$Dll,[string]$Root,[string[]]$Extra=@()){Invoke-HostRaw $Dll 'process-status' '-' (@{schemaVersion=1;repoRoot=$Root;processId=$PID}|ConvertTo-Json -Compress) $Extra}
        $junction=Join-Path $caseRoot 'junction'
        New-Item -ItemType Junction -Path $junction -Target $install|Out-Null
        foreach($spelling in @(@{name='through a junction';path=$junction},@{name='with the extended path prefix';path=('\\?\'+$install)},@{name='with a trailing separator';path=($install+'\')})){
            $seen=Get-Status $dll $spelling.path
            Assert ($seen.exit -eq 0) ('An installed helper accepts its own folder spelled '+$spelling.name+': '+$seen.text)
        }
        function Assert-Spelling([string]$Name,[string]$HostDll,[string]$Own,[string]$Another){
            $seen=Get-Status $HostDll $Own
            Assert ($seen.exit -eq 0) ('An installed helper accepts its own folder '+$Name+': '+$seen.text)
            $refused=Get-Status $HostDll $Another
            Assert ($refused.exit -ne 0 -and $refused.message -ceq $otherRoot) ('An installed helper refuses another folder '+$Name+': '+$refused.text)
        }
        $alias=Join-Path $caseRoot 'alias'
        [IO.Directory]::CreateDirectory((Join-Path $alias 'backend\bin'))|Out-Null
        New-Item -ItemType Junction -Path (Join-Path $alias 'backend\bin\optimizer') -Target $releaseHost|Out-Null
        Assert-Spelling 'when it is started through a junction above its own file' (Join-Path $alias 'backend\bin\optimizer\Optimizer.Host.dll') $install $alias
        Copy-Item -LiteralPath $install -Destination (Join-Path $caseRoot 'dotted-stage') -Recurse
        [IO.Directory]::Move('\\?\'+(Join-Path $caseRoot 'dotted-stage'),$dottedInstall)
        [IO.Directory]::CreateDirectory((Join-Path $caseRoot 'inst'))|Out-Null
        Assert-Spelling 'when its own folder name ends in a period' ($dottedInstall+'\backend\bin\optimizer\Optimizer.Host.dll') $dottedInstall ('\\?\'+(Join-Path $caseRoot 'inst'))
        function Get-FreeDrive{return ([string]@([char[]]'PQRSTUVWXYZ'|Where-Object {-not(Test-Path -LiteralPath ([string]$_+':\'))})[0])+':'}
        function New-Drive([string]$Target){
            $drive=Get-FreeDrive
            & subst.exe $drive $Target|Out-Null
            if($LASTEXITCODE -ne 0){return $null}
            $undo.Insert(0,{& subst.exe $drive /D|Out-Null;$LASTEXITCODE -eq 0}.GetNewClosure())
            return $drive+'\'
        }
        function New-Share([string]$Target){
            $name='roo-industries-'+[Guid]::NewGuid().ToString('N').Substring(0,12)
            try {New-SmbShare -Name $name -Path $Target -ErrorAction Stop|Out-Null} catch {return $null}
            $undo.Insert(0,{Remove-SmbShare -Name $name -Force -ErrorAction Stop;-not(Get-SmbShare -Name $name -ErrorAction SilentlyContinue)}.GetNewClosure())
            return '\\localhost\'+$name
        }
        $period='\\?\'+$install+'.'
        [IO.Directory]::CreateDirectory($period)|Out-Null
        $dotted=Get-Status $dll $period
        Assert ($dotted.exit -ne 0 -and $dotted.message -ceq $otherRoot) ('An installed helper refuses a folder whose extended name adds a trailing period to its own: '+$dotted.text)
        [IO.Directory]::Delete($period)
        & fsutil.exe file setshortname $install 'RIINST~1'|Out-Null
        $ownShort=$LASTEXITCODE
        & fsutil.exe file setshortname $other 'RIOTHR~1'|Out-Null
        if($ownShort -eq 0 -and $LASTEXITCODE -eq 0){Assert-Spelling 'spelled by its short name' $dll (Join-Path $caseRoot 'RIINST~1') (Join-Path $caseRoot 'RIOTHR~1')}
        else {Write-Output 'SKIP The volume refuses short names, so the short name spelling is not checked'}
        $ownDrive=New-Drive $install
        $otherDrive=New-Drive $other
        if($ownDrive -and $otherDrive){Assert-Spelling 'through a substituted drive' $dll $ownDrive $otherDrive}
        else {Write-Output 'SKIP This account cannot substitute a drive, so the substituted drive spelling is not checked'}
        $ownShare=New-Share $install
        $otherShare=New-Share $other
        if($ownShare -and $otherShare){
            foreach($share in @(@{name='its own folder';path=$ownShare},@{name='another folder';path=$otherShare})){
                $shared=Get-Status $dll $share.path
                Assert ($shared.exit -ne 0 -and $shared.message -ceq $otherRoot) ('An installed helper refuses '+$share.name+' through a share on this computer: '+$shared.text)
            }
        }
        else {Write-Output 'SKIP This account cannot share a folder, so the local share spelling is not checked'}
        $volumeRoot=[IO.Path]::GetPathRoot($install)
        $volume=@(& mountvol.exe $volumeRoot /L|ForEach-Object {$_.Trim()}|Where-Object {$_ -like '\\?\Volume{*}\'})[0]
        if($volume){
            Assert-Spelling 'spelled by its volume name' $dll ($volume+$install.Substring($volumeRoot.Length)) ($volume+$other.Substring($volumeRoot.Length))
            $mounted=Join-Path $caseRoot 'mounted'
            [IO.Directory]::CreateDirectory($mounted)|Out-Null
            & mountvol.exe ($mounted+'\') $volume|Out-Null
            if($LASTEXITCODE -eq 0){
                $undo.Insert(0,{& mountvol.exe ($mounted+'\') /D|Out-Null;$LASTEXITCODE -eq 0}.GetNewClosure())
                Assert-Spelling 'reached through a mounted folder' $dll (Join-Path $mounted $install.Substring($volumeRoot.Length)) (Join-Path $mounted $other.Substring($volumeRoot.Length))
            } else {Write-Output 'SKIP This account cannot mount a volume in a folder, so the mounted folder spelling is not checked'}
        } else {Write-Output 'SKIP The volume has no volume name, so the volume name spellings are not checked'}
        $disk=Join-Path $caseRoot 'volume.vhdx'
        $diskFolder=Join-Path $caseRoot 'volume'
        $diskScript=Join-Path $caseRoot 'diskpart.txt'
        [IO.Directory]::CreateDirectory($diskFolder)|Out-Null
        [IO.File]::WriteAllLines($diskScript,[string[]]@(('create vdisk file="'+$disk+'" maximum=64 type=expandable'),('select vdisk file="'+$disk+'"'),'attach vdisk','create partition primary','format fs=ntfs quick label=HostFixture','remove all noerr',('assign mount="'+$diskFolder+'"')))
        $diskOutput=@(& diskpart.exe /s $diskScript)
        $diskBuilt=$LASTEXITCODE
        if(Test-Path -LiteralPath $disk){$undo.Insert(0,{Dismount-DiskImage -ImagePath $disk -ErrorAction Stop|Out-Null;-not(Get-DiskImage -ImagePath $disk).Attached}.GetNewClosure())}
        $diskVolume=@(& mountvol.exe ($diskFolder+'\') /L|ForEach-Object {$_.Trim()}|Where-Object {$_ -like '\\?\Volume{*}\'})[0]
        if($diskBuilt -eq 0 -and -not $diskVolume){Assert $false ('DiskPart reported the fixture volume built, but no volume is mounted at its folder: '+($diskOutput -join ' '))}
        if($diskVolume){
            $undo.Insert(0,{& mountvol.exe ($diskFolder+'\') /D|Out-Null;$LASTEXITCODE -eq 0}.GetNewClosure())
            $diskRecord=@(Get-CimInstance Win32_Volume|Where-Object {$_.DeviceID -eq $diskVolume})
            Assert ($diskRecord.Count -eq 1 -and -not $diskRecord[0].DriveLetter) ('The fixture volume has no drive letter, only its mounted folder: '+$diskRecord.Count+' volume records')
            Copy-Item -LiteralPath $install -Destination (Join-Path $diskFolder 'install') -Recurse
            Copy-Item -LiteralPath $other -Destination (Join-Path $diskFolder 'other') -Recurse
            $diskDll=Join-Path $diskFolder 'install\backend\bin\optimizer\Optimizer.Host.dll'
            Assert-Spelling 'when it is installed on a volume reached only through a mounted folder' $diskDll (Join-Path $diskFolder 'install') (Join-Path $diskFolder 'other')
            Assert-Spelling 'on a volume reached only through a mounted folder, spelled by its volume name' $diskDll ($diskVolume+'install') $install
            $diskDrive=Get-FreeDrive
            & mountvol.exe ($diskDrive+'\') $diskVolume|Out-Null
            if($LASTEXITCODE -eq 0){
                $undo.Insert(0,{& mountvol.exe ($diskDrive+'\') /D|Out-Null;$LASTEXITCODE -eq 0}.GetNewClosure())
                & fsutil.exe 8dot3name set $diskDrive 0|Out-Null
                & fsutil.exe file setshortname (Join-Path $diskFolder 'install') 'RIVOLI~1'|Out-Null
                $ownShort=$LASTEXITCODE
                & fsutil.exe file setshortname (Join-Path $diskFolder 'other') 'RIVOLO~1'|Out-Null
                if($ownShort -eq 0 -and $LASTEXITCODE -eq 0){Assert-Spelling 'spelled by its short name on another drive' $diskDll ($diskDrive+'\RIVOLI~1') ($diskDrive+'\RIVOLO~1')}
                else {Write-Output 'SKIP The fixture volume refuses short names, so the short name on another drive is not checked'}
            } else {Write-Output 'SKIP This account cannot give the fixture volume a drive letter, so the short name on another drive is not checked'}
        } else {Write-Output ('SKIP This account cannot attach a virtual disk, so the letterless volume spellings are not checked: DiskPart exit '+$diskBuilt)}
        $third=Get-Status $dll ($install+'\') @(($install+'\'))
        Assert ($third.exit -eq 0) ('An installed helper accepts the same folder with a trailing separator in the request and as its selected backend: '+$third.text)
        $network=Get-Status $dll '\\127.0.0.1\c$\roo-industries-absent'
        Assert ($network.exit -ne 0 -and $network.message -ceq $otherRoot) 'An installed helper refuses a network folder as another folder'
        $sensitive=Join-Path $caseRoot 'sensitive'
        [IO.Directory]::CreateDirectory($sensitive)|Out-Null
        & fsutil.exe file setCaseSensitiveInfo $sensitive enable|Out-Null
        if($LASTEXITCODE -eq 0){
            $upper=Join-Path $sensitive 'Inst'
            $lower=Join-Path $sensitive 'inst'
            Copy-Item -LiteralPath $install -Destination $upper -Recurse
            [IO.Directory]::CreateDirectory((Join-Path $lower 'backend\profiles'))|Out-Null
            Copy-Item -LiteralPath (Join-Path $install 'backend\profiles\protected-processes.json') -Destination (Join-Path $lower 'backend\profiles')
            $cased=Get-Status (Join-Path $upper 'backend\bin\optimizer\Optimizer.Host.dll') $lower
            Assert ($cased.exit -ne 0 -and $cased.message -ceq $otherRoot) 'An installed helper refuses a folder whose name differs from its own only in case where case matters'
        } else {Write-Output 'SKIP The volume refuses case sensitive folders, so the case check is not run'}
        $fixtureFile=Join-Path $caseRoot 'fixture-store.json'
        $fixture=Invoke-HostRaw $dll 'tweak-fixture-create' '-' (@{schemaVersion=1;repoRoot=$install;confirm=$true;fixturePath=$fixtureFile}|ConvertTo-Json -Compress)
        $fixtureRefused='An installed helper does not use test fixture files.'
        Assert ($fixture.exit -ne 0 -and $fixture.message -ceq $fixtureRefused -and -not(Test-Path -LiteralPath $fixtureFile)) 'An installed helper does not create or use a test fixture file named in a request'
        $catalogFile=Join-Path $install 'backend\profiles\protected-processes.json'
        Move-Item -LiteralPath $catalogFile -Destination ($catalogFile+'.aside')
        try {
            $hidden=Get-Status $dll $install
            Assert ($hidden.exit -ne 0 -and $hidden.message -cne $otherRoot -and $hidden.message -cne $fixtureRefused) ('A request that passes the early checks stops at the hidden protected process list: '+$hidden.message)
            $earlyFixture=Invoke-HostRaw $dll 'process-status' '-' (@{schemaVersion=1;repoRoot=$install;processId=$PID;fixturePath=$fixtureFile}|ConvertTo-Json -Compress)
            Assert ($earlyFixture.exit -ne 0 -and $earlyFixture.message -ceq $fixtureRefused) ('An installed helper refuses a fixture path before it reads its protected process list: '+$earlyFixture.message)
            $earlyThird=Get-Status $dll $install @($other)
            Assert ($earlyThird.exit -ne 0 -and $earlyThird.message -ceq $otherRoot) ('An installed helper refuses another selected backend before it reads its protected process list: '+$earlyThird.message)
        } finally {Move-Item -LiteralPath ($catalogFile+'.aside') -Destination $catalogFile}
        foreach($name in $applyActions){
            $body=@{schemaVersion=1;repoRoot=$install;confirm=($name -cne 'tweak-recover')}|ConvertTo-Json -Compress
            $file=Join-Path $caseRoot ($name+'.json')
            [IO.File]::WriteAllText($file,$body)
            $viaFile=Invoke-HostRaw $dll $name $file ''
            Assert ($viaFile.exit -ne 0 -and $viaFile.status -eq 'failed' -and $viaFile.message -ceq $stdinOnly) ('A release helper refuses a request file for '+$name)
            $viaInput=Invoke-HostRaw $dll $name '-' $body
            Assert ($viaInput.message -cne $stdinOnly -and $viaInput.message -cne $otherRoot -and $viaInput.message -cne $fixtureRefused) ('A release helper still reads the same request from standard input for '+$name+': '+$viaInput.message)
        }
        $echoRoot=Join-Path $caseRoot 'echo-root'
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\scripts'))|Out-Null
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\bin\optimizer'))|Out-Null
        $echoScript=Join-Path $PSScriptRoot 'Invoke-WindowsTweakRequest.ps1'
        Copy-Item -LiteralPath $echoScript -Destination (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1')
        foreach($loaded in [regex]::Matches([IO.File]::ReadAllText($echoScript),"\. \(Join-Path \`$PSScriptRoot '([^']+)'\)")){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $loaded.Groups[1].Value) -Destination (Join-Path $echoRoot 'backend\scripts')}
        [IO.File]::WriteAllText((Join-Path $echoRoot 'backend\bin\optimizer\Optimizer.Host.dll'),'fixture')
        [IO.File]::WriteAllText((Join-Path $echoRoot 'echo.cmd'),"@echo off`r`nmore > `"%~dp0stdin.txt`"`r`nexit /b 0`r`n")
        $echoBody='{"schemaVersion":1,"profileId":"echo","selections":[{"settingId":"a","optionId":"b"}]}'
        $echoFile=Join-Path $caseRoot 'echo-request.json'
        [IO.File]::WriteAllText($echoFile,$echoBody)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1') -Action Preview -RequestPath $echoFile -DotNetPath (Join-Path $echoRoot 'echo.cmd')|Out-Null
        $echoed=if(Test-Path -LiteralPath (Join-Path $echoRoot 'stdin.txt')){([IO.File]::ReadAllText((Join-Path $echoRoot 'stdin.txt'))).Trim()}else{''}
        Assert ($echoed -ceq $echoBody) 'The tweak request script hands the Host the request text on standard input, not its bytes as numbers'
        $policyRoot=Join-Path $caseRoot 'policy'
        function New-RuleRequest([string]$Folder,[string]$Name,[string]$Root,[string]$Rules){$path=Join-Path $Folder $Name;[IO.File]::WriteAllText($path,(@{schemaVersion=1;repoRoot=$Root;confirm=$true;policyRoot=$Rules}|ConvertTo-Json -Compress));return $path}
        $policy=Invoke-HostRaw $dll 'policy-run' (New-RuleRequest $caseRoot 'worker-request.json' $install $policyRoot) ''
        Assert ($policy.exit -ne 0 -and $policy.message -clike '*protected rules folder*') 'A release helper still reads the scheduled governor request but only from its protected rules folder'
        [IO.Directory]::CreateDirectory($policyRoot)|Out-Null
        $policyRoute=Invoke-HostRaw $dll 'policy-run' (New-RuleRequest $policyRoot 'other-request.json' $other $policyRoot) ''
        Assert ($policyRoute.exit -ne 0 -and $policyRoute.message -ceq $otherRoot) 'An installed helper refuses a scheduled governor request in its rules folder that names another folder'
        $resident=Invoke-HostRaw $dll 'policy-run' (New-RuleRequest $policyRoot 'own-request.json' $install $policyRoot) ''
        Assert ($resident.exit -eq 0) ('An installed helper runs the same scheduled governor request when it names its own folder: '+$resident.text+$resident.stderr)
        $governorCase=Join-Path $caseRoot 'governor-case'
        [IO.Directory]::CreateDirectory($governorCase)|Out-Null
        & fsutil.exe file setCaseSensitiveInfo $governorCase enable|Out-Null
        if($LASTEXITCODE -eq 0){
            $named=Join-Path $governorCase 'rules'
            $stored=Join-Path $governorCase 'Rules'
            [IO.Directory]::CreateDirectory($named)|Out-Null
            [IO.Directory]::CreateDirectory($stored)|Out-Null
            $namedState=Join-Path $named 'host.json'
            [IO.File]::WriteAllText($namedState,'not json')
            $twin=Invoke-HostRaw $dll 'policy-run' (New-RuleRequest $stored 'request.json' $install $named) ''
            $untouched=[IO.File]::ReadAllText($namedState) -ceq 'not json' -and @(Get-ChildItem -LiteralPath $named -Force).Count -eq 1
            Assert ($twin.exit -eq 0 -and $untouched) ('The governor runs from the folder its request file is in and leaves the rules folder the request names alone: '+$twin.message)
        } else {Write-Output 'SKIP The volume refuses case sensitive folders, so the governor folder check is not run'}
        $watchFile=Join-Path $caseRoot 'watch-request.json'
        [IO.File]::WriteAllText($watchFile,(@{schemaVersion=1;repoRoot=$install;confirm=$true;sessionRoot=$caseRoot;operationId='fixture'}|ConvertTo-Json -Compress))
        $watch=Invoke-HostRaw $dll 'protected-session-watch' $watchFile ''
        Assert ($watch.exit -ne 0 -and $watch.message -cne $stdinOnly) 'A release helper still reads a session request file but refuses it outside the protected recovery folder'
        $runFile=Join-Path $caseRoot 'run-request.json'
        [IO.File]::WriteAllText($runFile,(@{schemaVersion=1;repoRoot=$install;confirm=$true;sessionRoot=$caseRoot}|ConvertTo-Json -Compress))
        $run=Invoke-HostRaw $dll 'protected-session-run' $runFile ''
        Assert ($run.exit -ne 0 -and $run.message -cne $stdinOnly) 'A release helper still reads a session run file but refuses it outside the protected recovery folder'
        $statusBody=(@{schemaVersion=1;repoRoot=$install}|ConvertTo-Json -Compress)
        foreach($set in @(@{name='DOTNET_NOLOGO';value='1'},@{name='COMPlus_ROO_INDUSTRIES_UNKNOWN_KNOB';value='1'},@{name='dotnet_gcserver';value='1'},@{name='COREHOST_TRACE';value='1'},@{name='COR_ENABLE_PROFILING';value='1'},@{name='CORECLR_ENABLE_PROFILING';value='1'})){
            [Environment]::SetEnvironmentVariable($set.name,$set.value,'Process')
            try {$refused=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable($set.name,$null,'Process')}
            Assert ($refused.exit -ne 0 -and $refused.message -like ('*will not run with these .NET settings in its environment: '+$set.name+'.*')) ('A release helper refuses '+$set.name+' even though no list names it')
            if($set.name -ceq 'COREHOST_TRACE'){Assert ($refused.stderr -match 'Tracing enabled @') 'The trace refusal captures native host diagnostics without emitting PowerShell errors';Write-Output ('Captured COREHOST_TRACE stderr lines: '+@($refused.stderr -split "`n").Count)}
        }
        [Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics','0','Process')
        try {$pinned=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics',$null,'Process')}
        Assert ($pinned.message -notlike '*will not run with these*') 'A release helper accepts the diagnostics switch the launcher sets to 0'
        [Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics','1','Process')
        try {$onValue=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics',$null,'Process')}
        Assert ($onValue.exit -ne 0 -and $onValue.message -like '*DOTNET_EnableDiagnostics*') 'A release helper refuses the diagnostics switch when it holds anything but 0'
        $hooks=@(Get-HostHooks $releaseHost)
        Assert ($hooks.Count -eq 0) 'A helper built without test hooks has no test data folder, registry key, fixture marker or fixture switch'
    } finally {
        foreach($item in $netNames){[Environment]::SetEnvironmentVariable($item.name,$item.value,'Process')}
        $stuck=@($undo|Where-Object {try {-not(& $_)} catch {$true}})
        if($stuck.Count -gt 0){throw ('A drive, share, mount or disk the request file scenario made could not be undone, so its folder is left in place: '+$caseRoot)}
        if([IO.Directory]::Exists($dottedInstall)){[IO.Directory]::Delete($dottedInstall,$true)}
        if(Test-Path -LiteralPath $caseRoot){Remove-Item -LiteralPath $caseRoot -Recurse -Force}
    }
    Assert (-not(Test-Path -LiteralPath $caseRoot)) 'The request file scenario removes its folder'
    Assert ((Get-GovernorRoots) -ceq $governorRoots) 'The request file scenario leaves the real governor roots registry key as it was'
    if($failed.Count -gt 0){throw ('These request file checks failed: '+($failed -join '; '))}
    return
}
function Core([string]$CoreAction,[object]$Fields){
    $request=@{schemaVersion=1;repoRoot=$repoRoot}
    foreach($key in $Fields.Keys){$request[$key]=$Fields[$key]}
    if($CoreAction -eq 'cleanup-preview'){$script:reviewPaths+=$Fields.outputPath}
    $path=Join-Path $root ('request-'+[Guid]::NewGuid().ToString('N')+'.json')
    Write-RooIndustriesOperationJson $request $path
    $text=@(& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') $CoreAction $path) -join "`n"
    $exitCode=$LASTEXITCODE
    $result=$text|ConvertFrom-Json
    if($exitCode -ne 0 -or $result.status -ne 'completed'){throw ($CoreAction+' failed (exit '+$exitCode+'): '+$result.error.message)}
    return $result.data
}
function Get-HelperEnvironment {
    $null=Core 'cleanup-authority' @{repoRoot=$probeRepo;queueJournalPath=$queue;appId=$apps[0].appId}
    return @([IO.File]::ReadAllLines($helperLog))[-1]
}
$savedEnvironment=Save-RooIndustriesEnvironment 'ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT'
try {
    $guarded=@{CurrentUserKeys=@($registrationRoot,$dataRoot);MachineKeys=@($dataRoot);Folders=@($root,$unmarked)}
    Start-RooIndustriesFixtureGuard @guarded -Packages $storePattern
    New-RooIndustriesFixtureFolder $root
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$dataRoot
    $rootSecurity=[Security.AccessControl.DirectorySecurity]::new()
    $rootSecurity.SetAccessRuleProtection($true,$false)
    foreach($sid in 'S-1-5-18','S-1-5-32-544',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value){$rootSecurity.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    ([IO.DirectoryInfo]::new($root)).SetAccessControl($rootSecurity)
    Publish-RooIndustriesValidationHost $DotNetPath $repoRoot (Join-Path $root 'build') $hostDirectory @('-p:GovernorTestHooks=true')
    $hooks=@(Get-HostHooks $hostDirectory)
    Assert ($hooks.Count -eq 4) 'The test helper reads this run''s data folder, registry key and fixture marker and passes the fixture switch'
    $secured=@((@{schemaVersion=1;repoRoot=$repoRoot;operationsRoot=$operations;confirm=$true}|ConvertTo-Json -Compress)|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') 'operations-secure' '-') -join "`n"
    if(($secured|ConvertFrom-Json).status -ne 'completed'){throw ('The fixture recovery folder could not be protected: '+$secured)}
    $markers=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($dataRoot)
    try {$marked=$null -ne $markers -and $null -ne $markers.GetValue((Get-RooIndustriesDataRootMarkerName $operations))}
    finally {if($markers){$markers.Dispose()}}
    Assert $marked 'The recovery folder protection marker stays in this run''s registry key'
    $outside=Join-Path $root 'outside'
    $linked=Join-Path $root 'linked-data'
    [IO.Directory]::CreateDirectory($outside)|Out-Null
    New-Item -ItemType Junction -Path $linked -Target $outside|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$linked
    $statusBody=@{schemaVersion=1;repoRoot=$repoRoot}|ConvertTo-Json -Compress
    $hostDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    try {$reply=@($statusBody|& $DotNetPath $hostDll 'cleanup-exclusions-status' '-') -join "`n"}
    finally {$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder;[IO.Directory]::Delete($linked)}
    $refused=($reply|ConvertFrom-Json).error.message -like '*without links*'
    Assert $refused 'A test helper refuses a data folder reached through a link'
    [IO.Directory]::CreateDirectory($unmarked)|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$unmarked
    try {$reply=@($statusBody|& $DotNetPath $hostDll 'cleanup-exclusions-status' '-') -join "`n"}
    finally {$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder;[IO.Directory]::Delete($unmarked)}
    $refused=($reply|ConvertFrom-Json).error.message -like '*marked test fixture folder*'
    Assert $refused 'A test helper refuses a data folder outside a marked test fixture folder'
    $probeRepo=Join-Path $root 'probe-repo'
    $helperLog=Join-Path $root 'helper-environment.log'
    $probeScripts=Join-Path $probeRepo 'backend\scripts'
    $probeProfiles=Join-Path $probeRepo 'backend\profiles'
    foreach($folder in $probeScripts,$probeProfiles){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $probeProfiles
    $authority=@'
param([string]$QueueJournalPath,[string]$AppId,[switch]$AllowFixtureExecution)
$seen=[ordered]@{}
foreach($name in 'USERPROFILE','LOCALAPPDATA','APPDATA','TEMP','TMP','ComSpec'){
    $seen[$name]=[Environment]::GetEnvironmentVariable($name)
}
[IO.File]::AppendAllText('@LOG@',($seen|ConvertTo-Json -Compress)+[Environment]::NewLine)
& '@SCRIPTS@\Get-CleanupAuthority.ps1' -QueueJournalPath $QueueJournalPath -AppId $AppId -AllowFixtureExecution:$AllowFixtureExecution
'@
    $authority=$authority.Replace('@LOG@',$helperLog.Replace("'","''"))
    $authority=$authority.Replace('@SCRIPTS@',$PSScriptRoot.Replace("'","''"))
    [IO.File]::WriteAllText((Join-Path $probeScripts 'Get-CleanupAuthority.ps1'),$authority)
    $remover=Join-Path $root 'RooIndustriesHostRemover.exe'
    Add-Type @'
using System;
using System.IO;
using Microsoft.Win32;
public class RooIndustriesHostRemover {
 public static int Main(string[] args) {
  if(args.Length!=3 || !args[0].StartsWith(@"Software\RooIndustriesHostUninstallFixture-",StringComparison.Ordinal) || !args[2].StartsWith(@"Software\RooIndustriesHostFixture-",StringComparison.Ordinal) || !Path.GetFullPath(args[1]).StartsWith(Path.GetTempPath(),StringComparison.OrdinalIgnoreCase))return 2;
  Registry.CurrentUser.DeleteSubKeyTree(args[0],false);
  File.WriteAllText(Path.Combine(args[1],"vendor-created.txt"),"created by fixture vendor");
  using(var key=Registry.CurrentUser.CreateSubKey(args[2]))key.SetValue("VendorCreated",17,RegistryValueKind.DWord);
  return 0;
 }
}
'@ -OutputAssembly $remover -OutputType WindowsApplication
    foreach($label in @('One','Two')){
        $keyName='RooIndustriesHostFixture-'+$caseId+'-'+$label
        $display='Roo Industries Host '+$label+' '+$caseId.Substring(0,8)
        $install=Join-Path $root ($label+' application files')
        if($SharedQueuePaths -and $label -eq 'Two'){$install=Join-Path $apps[0].install 'Shared add-on'}
        [IO.Directory]::CreateDirectory($install)|Out-Null
        [IO.File]::WriteAllText((Join-Path $install 'preferences.txt'),$label+' original preferences')
        $dataPath=$dataRoot+'\'+$display
        $key=$hive.CreateSubKey($dataPath)
        try {$key.SetValue('Original',$label+' original registry',[Microsoft.Win32.RegistryValueKind]::String)}finally{$key.Dispose()}
        $shared=$hive.CreateSubKey($dataRoot+'\SharedReferences')
        try {$shared.SetValue($label,$install,[Microsoft.Win32.RegistryValueKind]::String)}finally{$shared.Dispose()}
        $registration=$hive.CreateSubKey($registrationRoot+'\'+$keyName)
        try {
            $registration.SetValue('DisplayName',$display);$registration.SetValue('Publisher','Roo Industries');$registration.SetValue('DisplayVersion','1.0');$registration.SetValue('InstallLocation',$install)
            $registration.SetValue('UninstallString',('"'+$remover+'" "'+$registrationRoot+'\'+$keyName+'" "'+$install+'" "'+$dataPath+'"'))
        } finally {$registration.Dispose()}
        $apps+=@{keyName=$keyName;displayName=$display;install=$install;dataPath=$dataPath;label=$label}
    }
    if($SharedQueuePaths){
        $key=$hive.OpenSubKey($apps[0].dataPath,$true)
        try {$key.SetValue('SharedOwner',$apps[1].install,[Microsoft.Win32.RegistryValueKind]::String)}finally{$key.Dispose()}
    }
    $fixtureApps=@{FixtureUninstallKey=$registrationRoot;AllowFixtureExecution=$true}
    $inventory=(& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') @fixtureApps)|ConvertFrom-Json
    Assert ($inventory.complete -eq $true) 'Production inventory explicitly reports complete ownership-provider reads'
    foreach($app in $apps){$matches=@($inventory.apps|Where-Object {$_.displayName -ceq $app.displayName});Assert ($matches.Count -eq 1) 'Disposable registration has one exact production inventory identity';$app.appId=$matches[0].appId}
    $planPath=Join-Path $root 'removal-review.json'
    $plan=(& (Join-Path $PSScriptRoot 'New-BulkUninstallPlan.ps1') -AppId @($apps|ForEach-Object {$_.appId}) -OutputPath $planPath @fixtureApps)|ConvertFrom-Json
    Assert ($plan.status -eq 'preview') 'Production removal planning accepts the exact disposable registry identities'
    $queue=Join-Path $root 'removal-journal.json'
    $claims=@{AllowFixtureExecution=$true;FixtureClaimRoot=$dataFolder}
    $removal=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $planPath -ReviewSha256 (Get-FileHash -LiteralPath $planPath -Algorithm SHA256).Hash -JournalPath $queue -ConfirmApply -ManualReviewApproved @claims)|ConvertFrom-Json
    Assert ($removal.status -eq 'cleanup-review-required' -and @($removal.data.entries|Where-Object {$_.attemptCount -ne 1 -or $_.state -ne 'removed'}).Count -eq 0) 'Both disposable vendor removers finish once through the production queue'
    if(-not $SharedQueuePaths -and -not $Scenario){
        $folderApp=Join-Path $root 'fixture-folder-app';[IO.Directory]::CreateDirectory($folderApp)|Out-Null;[IO.File]::WriteAllText((Join-Path $folderApp 'left.txt'),'left behind')
        $folderEntry=@{entryId='folder-app';appId='fixture:folder-app';displayName='Roo Industries fixture folder app';protected=$false
            appSnapshot=@{appId='fixture:folder-app';displayName='Roo Industries fixture folder app';installLocation=$folderApp};identity=@{kind='fixture';presencePath=(Join-Path $root 'folder-app.present')}}
        $folderQueue=Join-Path $root 'fixture-folder-journal.json'
        Write-RooIndustriesOperationJson @{schemaVersion=1;kind='bulk-uninstall-journal';plan=@{owner=Get-RooIndustriesOperationOwner;fixtureRoot=$root;entries=@($folderEntry)}
            entries=@(@{entryId='folder-app';appId='fixture:folder-app';state='already-absent';registrationAbsent=$true;attemptCount=0;invocation=$null})} $folderQueue
        $folderScan=Core 'cleanup-scan' @{queueJournalPath=$folderQueue;appId='fixture:folder-app'}
        $folderItem=@($folderScan.candidates|Where-Object {$_.target -eq $folderApp})
        Assert ($folderItem.Count -eq 1 -and @($folderItem[0].sharedOwners).Count -eq 0) 'The helper scan of a fixture folder removal names no installed app as a sharer'
    }
    if($SharedQueuePaths){
        $fresh=(& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') @fixtureApps)|ConvertFrom-Json
        Assert ($fresh.complete -eq $true -and @($fresh.apps|Where-Object {$_.appId -in @($apps.appId)}).Count -eq 0) 'Both shared-resource owners are absent from fresh installed inventory'
        $scan=Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$apps[0].appId}
        $folder=@($scan.candidates|Where-Object {$_.target -eq $apps[0].install})
        $key=@($scan.candidates|Where-Object {$_.registry.kind -eq 'key' -and $_.registry.keyPath -eq $apps[0].dataPath})
        Assert ($folder.Count -eq 1 -and $folder[0].sharedOwners -contains $apps[1].displayName) 'A removed, unselected queue peer still protects its nested installation files'
        Assert ($key.Count -eq 1 -and $key[0].sharedOwners -contains $apps[1].displayName) 'A removed queue peer still protects whole-key data that references its installation'
        foreach($candidate in @($folder[0],$key[0])){
            $reviewPath=Join-Path $root ([Guid]::NewGuid().ToString('N')+'-rejected-review.json')
            $rejected=$false
            try {Core 'cleanup-preview' @{queueJournalPath=$queue;appId=$apps[0].appId;itemIds=@($candidate.itemId);outputPath=$reviewPath;ownershipReviewed=$true;acceptKeyRecreation=$true}|Out-Null}
            catch {if($_.Exception.Message -notlike '*This leftover is protected, shared or has incomplete ownership evidence*'){throw};$rejected=$true}
            Assert ($rejected -and -not(Test-Path -LiteralPath $reviewPath)) 'Ownership confirmation cannot authorize another removed app''s shared resource'
        }
        $queueBytes=[IO.File]::ReadAllBytes($queue)
        try {
            foreach($invalid in @('missing','mismatched')){
                $changed=[Text.Encoding]::UTF8.GetString($queueBytes).TrimStart([char]0xfeff)|ConvertFrom-Json
                $peer=@($changed.plan.entries|Where-Object {$_.appId -eq $apps[1].appId})[0]
                if($invalid -eq 'missing'){$peer.PSObject.Properties.Remove('appSnapshot');$expected='Removal queue ownership metadata is incomplete.'}
                else {$peer.appSnapshot.appId=$apps[0].appId;$expected='Saved ownership metadata belongs to another queue entry.'}
                Write-RooIndustriesOperationJson $changed $queue
                $rejected=$false
                try {Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$apps[0].appId}|Out-Null}
                catch {if(-not $_.Exception.Message.EndsWith($expected)){throw};$rejected=$true}
                Assert $rejected ('Cleanup rejects '+$invalid+' ownership evidence for an unselected queue peer')
            }
        } finally {[IO.File]::WriteAllBytes($queue,$queueBytes)}
        $key=$hive.OpenSubKey($apps[0].dataPath)
        try {Assert ([IO.File]::ReadAllText((Join-Path $apps[1].install 'preferences.txt')) -eq 'Two original preferences' -and $key.GetValue('SharedOwner') -eq $apps[1].install) 'Rejected cleanup preserves the unselected app''s file and registry evidence'}finally{$key.Dispose()}
    } else {
        $noStore='The Store package checks need makeappx.exe from the Windows SDK'
        if(-not $makeappx -and $env:GITHUB_ACTIONS -eq 'true'){throw ($noStore+'.')}
        if(-not $makeappx){Write-Output ('SKIP '+$noStore+', which this PC does not have.')}
        if($makeappx){
            New-FixturePackage 'RooIndustries.FixtureNotes' '1.0.0.0'
            $listed=@(((& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') @fixtureApps)|ConvertFrom-Json).apps)
            $store=@($listed|Where-Object {$_.sourceType -eq 'appx'})
            $own=$store.Count -eq 1 -and $store[0].publisher -like $storePattern
            Assert $own 'A fixture inventory lists only the Store packages this run installed'
        }
        foreach($app in $apps){
            $authority=Core 'cleanup-authority' @{queueJournalPath=$queue;appId=$app.appId}
            Assert ($authority.providerQueryComplete -and -not $authority.registrationPresent -and -not $authority.removerRunning -and $authority.removalResolved) 'Native cleanup receives fresh authority from an actual completed remover journal'
            $clock=[Diagnostics.Stopwatch]::StartNew()
            $scan=Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$app.appId}
            Write-Output ('Scan '+$app.label+': '+[Math]::Round($clock.Elapsed.TotalSeconds,2)+' s; '+$scan.registryKeysVisited+' registry keys; '+@($scan.candidates).Count+' candidates; complete='+$scan.complete)
            foreach($scanError in @($scan.errors)){Write-Output ('SCAN_ERROR '+$app.label+': '+$scanError)}
            $selected=@($scan.candidates|Where-Object {($_.target -eq $app.install) -or ($_.registry.keyPath -eq $app.dataPath -and $_.registry.kind -eq 'key') -or ($_.registry.keyPath -eq ($dataRoot+'\SharedReferences') -and $_.registry.valueName -eq $app.label)})
            Assert ($selected.Count -eq 3 -and @($selected|Where-Object {$_.protected -or -not $_.ownershipComplete -or @($_.sharedOwners).Count -gt 0}).Count -eq 0) 'Broad discovery finds the owned folder, whole key and shared-container value'
            $reviewPath=Join-Path $root ($app.label+'-cleanup-review.json')
            $preview=Core 'cleanup-preview' @{queueJournalPath=$queue;appId=$app.appId;itemIds=@($selected|ForEach-Object {$_.itemId});outputPath=$reviewPath;ownershipReviewed=$true;acceptKeyRecreation=$true}
            $reviews+=@{preview=$preview;operation=@{previewPath=$reviewPath;reviewHash=(Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash;journalPath=(Join-Path $root ($app.label+'-cleanup-journal.json'))}}
            $map=Join-Path $reviewMaps ($reviews[-1].operation.reviewHash.ToLowerInvariant()+'.registrations.json')
            Assert (Test-Path -LiteralPath $map) ('The '+$app.label+' cleanup review fingerprints are saved in the test data folder')
        }
        $map=Join-Path $reviewMaps ($reviews[0].operation.reviewHash.ToLowerInvariant()+'.registrations.json')
        $mapBytes=[IO.File]::ReadAllBytes($map)
        $outsideMap=Join-Path $root 'outside-map.json'
        [IO.File]::WriteAllBytes($outsideMap,$mapBytes)
        $outsideHash=(Get-FileHash -LiteralPath $outsideMap).Hash
        [IO.File]::Delete($map)
        New-Item -ItemType SymbolicLink -Path $map -Target $outsideMap|Out-Null
        $apply=@{confirm=$true}+$reviews[0].operation
        try {$linkedMap=try {Core 'cleanup-apply' $apply;'applied'} catch {$_.Exception.Message}}
        finally {[IO.File]::Delete($map);[IO.File]::WriteAllBytes($map,$mapBytes)}
        $refused=$linkedMap -like '*marked test fixture folder*'
        $untouched=(Get-FileHash -LiteralPath $outsideMap).Hash -eq $outsideHash
        Assert ($refused -and $untouched) 'A linked cleanup review map is refused before the Host opens it'
        $dataOperations=Join-Path $dataFolder 'operations'
        $hadOperations=Test-Path -LiteralPath $dataOperations
        $probeOperation=[IO.Directory]::CreateDirectory((Join-Path $dataOperations 'link-probe')).FullName
        $journalLink=Join-Path $probeOperation 'journal.json'
        New-Item -ItemType SymbolicLink -Path $journalLink -Target $outsideMap|Out-Null
        try {$linkedJournal=try {Core 'cleanup-exclusions-status' @{};'read'} catch {$_.Exception.Message}}
        finally {
            [IO.File]::Delete($journalLink)
            [IO.Directory]::Delete($probeOperation)
            if(-not $hadOperations){[IO.Directory]::Delete($dataOperations)}
        }
        $refused=$linkedJournal -like '*marked test fixture folder*'
        $untouched=(Get-FileHash -LiteralPath $outsideMap).Hash -eq $outsideHash
        Assert ($refused -and $untouched) 'A linked operation journal in the test data folder is refused'
        $outsideRequest=Join-Path $root 'outside-request.json'
        [IO.File]::WriteAllText($outsideRequest,(@{schemaVersion=1;repoRoot=$repoRoot}|ConvertTo-Json -Compress))
        $requestHash=(Get-FileHash -LiteralPath $outsideRequest).Hash
        $requestLink=Join-Path $dataFolder 'linked-request.json'
        New-Item -ItemType SymbolicLink -Path $requestLink -Target $outsideRequest|Out-Null
        try {$readReply=@(& $DotNetPath $hostDll 'cleanup-exclusions-status' $requestLink) -join "`n"}
        finally {[IO.File]::Delete($requestLink)}
        $readRefused=($readReply|ConvertFrom-Json).error.message -like '*marked test fixture folder*'
        $untouched=(Get-FileHash -LiteralPath $outsideRequest).Hash -eq $requestHash
        Assert ($readRefused -and $untouched) 'A linked file the Host reads whole from the test data folder is refused'
        [IO.File]::Delete($outsideRequest)
        $outsideLogs=[IO.Directory]::CreateDirectory((Join-Path $root 'outside-logs')).FullName
        $linkedPolicy=Join-Path $root 'linked-policy'
        [IO.Directory]::CreateDirectory((Join-Path $linkedPolicy 'rules'))|Out-Null
        [IO.File]::WriteAllText((Join-Path $linkedPolicy 'rules\broken.json'),'not a rule')
        $policyLogs=Join-Path $linkedPolicy 'logs'
        New-Item -ItemType Junction -Path $policyLogs -Target $outsideLogs|Out-Null
        try {$policyReply=try {Core 'rules-list' @{policyRoot=$linkedPolicy};'listed'} catch {$_.Exception.Message}}
        finally {[IO.Directory]::Delete($policyLogs)}
        $refused=$policyReply -like '*marked test fixture folder*'
        $nothingOutside=@(Get-ChildItem -LiteralPath $outsideLogs -Force).Count -eq 0
        $name='A request policy root with a linked logs folder is refused before the Host writes'
        Assert ($refused -and $nothingOutside) $name
        Remove-Item -LiteralPath $linkedPolicy -Recurse -Force
        $cleanPolicy=[IO.Directory]::CreateDirectory((Join-Path $root 'clean-policy')).FullName
        $dataLink=Join-Path $dataFolder 'linked-probe'
        New-Item -ItemType Junction -Path $dataLink -Target $outsideLogs|Out-Null
        try {$startReply=try {Core 'rules-list' @{policyRoot=$cleanPolicy};'listed'} catch {$_.Exception.Message}}
        finally {[IO.Directory]::Delete($dataLink)}
        $refused=$startReply -like '*marked test fixture folder*'
        Assert $refused 'A link in the test data folder stops the Host before a request that never reads it'
        $catalogRepo=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-catalog-'+$caseId)
        $catalog=Join-Path $catalogRepo 'backend\profiles\protected-processes.json'
        [IO.Directory]::CreateDirectory((Split-Path $catalog -Parent))|Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $catalog
        $catalogHash=(Get-FileHash -LiteralPath $catalog).Hash
        $catalogRequest=Join-Path $root 'catalog-preview.json'
        $previewFields=@{schemaVersion=1;repoRoot=$catalogRepo;processId=$PID;controls=@{memoryPriority=5};outputPath=$catalog}
        Write-RooIndustriesOperationJson $previewFields $catalogRequest
        try {
            $catalogReply=@(& $DotNetPath $hostDll 'process-preview' $catalogRequest) -join "`n"
            $catalogExit=$LASTEXITCODE
            $catalogEntries=@(Get-ChildItem -LiteralPath $catalogRepo -Recurse -Force).Count
            $catalogKept=(Get-FileHash -LiteralPath $catalog).Hash -eq $catalogHash -and $catalogEntries -eq 3
        }
        finally {Remove-Item -LiteralPath $catalogRepo -Recurse -Force}
        $refused=$catalogExit -eq 1 -and ($catalogReply|ConvertFrom-Json).error.message -like '*marked test fixture folder*'
        Assert ($refused -and $catalogKept) 'A preview aimed at the app catalog the Host may read is refused before it writes'
        [IO.File]::Delete($catalogRequest)
        [IO.Directory]::Delete($cleanPolicy)
        [IO.Directory]::Delete($outsideLogs)
        [IO.File]::Delete($outsideMap)
        $batchPath=Join-Path $root 'batch-review.json'
        Core 'cleanup-batch-preview' @{cleanupOperations=@($reviews|ForEach-Object {$_.operation});outputPath=$batchPath}|Out-Null
        $batchJournal=Join-Path $operations 'batch-journal.json'
        $originalExclusions=Core 'cleanup-exclusions-status' @{}
        $protectedExclusions=@{paths=@($originalExclusions.exclusions.paths)+@((Join-Path $apps[0].install 'preferences.txt'));registry=@($originalExclusions.exclusions.registry)}
        $savedExclusions=Core 'cleanup-exclusions-save' @{exclusions=$protectedExclusions;expectedRevision=$originalExclusions.revision;confirm=$true}
        $markerRoot=Join-Path $root 'poisoned-environment'
        foreach($folder in 'profile','local','roaming','temp'){
            [IO.Directory]::CreateDirectory((Join-Path $markerRoot $folder))|Out-Null
        }
        $poison=[ordered]@{USERPROFILE=(Join-Path $markerRoot 'profile');LOCALAPPDATA=(Join-Path $markerRoot 'local');APPDATA=(Join-Path $markerRoot 'roaming');TEMP=(Join-Path $markerRoot 'temp');TMP=(Join-Path $markerRoot 'temp');ComSpec=(Join-Path $markerRoot 'cmd.exe')}
        $kept=@{};foreach($name in $poison.Keys){$kept[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
        $plainHelpers=Get-HelperEnvironment
        try {
            foreach($name in $poison.Keys){[Environment]::SetEnvironmentVariable($name,$poison[$name],'Process')}
            $poisonedHelpers=Get-HelperEnvironment
        } finally {foreach($name in $poison.Keys){[Environment]::SetEnvironmentVariable($name,$kept[$name],'Process')}}
        $seen=@(($poisonedHelpers|ConvertFrom-Json).PSObject.Properties.Value)
        $leaked=@($seen|Where-Object {$_ -like ($markerRoot+'*')})
        $message='A Host started with USERPROFILE, LOCALAPPDATA, APPDATA, TEMP, TMP and ComSpec pointing at marker values'
        $message+=' gives its helpers the same user folders as without them'
        Assert ($poisonedHelpers -ceq $plainHelpers -and $leaked.Count -eq 0) $message
        $excluded=Core 'cleanup-batch-apply' @{previewPath=$batchPath;reviewHash=(Get-FileHash -LiteralPath $batchPath).Hash;journalPath=$batchJournal;confirm=$true}
        Assert ($excluded.status -eq 'needsReconciliation' -and $excluded.entries[0].error -like '*Excluded path:*') 'The public batch endpoint enforces exclusions added after review'
        foreach($app in $apps){$key=$hive.OpenSubKey($app.dataPath);try{Assert ((Test-Path (Join-Path $app.install 'preferences.txt')) -and $null -ne $key) 'Late exclusions preserve both applications before deletion'}finally{if($key){$key.Dispose()}}}
        $null=Core 'cleanup-exclusions-save' @{exclusions=$originalExclusions.exclusions;expectedRevision=$savedExclusions.revision;confirm=$true}
        $batchHash=(Get-FileHash -LiteralPath $batchPath -Algorithm SHA256).Hash
        $batchApply=@{previewPath=$batchPath;reviewHash=$batchHash;journalPath=$batchJournal;confirm=$true}
        if($makeappx){
            $lookalike='A Store app named like a framework but not one by its manifest'
            $late=@(,@('RooIndustries.NET.Native.Framework.Lookalike',$lookalike))
            $late+=,@('RooIndustries.FixtureTools','A new Store app')
            foreach($case in $late){
                New-FixturePackage $case[0] '1.0.0.0'
                try {$stopped=Core 'cleanup-batch-apply' $batchApply}
                finally {Get-AppxPackage -Name $case[0] -Publisher $storePattern|Remove-AppxPackage}
                $refused=$stopped.status -eq 'needsReconciliation'
                $refused=$refused -and $stopped.entries[0].error -like '*ownership changed after review*'
                $intact=Test-Path -LiteralPath $apps[0].install
                $message=$case[1]+' registered after review stops the cleanup before any deletion'
                Assert ($refused -and $intact) $message
            }
            $frameworks='RooIndustries.FixtureFramework.One','RooIndustries.FixtureFramework.Two'
            foreach($name in $frameworks){New-FixturePackage $name '1.0.0.0' -Framework}
            New-FixturePackage 'RooIndustries.FixtureNotes' '1.0.1.0' -Needs $frameworks
            $notes=Get-AppxPackage -Name 'RooIndustries.FixtureNotes' -Publisher $storePattern
            $needs=@($notes.Dependencies|ForEach-Object {$_.Name}|Sort-Object) -join ','
            $message='The Store update registers two framework packages, then the app that now depends on them'
            Assert ($needs -ceq ($frameworks -join ',')) $message
        }
        $applied=Core 'cleanup-batch-apply' $batchApply
        Assert ($applied.status -eq 'applied') 'The public batch endpoint completes both reviewed cleanup operations'
        foreach($review in $reviews){
            $registry=Get-Content -LiteralPath $review.preview.registry.previewPath -Raw|ConvertFrom-Json
            $key=$hive.OpenSubKey($registry.receipt.keyPath)
            $owned=$registry.receipt.keyPath -like ($dataRoot+'\*') -and $null -ne $key
            if($key){$key.Dispose()}
            Assert $owned 'Registry cleanup receipts stay in this run''s registry key'
        }
        foreach($app in $apps){$key=$hive.OpenSubKey($app.dataPath);try{Assert (-not(Test-Path -LiteralPath $app.install) -and $null -eq $key) 'Independent Windows reads confirm the selected file and registry resources are absent'}finally{if($key){$key.Dispose()}}}
        [IO.File]::WriteAllText($exclusionPath,'{"schemaVersion":1}')
        $partial=Core 'cleanup-batch-restore' @{journalPath=$batchJournal;restoreAppIds=@($apps[0].appId);confirm=$true}
        Assert ($partial.status -eq 'partiallyRestored' -and (Test-Path $apps[0].install) -and -not(Test-Path $apps[1].install)) 'Public selective recovery works despite an unreadable exclusion policy and leaves the other app deleted'
        $restored=Core 'cleanup-batch-restore' @{journalPath=$batchJournal;confirm=$true}
        Assert ($restored.status -eq 'restored') 'The public batch endpoint restores the captured data'
        foreach($app in $apps){
            $key=$hive.OpenSubKey($app.dataPath)
            try {Assert ($key.GetValue('Original') -eq ($app.label+' original registry') -and $key.GetValue('VendorCreated') -eq 17 -and [IO.File]::ReadAllText((Join-Path $app.install 'vendor-created.txt')) -eq 'created by fixture vendor' -and [IO.File]::ReadAllText((Join-Path $app.install 'preferences.txt')) -eq ($app.label+' original preferences')) 'Recovery includes both original and vendor-created leftovers'}finally{$key.Dispose()}
        }
        if($makeappx){
            Remove-Item -LiteralPath $exclusionPath
            $scan=Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$apps[0].appId}
            $item=@($scan.candidates|Where-Object {$_.target -eq $apps[0].install})
            $earlierPath=Join-Path $root 'earlier-cleanup-review.json'
            $review=@{queueJournalPath=$queue;appId=$apps[0].appId;itemIds=@($item.itemId);outputPath=$earlierPath}
            $null=Core 'cleanup-preview' ($review+@{ownershipReviewed=$true;acceptKeyRecreation=$true})
            $earlierReview=(Get-FileHash -LiteralPath $earlierPath -Algorithm SHA256).Hash
            $earlier=@{previewPath=$earlierPath;reviewHash=$earlierReview}
            $earlier.journalPath=Join-Path $root 'earlier-cleanup-journal.json'
            Set-EarlierBuildFingerprints $earlier.reviewHash
            $earlierBatch=Join-Path $root 'earlier-batch-review.json'
            Core 'cleanup-batch-preview' @{cleanupOperations=@($earlier);outputPath=$earlierBatch}|Out-Null
            $earlierHash=(Get-FileHash -LiteralPath $earlierBatch -Algorithm SHA256).Hash
            $earlierJournal=Join-Path $operations 'earlier-batch-journal.json'
            $earlierApply=@{previewPath=$earlierBatch;reviewHash=$earlierHash;journalPath=$earlierJournal;confirm=$true}
            New-FixturePackage 'RooIndustries.FixtureTools' '1.0.0.0'
            try {$stopped=Core 'cleanup-batch-apply' $earlierApply}
            finally {Get-AppxPackage -Name 'RooIndustries.FixtureTools' -Publisher $storePattern|Remove-AppxPackage}
            $refused=$stopped.status -eq 'needsReconciliation'
            $refused=$refused -and $stopped.entries[0].error -like '*ownership changed after review*'
            $message='A new Store app registered after a review saved by the previous build stops the cleanup'
            Assert ($refused -and (Test-Path -LiteralPath $apps[0].install)) $message
            $applied=Core 'cleanup-batch-apply' $earlierApply
            $message='A review saved by the previous build applies on this build when no app changed'
            Assert ($applied.status -eq 'applied' -and -not(Test-Path -LiteralPath $apps[0].install)) $message
        }
    }
} finally {
    $maps=@();$removed=@()
    $teardown=@(
        {$script:maps=@(foreach($path in $reviewPaths){if(Test-Path -LiteralPath $path){Join-Path $reviewMaps ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()+'.registrations.json')}})},
        {Restore-RooIndustriesEnvironment $savedEnvironment},
        {Remove-FixturePackages},
        {[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($dataRoot,$false)},
        {$hive.DeleteSubKeyTree($registrationRoot,$false)},
        {$hive.DeleteSubKeyTree($dataRoot,$false);$hive.Dispose()},
        {$script:removed=@($maps|Where-Object {Test-Path -LiteralPath $_});foreach($map in $removed){Remove-Item -LiteralPath $map}},
        {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
    )
    $failures=@(foreach($step in $teardown){try{& $step}catch{$_}})
    if($failures.Count){throw $failures[0]}
}
$left=@(Test-Path -LiteralPath $root,('HKCU:\'+$dataRoot),('HKLM:\'+$dataRoot),('HKCU:\'+$registrationRoot))
Assert ($left -notcontains $true -and @($maps|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0) ('Host validation removes its registrations, receipts, markers, journals, '+$removed.Count+' review fingerprints and leftovers')
if(-not $SharedQueuePaths){& $PSCommandPath -DotNetPath $DotNetPath -SharedQueuePaths}
if(-not $SharedQueuePaths){& $PSCommandPath -DotNetPath $DotNetPath -Scenario RequestFiles}
