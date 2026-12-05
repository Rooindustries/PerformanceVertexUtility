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
function Get-TreeState([string]$Path){
    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        return @(Get-ChildItem -LiteralPath $Path -Recurse -Force|Sort-Object FullName|ForEach-Object {
            $_.FullName+$(if(-not $_.PSIsContainer){try {'|'+[BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($_.FullName)))} catch {'|unreadable'}})
        }) -join "`n"
    } finally {$sha.Dispose()}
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
    $stdinOnly='Requests must be passed on standard input.'
    $netNames=@(Get-ChildItem Env:|Where-Object {$_.Name -match '^(DOTNET_|COMPlus_|CORECLR_|COR_|COREHOST_)'}|ForEach-Object {[pscustomobject]@{name=$_.Name;value=$_.Value}})
    foreach($item in $netNames){Remove-Item -LiteralPath ('Env:\'+$item.name)}
    function Invoke-HostRaw([string]$Dll,[string]$HostAction,[string]$Argument,[string]$Body){
        $ErrorActionPreference='Continue'
        $output=@(if($Argument -eq '-'){$Body|& $DotNetPath $Dll $HostAction '-' 2>&1}else{& $DotNetPath $Dll $HostAction $Argument 2>&1})
        $code=$LASTEXITCODE
        $text=@($output|Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}) -join "`n"
        $diagnostics=@($output|Where-Object {$_ -is [Management.Automation.ErrorRecord]}|ForEach-Object {[string]$_}) -join "`n"
        $parsed=$null
        try {$parsed=$text|ConvertFrom-Json}catch{}
        return [pscustomobject]@{exit=$code;status=$parsed.status;message=$parsed.error.message;text=$text;stderr=$diagnostics}
    }
    $shells=@('powershell.exe')+@(Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1 -ExpandProperty Source)
    Write-Output ('Script cases run under '+($shells -join ' and '))
    function Invoke-Shipped([string]$Folder,[object[]]$Case){
        $ErrorActionPreference='Continue'
        foreach($shell in $shells){(@(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Folder $Case[0]) @($Case[1..($Case.Count-1)]) 2>&1|ForEach-Object {[string]$_}) -join '') -replace '\x1b\[[0-9;]*m',''}
    }
    function Invoke-ShippedCommand([string]$Run){
        $ErrorActionPreference='Continue'
        foreach($shell in $shells){(@(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $Run 2>&1|ForEach-Object {[string]$_}) -join '') -replace '\x1b\[[0-9;]*m',''}
    }
    function Test-Refused([object[]]$Outputs){return $Outputs.Count -eq $shells.Count -and -not @($Outputs|Where-Object {-not ([string]$_).Contains($refusal)}).Count}
    function Get-FileEvents {
        Start-Sleep -Milliseconds 250
        $seen=@(Get-Event|Where-Object {$_.SourceIdentifier -like 'request-files-*'})
        foreach($event in $seen){Remove-Event -EventIdentifier $event.EventIdentifier}
        return @($seen|ForEach-Object {$_.SourceEventArgs.FullPath})
    }
    $watcher=$null
    try {
        [IO.Directory]::CreateDirectory($caseRoot)|Out-Null
        $watcher=[IO.FileSystemWatcher]::new($caseRoot)
        $watcher.IncludeSubdirectories=$true
        foreach($kind in 'Created','Changed','Deleted','Renamed'){$null=Register-ObjectEvent -InputObject $watcher -EventName $kind -SourceIdentifier ('request-files-'+$kind)}
        $watcher.EnableRaisingEvents=$true
        $install=Join-Path $caseRoot 'install'
        $releaseHost=Join-Path $install 'backend\bin\optimizer'
        $buildRoot=$caseRoot+'-build'
        $build=Join-Path $buildRoot 'release'
        Publish-RooIndustriesValidationHost $DotNetPath $repoRoot $build $releaseHost @('-p:RooIndustriesRelease=true')
        $dll=Join-Path $releaseHost 'Optimizer.Host.dll'
        $applyActions=@('tweak-apply','tweak-restore','tweak-recover','process-apply','process-restore','cleanup-apply','cleanup-restore','cleanup-batch-apply','cleanup-batch-restore','cleanup-exclusions-save','rule-save','policy-stop','tweak-preview','tweak-catalog')
        $bareRepo=Join-Path $caseRoot 'bare-repo'
        [IO.Directory]::CreateDirectory((Join-Path $bareRepo 'backend\profiles'))|Out-Null
        $profiles=Join-Path $repoRoot 'backend\profiles\protected-processes.json'
        Copy-Item -LiteralPath $profiles -Destination (Join-Path $bareRepo 'backend\profiles')
        $bareFixture=Join-Path $caseRoot 'tweak-fixture.json'
        foreach($name in $applyActions){
            $body=@{schemaVersion=1;repoRoot=$bareRepo;confirm=$true;fixturePath=$bareFixture}|ConvertTo-Json -Compress
            $file=Join-Path $caseRoot ($name+'.json')
            [IO.File]::WriteAllText($file,$body)
            $viaFile=Invoke-HostRaw $dll $name $file ''
            Assert ($viaFile.exit -ne 0 -and $viaFile.status -eq 'failed' -and $viaFile.message -ceq $stdinOnly) ('A release helper refuses a request file for '+$name)
            $viaInput=Invoke-HostRaw $dll $name '-' $body
            Assert ($viaInput.message -cne $stdinOnly) ('A release helper still reads the same request from standard input for '+$name)
        }
        $echoRoot=Join-Path $caseRoot 'echo-root'
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\scripts'))|Out-Null
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\bin\optimizer'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-WindowsTweakRequest.ps1') -Destination (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1')
        [IO.File]::WriteAllText((Join-Path $echoRoot 'backend\bin\optimizer\Optimizer.Host.dll'),'fixture')
        [IO.File]::WriteAllText((Join-Path $echoRoot 'echo.cmd'),"@echo off`r`nmore > `"%~dp0stdin.txt`"`r`nexit /b 0`r`n")
        $echoBody='{"schemaVersion":1,"profileId":"echo","selections":[{"settingId":"a","optionId":"b"}]}'
        $echoFile=Join-Path $caseRoot 'echo-request.json'
        [IO.File]::WriteAllText($echoFile,$echoBody)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1') -Action Preview -RequestPath $echoFile -DotNetPath (Join-Path $echoRoot 'echo.cmd')|Out-Null
        $echoed=if(Test-Path -LiteralPath (Join-Path $echoRoot 'stdin.txt')){([IO.File]::ReadAllText((Join-Path $echoRoot 'stdin.txt'))).Trim()}else{''}
        Assert ($echoed -ceq $echoBody) 'The tweak request script hands the Host the request text on standard input, not its bytes as numbers'
        $policyRoot=Join-Path $caseRoot 'policy'
        $policyFile=Join-Path $caseRoot 'worker-request.json'
        [IO.File]::WriteAllText($policyFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;policyRoot=$policyRoot}|ConvertTo-Json -Compress))
        $policy=Invoke-HostRaw $dll 'policy-run' $policyFile ''
        Assert ($policy.exit -ne 0 -and $policy.message -clike '*protected rules folder*') 'A release helper still reads the scheduled governor request but only from its protected rules folder'
        $watchFile=Join-Path $caseRoot 'watch-request.json'
        [IO.File]::WriteAllText($watchFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;sessionRoot=$caseRoot;operationId='fixture'}|ConvertTo-Json -Compress))
        $watch=Invoke-HostRaw $dll 'protected-session-watch' $watchFile ''
        Assert ($watch.exit -ne 0 -and $watch.message -cne $stdinOnly) 'A release helper still reads a session request file but refuses it outside the protected recovery folder'
        $runFile=Join-Path $caseRoot 'run-request.json'
        [IO.File]::WriteAllText($runFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;sessionRoot=$caseRoot}|ConvertTo-Json -Compress))
        $run=Invoke-HostRaw $dll 'protected-session-run' $runFile ''
        Assert ($run.exit -ne 0 -and $run.message -cne $stdinOnly) 'A release helper still reads a session run file but refuses it outside the protected recovery folder'
        $statusBody=(@{schemaVersion=1;repoRoot=$repoRoot}|ConvertTo-Json -Compress)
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
        Assert ((Get-RooIndustriesAssemblyMetadata (Join-Path $releaseHost 'Optimizer.Core.dll'))['RooIndustriesFixtures'] -ceq 'refused') 'A release build of the helper carries the fixture refusal mark in its own metadata'
        $devInstall=Join-Path $caseRoot 'dev'
        $devHost=Join-Path $devInstall 'backend\bin\optimizer'
        Publish-RooIndustriesValidationHost $DotNetPath $repoRoot (Join-Path $buildRoot 'dev') $devHost
        $devCore=Join-Path $devHost 'Optimizer.Core.dll'
        Assert ((Get-RooIndustriesAssemblyMetadata $devCore)['RooIndustriesFixtures'] -ceq 'allowed') 'A development build of the helper carries the fixtures allowed mark'
        Assert ($hooks.Count -eq 0) 'A helper built without test hooks has no test data folder, registry key, fixture marker or fixture switch'
        $refusal='This build of the app does not accept test fixtures.'
        $fixtureStore=Join-Path $caseRoot 'tweak-store.json'
        $create=Invoke-HostRaw $dll 'tweak-fixture-create' '-' (@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;fixturePath=$fixtureStore}|ConvertTo-Json -Compress)
        Assert ($create.message -ceq $refusal -and -not (Test-Path -LiteralPath $fixtureStore)) 'A release helper refuses a request fixture path and creates nothing there'
        $routesRepo=Join-Path $caseRoot 'routes-repo'
        [IO.Directory]::CreateDirectory((Join-Path $routesRepo 'backend\catalogs'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $bareRepo 'backend\profiles') -Destination (Join-Path $routesRepo 'backend') -Recurse
        $routeRoot=Join-Path $caseRoot 'routes'
        $routes=[ordered]@{'file-acl'='permissions';'file-ownership'='permissions';'download-blocker'='blocked';hosts='adobe-block';timer='half-millisecond';'timer-startup'='enabled';'power-plan'='selection'}
        $settings=@(foreach($kind in $routes.Keys){
            $control=@{address=@{kind=$kind;target=('fixture:'+(Join-Path $routeRoot $kind));property=$routes[$kind]};value=$true;patch=$false}
            @{id=('route-'+$kind);name=$kind;category='System';description=$kind;minimumBuild=10240;maximumBuild=$null;editions=@('*');refresh='none'
                sources=@(@{product='Fixture';reference='fixture';evidence='fixture'});options=@(@{id='on';name='On';changes=@();controls=@($control)})}
        })
        $routeCatalog=@{schemaVersion=1;version='fixture-routes';settings=$settings;presets=@()}|ConvertTo-Json -Depth 12
        [IO.File]::WriteAllText((Join-Path $routesRepo 'backend\catalogs\windows-tweaks.json'),$routeCatalog)
        $status=Invoke-HostRaw $dll 'tweak-status' '-' (@{schemaVersion=1;repoRoot=$routesRepo}|ConvertTo-Json -Compress)
        $statusData=($status.text|ConvertFrom-Json).data
        foreach($kind in $routes.Keys){
            $setting=@($statusData.settings|Where-Object {$_.id -ceq ('route-'+$kind)})
            Assert ($setting.Count -eq 1 -and $setting[0].error -ceq $refusal) ('A release helper refuses a fixture target on the '+$kind+' route')
        }
        $timerRoot=Join-Path $routeRoot 'timer-sign-in'
        $autostart=Invoke-HostRaw $dll '--timer-autostart' $timerRoot ''
        Assert ($autostart.message -ceq $refusal) 'A release helper refuses a timer folder outside its own state folder'
        $launchFile=Join-Path $caseRoot 'timer-launch.json'
        [IO.File]::WriteAllText($launchFile,'not a launch file')
        $worker=Invoke-HostRaw $dll '--timer-worker' $launchFile ''
        Assert ($worker.message -ceq $refusal) 'A release helper refuses a timer launch file outside its own folders before opening it'
        Assert (-not (Test-Path -LiteralPath $routeRoot)) 'Refused fixture targets leave nothing behind'
        . (Join-Path $repoRoot 'tools\scripts\Release.Checks.ps1')
        $clean=$null
        try {Assert-ReleaseRefusesFixtures $repoRoot $install} catch {$clean=$_.Exception.Message}
        Assert ($null -eq $clean) 'The release build accepts a payload in which no file carries the fixtures allowed mark'
        $smuggled=Join-Path $install 'app\RooIndustries.OptimizationSuite.App.dll'
        [IO.Directory]::CreateDirectory((Split-Path $smuggled -Parent))|Out-Null
        Copy-Item -LiteralPath $devCore -Destination $smuggled
        $built=$null
        try {Assert-ReleaseRefusesFixtures $repoRoot $install} catch {$built=$_.Exception.Message} finally {Remove-Item -LiteralPath (Split-Path $smuggled -Parent) -Recurse -Force}
        Assert ($built -clike '*accept test fixtures: app\RooIndustries.OptimizationSuite.App.dll.') 'The release build fails when any file it ships carries the fixtures allowed mark'
        Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles') -Destination (Join-Path $install 'backend') -Recurse
        [IO.Directory]::CreateDirectory((Join-Path $install 'backend\catalogs'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\catalogs\nvidia-profile-inspector-nip-catalog.json') -Destination (Join-Path $install 'backend\catalogs')
        $shipped=Join-Path $install 'backend\scripts'
        [IO.Directory]::CreateDirectory($shipped)|Out-Null
        $listed=@(Get-Content -LiteralPath (Join-Path $repoRoot 'tools\release\shipped-scripts.txt')|ForEach-Object {$_.Trim()}|Where-Object {$_ -and -not $_.StartsWith('#')})
        foreach($name in $listed){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $shipped}
        [IO.Directory]::CreateDirectory((Join-Path $releaseHost 'en-US'))|Out-Null
        foreach($planted in 'en-US\Optimizer.Core.resources.dll','en-US\Optimizer.Core.dll.mui','Optimizer.Core.resources.dll'){
            Copy-Item -LiteralPath $devCore -Destination (Join-Path $releaseHost $planted)
        }
        $key='Software\RooIndustriesHostFixture-'+[Guid]::NewGuid().ToString('N')
        $folder=Join-Path $caseRoot 'fixture-folder'
        $journal=Join-Path $caseRoot 'fixture-journal.json'
        $request=Join-Path $caseRoot 'fixture-request.json'
        $shim=Join-Path $caseRoot 'fixture-shim.ps1'
        $out=Join-Path $caseRoot 'refused-output.json'
        [IO.File]::WriteAllText($request,(@{schemaVersion=1;appIds=@('fixture');fixtureRoot=$folder;outputPath=$out}|ConvertTo-Json -Compress))
        $savedRequest=Join-Path $caseRoot 'saved-request.json'
        [IO.File]::WriteAllText($savedRequest,(@{schemaVersion=1;appIds=@('fixture');allowFixtureExecution=$true;outputPath=$out}|ConvertTo-Json -Compress))
        $reviewedPlan=Join-Path $caseRoot 'reviewed-plan.json'
        [IO.File]::WriteAllText($reviewedPlan,(@{schemaVersion=1;status='preview';data=@{kind='bulk-uninstall-plan';queueId='fixture';owner=(Get-RooIndustriesOperationOwner);fixtureRoot=$folder;entries=@()}}|ConvertTo-Json -Depth 6 -Compress))
        $reviewedSha=(Get-FileHash -LiteralPath $reviewedPlan -Algorithm SHA256).Hash
        $opens=[hashtable]::Synchronized(@{opened=0;ready=$false;stop=$false})
        $probeName='roo-industries-open-probe-'+[Guid]::NewGuid().ToString('N')
        $probe='\\.\pipe\'+$probeName
        $inventoryRequest=Join-Path $caseRoot 'inventory-request.json'
        [IO.File]::WriteAllText($inventoryRequest,(@{schemaVersion=1;appIds=@('fixture');inventoryPath=$probe;outputPath=$out}|ConvertTo-Json -Compress))
        $listener=[PowerShell]::Create().AddScript({param($Name,$Opens)
            $pipe=[IO.Pipes.NamedPipeServerStream]::new($Name,[IO.Pipes.PipeDirection]::Out)
            try {$Opens.ready=$true;while($true){$pipe.WaitForConnection();if($Opens.stop){break};$Opens.opened++;$pipe.Disconnect()}} finally {$pipe.Dispose()}
        }).AddArgument($probeName).AddArgument($opens)
        $listening=$listener.BeginInvoke()
        for($wait=0;-not $opens.ready -and $wait -lt 200;$wait++){Start-Sleep -Milliseconds 50}
        Assert $opens.ready 'The saved file probe is listening'
        $savedManifest=Join-Path $caseRoot 'saved-manifest.json'
        [IO.File]::WriteAllText($savedManifest,(@{fixtureRoot=$folder;backupRoot=$folder;fileBackups=@(@{itemId='fixture';source=(Join-Path $folder 'a.txt');backupPath=(Join-Path $folder 'b.txt');type='file'})}|ConvertTo-Json -Depth 5 -Compress))
        $savedJournal=Join-Path $caseRoot 'saved-journal.json'
        [IO.File]::WriteAllText($savedJournal,(@{kind='bulk-uninstall-journal';plan=@{owner=(Get-RooIndustriesOperationOwner);fixtureRoot=$folder;entries=@()};entries=@()}|ConvertTo-Json -Depth 6 -Compress))
        $ordinaryPlan=Join-Path $caseRoot 'ordinary-plan.json'
        [IO.File]::WriteAllText($ordinaryPlan,(@{schemaVersion=1;status='preview';data=@{kind='bulk-uninstall-plan';queueId='ordinary';owner=(Get-RooIndustriesOperationOwner);entries=@()}}|ConvertTo-Json -Depth 6 -Compress))
        $ordinarySha=(Get-FileHash -LiteralPath $ordinaryPlan -Algorithm SHA256).Hash
        $fixtureQueue=Join-Path $caseRoot 'fixture-queue.json'
        [IO.File]::WriteAllText($fixtureQueue,(@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256=$ordinarySha;plan=@{queueId='ordinary';owner=(Get-RooIndustriesOperationOwner);fixtureRoot=$folder;entries=@()};entries=@()}|ConvertTo-Json -Depth 6 -Compress))
        $falseRequest=Join-Path $caseRoot 'false-request.json'
        [IO.File]::WriteAllText($falseRequest,(@{schemaVersion=1;appIds=@('fixture');allowFixtureExecution=$false;outputPath=$out}|ConvertTo-Json -Compress))
        $emptyRequest=Join-Path $caseRoot 'empty-request.json'
        [IO.File]::WriteAllText($emptyRequest,(@{schemaVersion=1;appIds=@('fixture');inventoryPath='';outputPath=$out}|ConvertTo-Json -Compress))
        $zeroRequest=Join-Path $caseRoot 'zero-request.json'
        [IO.File]::WriteAllText($zeroRequest,(@{schemaVersion=1;inputPath=$probe;reviewSha256=('0'*64);journalPath=(Join-Path $caseRoot 'zero-journal.json');timeoutSeconds=0;outputPath=$out}|ConvertTo-Json -Compress))
        $emptyKeyJournal=Join-Path $caseRoot 'empty-key-journal.json'
        [IO.File]::WriteAllText($emptyKeyJournal,(@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';plan=@{queueId='ordinary';owner=(Get-RooIndustriesOperationOwner);fixtureRoot='';fixtureUninstallKey='';entries=@()};entries=@()}|ConvertTo-Json -Depth 6 -Compress))
        $emptyKeyPlan=Join-Path $caseRoot 'empty-key-plan.json'
        [IO.File]::WriteAllText($emptyKeyPlan,(@{schemaVersion=1;status='preview';data=@{kind='bulk-uninstall-plan';queueId='ordinary';owner=(Get-RooIndustriesOperationOwner);fixtureRoot='';fixtureUninstallKey='';entries=@()}}|ConvertTo-Json -Depth 6 -Compress))
        $emptyKeySha=(Get-FileHash -LiteralPath $emptyKeyPlan -Algorithm SHA256).Hash
        $emptyShaderManifest=Join-Path $caseRoot 'empty-shader-manifest.json'
        [IO.File]::WriteAllText($emptyShaderManifest,(@{optimizationId='shader-cache-cleanup';fixtureRoot='';fileBackups=@()}|ConvertTo-Json -Compress))
        $remover=Join-Path $caseRoot 'replay-remover.txt'
        [IO.File]::WriteAllText($remover,'inert')
        $replayOfficial=Join-Path $caseRoot 'replay-official.json'
        [IO.File]::WriteAllText($replayOfficial,(@{schemaVersion=1;status='preview';commands=@(@{appId='fixture';displayName='Fixture';executable=$remover;arguments=@();commandLine=('"'+$remover+'"');executableSha256=('0'*64);blocked=$false;protected=$false;reviewRequired=$false});errors=@()}|ConvertTo-Json -Depth 6 -Compress))
        $replayCleanup=Join-Path $caseRoot 'replay-cleanup.json'
        [IO.File]::WriteAllText($replayCleanup,(@{schemaVersion=1;appId='fixture';items=@();errors=@()}|ConvertTo-Json -Compress))
        $replayShas=@($replayOfficial,$replayCleanup|ForEach-Object {(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash})
        $replayManifest=Join-Path $caseRoot 'replay-manifest.json'
        [IO.File]::WriteAllText($replayManifest,(@{schemaVersion=1;appId='fixture';officialPreviewSha256=$replayShas[0];cleanupManifestSha256=$replayShas[1];fixtureRoot=$folder;status='success';executionStarted=$true;officialRunnerAttempted=$true;fileBackups=@()}|ConvertTo-Json -Compress))
        $nvidiaExport=Join-Path $caseRoot 'nvidia-export.nip'
        [IO.File]::WriteAllText($nvidiaExport,'inert')
        $nvidiaRecords=@{}
        foreach($real in $true,$false){
            $nvidiaRecords[$real]=Join-Path $caseRoot ('nvidia-'+$(if($real){'real'}else{'mock'})+'-rollback.json')
            [IO.File]::WriteAllText($nvidiaRecords[$real],([ordered]@{manifestId='nvidia-nip-rollback-base-profile-20260101-000000';schemaVersion=1;productName='Roo Industries';actionId='drivers.nvidiaNip.rollbackManifest';profileId='base-profile';profileName='Base profile';createdAtUtc='2026-01-01T00:00:00Z';exportPath=$nvidiaExport;exportCommand=$null;restoreActionId='drivers.nvidiaNip.restoreProfile';rollbackSupported=$true;exportBeforeImportRequired=$true;exportCompleted=$true;importAttempted=$true;importCompleted=$true;nvpiExecutionAllowedNow=$real}|ConvertTo-Json -Compress))
        }
        $scriptCases=@(
            @('Get-InstalledAppInventory.ps1','-FixtureUninstallKey',$key,'-AllowFixtureExecution'),
            @('Get-CleanupAuthority.ps1','-QueueJournalPath',$probe,'-AppId','fixture','-AllowFixtureExecution'),
            @('Get-CleanupAuthority.ps1','-QueueJournalPath',$savedJournal,'-AppId','fixture'),
            @('New-BulkUninstallPlan.ps1','-AppId','fixture','-FixtureRoot',$folder),
            @('New-BulkUninstallPlan.ps1','-AppId','fixture','-FixtureUninstallKey',$key),
            @('Invoke-BulkUninstall.ps1','-JournalPath',$probe,'-FixtureClaimRoot',$folder),
            @('Invoke-BulkUninstall.ps1','-JournalPath',$probe,'-AllowFixtureExecution'),
            @('Invoke-BulkUninstall.ps1','-JournalPath',$savedJournal),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',$reviewedPlan,'-ReviewSha256',$reviewedSha,'-JournalPath',(Join-Path $caseRoot 'apply-journal.json'),'-ConfirmApply'),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$request),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$savedRequest),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$probe,'-AllowFixtureExecution'),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$probe,'-AppId','fixture','-FixtureDataRoot',$folder),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$probe,'-AppId','fixture','-FixtureMarkerKey',$key),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$probe,'-AppId','fixture','-FixtureUninstallKey',$key),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$savedJournal,'-AppId','fixture'),
            @('New-CleanupDeletionManifest.ps1','-AppId','fixture','-FixtureDataRoot',$folder),
            @('Invoke-UninstallCleanupApplyPackage.ps1','-FixtureRoot',$folder),
            @('Invoke-UninstallCleanupApplyPackage.ps1','-AllowFixtureClaims'),
            @('Invoke-UninstallCleanupApplyPackage.ps1','-DataRoot',$folder),
            @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$probe,'-AllowDisposableFixtureApply'),
            @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$probe,'-FixtureMarkerKey',$key),
            @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$savedManifest),
            @('Invoke-StutterOptimization.ps1','-ShaderCacheRoot',$folder,'-AllowDisposableFixtureApply'),
            @('Invoke-StutterOptimization.ps1','-ShaderCacheRoot',$folder),
            @('Invoke-StutterOptimization.ps1','-BackupRoot',$folder),
            @('Invoke-StutterOptimization.ps1','-OptimizationId','service-pause-preview','-ServiceShimPath',$shim),
            @('Invoke-StutterOptimizationRealExecutor.ps1','-OptimizationId','shader-cache-cleanup','-ShaderCacheRoot',$folder,'-AllowDisposableFixtureApply'),
            @('Invoke-StutterOptimizationRealExecutor.ps1','-OptimizationId','service-pause-preview','-ServiceShimPath',$shim),
            @('Restore-StutterOptimization.ps1','-RollbackManifestPath',$probe,'-AllowDisposableFixtureApply'),
            @('Restore-StutterOptimization.ps1','-RollbackManifestPath',$savedManifest),
            @('Preview-StutterOptimization.ps1','-ShaderCacheRoot',$folder),
            @('Preview-StutterOptimization.ps1','-MemorySnapshotPath',$shim),
            @('Preview-StutterOptimization.ps1','-TimerSnapshotPath',$shim),
            @('Preview-StutterOptimization.ps1','-PowerPlanSnapshotPath',$shim),
            @('Preview-StutterOptimization.ps1','-ServiceInventoryPath',$shim),
            @('Build-StandbyMemoryHelper.ps1','-HelperOutputPath',(Join-Path $caseRoot 'helper.exe')),
            @('Invoke-NvidiaNipExecutor.ps1','-ExecutorMode','Mock','-MockNvpiShimPath',$shim),
            @('Invoke-NvidiaNipExecutor.ps1','-HardwareInventoryPath',$shim),
            @('Preview-NvidiaNipProfile.ps1','-HardwareInventoryPath',$shim),
            @('Preview-NvidiaNipProfile.ps1','-NvpiExecutablePath',$shim),
            @('Preview-NvidiaNipProfile.ps1','-NipSourcePath',$shim),
            @('Restore-NvidiaNipProfile.ps1','-HardwareInventoryPath',$shim),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','-NvpiExecutablePath',$shim),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','-PreserveProbeArtifacts'),
            @('Preview-LeftoverScan.ps1','-AppId','fixture','-RulesPath',$shim),
            @('Invoke-CleanupExclusions.ps1','-DotNetPath',$shim),
            @('Invoke-ProtectedGameSession.ps1','-Action','Status','-DotNetPath',$shim),
            @('Invoke-ProtectedGameSession.ps1','-Action','Status','-HostDirectory',$folder),
            @('Apply-ProcessProfile.ps1','-ProfilePath',$probe),
            @('Apply-ProcessProfile.ps1','-StateRoot',$folder),
            @('Start-GameTuneSession.ps1','-ProfilePath',$probe),
            @('Start-GameTuneSession.ps1','-StateRoot',$folder),
            @('Get-GameTuneSessionStatus.ps1','-StateRoot',$folder),
            @('Stop-GameTuneSession.ps1','-StateRoot',$folder),
            @('Start-ProcessGovernorSession.ps1','-ProfilePath',$probe),
            @('Start-ProcessGovernorSession.ps1','-ForegroundProcessId',$PID),
            @('Start-ProcessGovernorSession.ps1','-StateRoot',$folder),
            @('Get-ProcessGovernorSessionStatus.ps1','-StateRoot',$folder),
            @('Stop-ProcessGovernorSession.ps1','-StateRoot',$folder),
            @('Get-AppClassification.ps1','-InventoryPath',$probe),
            @('Get-AppClassification.ps1','-PolicyPath',$probe),
            @('New-CleanupDeletionManifest.ps1','-AppId','fixture','-InventoryPath',$probe),
            @('New-CleanupDeletionManifest.ps1','-AppId','fixture','-PolicyPath',$probe),
            @('New-UninstallCleanupExecutionPlan.ps1','-AppId','fixture','-InventoryPath',$probe),
            @('New-UninstallCleanupExecutionPlan.ps1','-ScanPath',$probe),
            @('New-UninstallCleanupExecutionPlan.ps1','-AppId','fixture','-PolicyPath',$probe),
            @('Preview-LeftoverScan.ps1','-AppId','fixture','-PolicyPath',$probe),
            @('Preview-OfficialUninstall.ps1','-AppId','fixture','-InventoryPath',$probe),
            @('Preview-OfficialUninstall.ps1','-AppId','fixture','-PolicyPath',$probe),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','-CatalogPath',$probe),
            @('Invoke-NvidiaNipExecutor.ps1','-CatalogPath',$probe),
            @('Preview-NvidiaNipProfile.ps1','-CatalogPath',$probe),
            @('Restore-NvidiaNipProfile.ps1','-CatalogPath',$probe),
            @('Invoke-ProcessPolicyWorker.ps1','-Action','Status','-PolicyRoot',(Join-Path $caseRoot 'policy'),'-DotNetPath',$shim),
            @('Get-GameTuneSessionStatus.ps1','-SessionId','fixture'),
            @('Get-GameTuneSessionStatus.ps1','-SessionPath',$probe),
            @('Get-ProcessGovernorSessionStatus.ps1','-SessionId','fixture'),
            @('Get-ProcessGovernorSessionStatus.ps1','-SessionPath',$probe),
            @('New-UninstallCleanupExecutionPlan.ps1','-AppId','fixture','-OfficialPreviewPath',$probe),
            @('New-UninstallCleanupExecutionPlan.ps1','-AppId','fixture','-CleanupManifestPath',$probe),
            @('New-BulkUninstallPlan.ps1','-AppId','fixture','-InventoryPath',$probe),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$inventoryRequest),
            @('Invoke-BulkUninstall.ps1','-JournalPath',$probe,'-TimeoutSeconds','5'),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','-ExportPath',(Join-Path $caseRoot 'probe.nip')),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','-TimeoutSeconds','5'),
            @('Invoke-NvidiaNipExecutor.ps1','-TimeoutSeconds','5'),
            @('Invoke-StutterOptimizationRealExecutor.ps1','-OptimizationId','timer-resolution','-TimerDurationMilliseconds','50'),
            @('Invoke-StutterOptimizationRealExecutor.ps1','-OptimizationId','power-plan','-TimeoutSeconds','5'),
            @('Build-StandbyMemoryHelper.ps1','-TimeoutSeconds','5'),
            @('Invoke-TimerResolutionSession.ps1','-DurationMilliseconds','50'),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',$ordinaryPlan,'-ReviewSha256',$ordinarySha,'-JournalPath',$fixtureQueue,'-ConfirmApply'),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$falseRequest),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$emptyRequest),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Apply','-RequestPath',$zeroRequest,'-ConfirmApply'),
            @('Invoke-BulkUninstall.ps1','-JournalPath',$emptyKeyJournal),
            @('Get-CleanupAuthority.ps1','-QueueJournalPath',$emptyKeyJournal,'-AppId','fixture'),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$emptyKeyJournal,'-AppId','fixture'),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',$emptyKeyPlan,'-ReviewSha256',$emptyKeySha,'-JournalPath',(Join-Path $caseRoot 'empty-key-apply.json'),'-ConfirmApply'),
            @('Restore-StutterOptimization.ps1','-RollbackManifestPath',$emptyShaderManifest),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',$emptyKeyPlan,'-ReviewSha256',('0'*64),'-JournalPath',(Join-Path $caseRoot 'stale-apply.json'),'-ConfirmApply'),
            @('Restore-NvidiaNipProfile.ps1','-RollbackManifestPath',$nvidiaRecords[$false]),
            @('Invoke-NvidiaNipExecutor.ps1','-Operation','Restore','-ProfileId','base-profile','-RollbackManifestPath',$nvidiaRecords[$false]),
            @('Invoke-UninstallCleanupApplyPackage.ps1','-OfficialPreviewPath',$replayOfficial,'-CleanupManifestPath',$replayCleanup,'-RollbackManifestPath',$replayManifest,'-BackupRoot',(Join-Path $caseRoot 'replay-backup'),'-ApprovedAppId','fixture','-AllowedOfficialExecutablePath',$remover,'-OfficialPreviewSha256',$replayShas[0],'-CleanupManifestSha256',$replayShas[1],'-OfficialUninstallCommandApproved','-CleanupDeletionManifestApproved')
        )
        foreach($case in $scriptCases){
            if((Get-Command (Join-Path $shipped $case[0])).Parameters.ContainsKey('OutputPath')){$case=@($case)+@('-OutputPath',$out)}
            $treeBefore=Get-TreeState $caseRoot
            $opensBefore=$opens.opened
            $null=Get-FileEvents
            $output=Invoke-Shipped $shipped $case
            $touched=@(Get-FileEvents)
            Assert ((Test-Refused $output) -and -not (Test-Path -LiteralPath $out) -and (Get-TreeState $caseRoot) -ceq $treeBefore -and $opens.opened -eq $opensBefore -and $touched.Count -eq 0) ('A release install refuses '+$case[0]+' '+(@($case|Where-Object {$_ -like '-*' -and $_ -ne '-OutputPath'}) -join ' ')+(@($case|Where-Object {"$_".StartsWith($caseRoot) -and "$_".EndsWith('.json')}|ForEach-Object {' ('+[IO.Path]::GetFileName($_)+')'}) -join '')+' with the named message before it '+$(if($case -contains $probe){'opens the saved file or '})+'writes any file, even for a moment'+$(if($touched.Count){': '+($touched -join ', ')}))
            if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Force}
        }
        foreach($name in 'Restore-StutterOptimization.ps1','Restore-UninstallCleanupExecution.ps1'){
            $treeBefore=Get-TreeState $caseRoot
            $run="Set-Location -LiteralPath '"+$caseRoot+"';& '"+(Join-Path $shipped $name)+"' -RollbackManifestPath saved-manifest.json -OutputPath '"+$out+"'"
            $output=& {$ErrorActionPreference='Continue';foreach($shell in $shells){(@(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $run 2>&1|ForEach-Object {[string]$_}) -join '') -replace '\x1b\[[0-9;]*m',''}}
            Assert ((Test-Refused $output) -and -not (Test-Path -LiteralPath $out) -and (Get-TreeState $caseRoot) -ceq $treeBefore) ('A release install refuses '+$name+' given a relative path to a saved manifest that names fixture storage')
            if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Force}
        }
        foreach($name in @($listed|Where-Object {$_ -like '*.ps1'})){
            $path=Join-Path $shipped $name
            $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
            $parameters=@($ast.ParamBlock.Parameters)
            $guarded=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Assert-RooIndustriesFixtureBuild'},$true)|ForEach-Object {$_.FindAll({param($node) ($node -is [Management.Automation.Language.StringConstantExpressionAst] -or $node -is [Management.Automation.Language.VariableExpressionAst]) -and $node.Parent -isnot [Management.Automation.Language.BinaryExpressionAst] -and $node.Parent -isnot [Management.Automation.Language.MemberExpressionAst]},$true)}|ForEach-Object {if($_.Value){$_.Value}else{$_.VariablePath.UserPath}}|Where-Object {$_ -in $parameters.Name.VariablePath.UserPath}|Select-Object -Unique)
            foreach($inputName in $guarded){
                $required=@(foreach($parameter in $parameters){
                    $parameterName=$parameter.Name.VariablePath.UserPath
                    if($parameterName -eq $inputName -or -not @($parameter.Attributes|Where-Object {$_.TypeName.Name -eq 'Parameter' -and $_.NamedArguments.ArgumentName -contains 'Mandatory'}).Count){continue}
                    $set=@($parameter.Attributes|Where-Object {$_.TypeName.Name -eq 'ValidateSet'})
                    ' -'+$parameterName+' '''+$(if($set){$set[0].PositionalArguments[0].Value}elseif($parameter.StaticType -eq [int]){'1'}else{$probe})+''''
                })
                $parameter=@($parameters|Where-Object {$_.Name.VariablePath.UserPath -eq $inputName})[0]
                $value=if($parameter.StaticType -eq [switch]){':$false'}elseif($parameter.DefaultValue -and $parameter.DefaultValue.Extent.Text -notmatch '\$(?!false|true|null)'){' '+$parameter.DefaultValue.Extent.Text}elseif($parameter.StaticType -eq [string]){" ''"}elseif($parameter.StaticType.IsArray){' @()'}else{' 0'}
                $outputArgument=if($parameters.Name.VariablePath.UserPath -contains 'OutputPath'){" -OutputPath '"+$out+"'"}else{''}
                $treeBefore=Get-TreeState $caseRoot
                $opensBefore=$opens.opened
                $refused=Invoke-ShippedCommand ("& '"+$path+"' -"+$inputName+$value+($required -join '')+$outputArgument)
                Assert ((Test-Refused $refused) -and -not (Test-Path -LiteralPath $out) -and (Get-TreeState $caseRoot) -ceq $treeBefore -and $opens.opened -eq $opensBefore) ('A release install refuses '+$name+' -'+$inputName+' passed as'+$value+' because it was passed, whatever its value')
                if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Force}
            }
        }
        $owner=Get-RooIndustriesOperationOwner
        $interrupted=Join-Path $caseRoot 'interrupted'
        [IO.Directory]::CreateDirectory($interrupted)|Out-Null
        $saves=@{}
        function New-InterruptedSave([string]$Final,$Value){
            $temp=$Final+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
            [IO.File]::WriteAllText($temp,($Value|ConvertTo-Json -Depth 8 -Compress))
            [IO.File]::SetLastWriteTimeUtc($temp,[DateTime]::UtcNow.AddMinutes(-1))
            $saves[$Final]=$temp
            return $temp
        }
        $fixtureQueueSave=@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';plan=@{queueId='interrupted';owner=$owner;fixtureRoot=$folder;entries=@()};entries=@()}
        $interruptedPlan=New-InterruptedSave (Join-Path $interrupted 'plan.json') @{schemaVersion=1;status='preview';data=@{kind='bulk-uninstall-plan';queueId='interrupted';owner=$owner;fixtureRoot=$folder;entries=@()}}
        $null=New-InterruptedSave (Join-Path $interrupted 'request.json') @{schemaVersion=1;appIds=@('fixture');fixtureRoot=$folder}
        foreach($name in 'authority','leftovers','status'){$null=New-InterruptedSave (Join-Path $interrupted ($name+'.json')) $fixtureQueueSave}
        $null=New-InterruptedSave (Join-Path $interrupted 'resume.json') @{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256=$ordinarySha;plan=@{queueId='ordinary';owner=$owner;fixtureRoot=$folder;entries=@()};entries=@()}
        $bothPlan=New-InterruptedSave (Join-Path $interrupted 'both-plan.json') @{schemaVersion=1;status='preview';data=@{kind='bulk-uninstall-plan';queueId='ordinary';owner=$owner;entries=@()}}
        $null=New-InterruptedSave (Join-Path $interrupted 'both-journal.json') @{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256='';plan=@{queueId='ordinary';owner=$owner;fixtureRoot='';fixtureUninstallKey='';entries=@()};entries=@()}
        $recoveryCases=@(
            @('Get-CleanupAuthority.ps1','-QueueJournalPath',(Join-Path $interrupted 'authority.json'),'-AppId','fixture'),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',(Join-Path $interrupted 'leftovers.json'),'-AppId','fixture'),
            @('Invoke-BulkUninstall.ps1','-JournalPath',(Join-Path $interrupted 'status.json')),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',(Join-Path $interrupted 'plan.json'),'-ReviewSha256',(Get-FileHash -LiteralPath $interruptedPlan -Algorithm SHA256).Hash,'-JournalPath',(Join-Path $caseRoot 'interrupted-apply.json'),'-ConfirmApply'),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',(Join-Path $interrupted 'request.json')),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',$ordinaryPlan,'-ReviewSha256',$ordinarySha,'-JournalPath',(Join-Path $interrupted 'resume.json'),'-ConfirmApply'),
            @('Invoke-BulkUninstall.ps1','-Action','Apply','-InputPath',(Join-Path $interrupted 'both-plan.json'),'-ReviewSha256',(Get-FileHash -LiteralPath $bothPlan -Algorithm SHA256).Hash,'-JournalPath',(Join-Path $interrupted 'both-journal.json'),'-ConfirmApply')
        )
        foreach($case in $recoveryCases){
            if((Get-Command (Join-Path $shipped $case[0])).Parameters.ContainsKey('OutputPath')){$case=@($case)+@('-OutputPath',$out)}
            $finals=@($case|Where-Object {$saves.ContainsKey("$_")})
            $treeBefore=Get-TreeState $caseRoot
            $null=Get-FileEvents
            $output=Invoke-Shipped $shipped $case
            $touched=@(Get-FileEvents|Where-Object {$_ -notin @($finals)+@($finals|ForEach-Object {$saves[$_];Split-Path $_ -Parent})})
            foreach($final in $finals){if((Test-Path -LiteralPath $final) -and -not (Test-Path -LiteralPath $saves[$final])){[IO.File]::Move($final,$saves[$final])}}
            $null=Get-FileEvents
            Assert ((Test-Refused $output) -and -not (Test-Path -LiteralPath $out) -and (Get-TreeState $caseRoot) -ceq $treeBefore -and $touched.Count -eq 0) ('A release install refuses an interrupted save for '+$case[0]+' '+$case[1..2]+' '+(@($finals|ForEach-Object {[IO.Path]::GetFileName($_)}) -join ' and ')+' that names fixture storage, moves only those saved bytes into place and creates no other file'+$(if($touched.Count){': '+($touched -join ', ')}))
            if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Force}
        }
        $ordinaryQueue=Join-Path $interrupted 'ordinary.json'
        $null=New-InterruptedSave $ordinaryQueue @{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';plan=@{queueId='interrupted';owner=$owner;entries=@()};entries=@()}
        $output=Invoke-Shipped $shipped @('Get-CleanupAuthority.ps1','-QueueJournalPath',$ordinaryQueue,'-AppId','fixture')
        Assert ((Test-Path -LiteralPath $ordinaryQueue -PathType Leaf) -and -not @($output|Where-Object {$_.Contains($refusal)}).Count) 'A release install still recovers an interrupted ordinary save into place'
        $cleared=@(foreach($shell in $shells){
            $resume=Join-Path $interrupted ('dismissed-'+[IO.Path]::GetFileNameWithoutExtension($shell)+'.json')
            $null=New-InterruptedSave $resume @{schemaVersion=1;kind='bulk-uninstall-journal';status='dismissed';reviewSha256=$ordinarySha;plan=@{queueId='ordinary';owner=$owner;entries=@()};entries=@()}
            $null=& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $shipped 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $ordinaryPlan -ReviewSha256 $ordinarySha -JournalPath $resume -ConfirmApply -OutputPath $out 2>&1}
            if(Test-Path -LiteralPath $out){[IO.File]::ReadAllText($out)|ConvertFrom-Json;Remove-Item -LiteralPath $out -Force}
            ([IO.File]::ReadAllText($resume)|ConvertFrom-Json).status
        })
        Assert ($cleared.Count -eq 2*$shells.Count -and -not @($cleared|Where-Object {$_ -isnot [string] -and ($_.status -ne 'failed' -or "$($_.errors.message)" -notlike '*was cleared*')}).Count -and -not @($cleared|Where-Object {$_ -is [string] -and $_ -ne 'dismissed'}).Count) 'A confirmed Apply resumes a cleared list from its interrupted save and keeps it cleared'
        Remove-Item -LiteralPath $interrupted -Recurse -Force
        $missing=Join-Path $caseRoot 'missing\saved.json'
        $malformedRecord=Join-Path $caseRoot 'nvidia-malformed-rollback.json'
        [IO.File]::WriteAllText($malformedRecord,'{"actionId":')
        foreach($case in @(
            @('Invoke-BulkUninstall.ps1','-Action','Status','-JournalPath',$missing),
            @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$missing,'-AppId','fixture'),
            @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$missing),
            @('Restore-StutterOptimization.ps1','-RollbackManifestPath',$missing),
            @('Invoke-NvidiaNipExecutor.ps1','-Operation','Restore','-ProfileId','base-profile','-RollbackManifestPath',$malformedRecord),
            @('Restore-NvidiaNipProfile.ps1','-RollbackManifestPath',$malformedRecord))){
            $reports=@(foreach($shell in $shells){
                $null=& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $shipped $case[0]) @($case[1..($case.Count-1)]) -OutputPath $out 2>&1}
                if(Test-Path -LiteralPath $out){[IO.File]::ReadAllText($out)|ConvertFrom-Json;Remove-Item -LiteralPath $out -Force}
            })
            Assert ($reports.Count -eq $shells.Count -and -not @($reports|Where-Object {$_.status -ne 'failed' -or "$($_.errors|ConvertTo-Json -Depth 8)".Contains($refusal)}).Count) ('A release install still writes the requested failure report when '+$case[0]+' cannot read its saved file')
        }
        $recordText=[IO.File]::ReadAllText($nvidiaRecords[$true])
        $exportText=[IO.File]::ReadAllText($nvidiaExport)
        $kept=@(foreach($target in $nvidiaRecords[$true],$nvidiaExport){
            $null=Invoke-Shipped $shipped @('Invoke-NvidiaNipExecutor.ps1','-Operation','Restore','-ProfileId','missing-profile','-RollbackManifestPath',$nvidiaRecords[$true],'-OutputPath',$target)
            [IO.File]::ReadAllText($nvidiaRecords[$true]) -ceq $recordText -and [IO.File]::ReadAllText($nvidiaExport) -ceq $exportText
        })
        Assert ($kept.Count -eq 2 -and -not @($kept|Where-Object {-not $_}).Count) 'A release install never writes the NVIDIA failure report over the rollback record or the export it names'
        $aliasTarget=Join-Path $caseRoot 'nvidia-real'
        $alias=Join-Path $caseRoot 'nvidia-alias'
        $linkedExport=Join-Path $aliasTarget 'export.nip'
        [IO.Directory]::CreateDirectory($aliasTarget)|Out-Null
        [IO.File]::WriteAllText($linkedExport,'inert')
        $linkedRecord=Join-Path $caseRoot 'nvidia-linked-rollback.json'
        $linked=[IO.File]::ReadAllText($nvidiaRecords[$true])|ConvertFrom-Json
        $linked.exportPath=Join-Path $alias 'export.nip'
        [IO.File]::WriteAllText($linkedRecord,($linked|ConvertTo-Json -Compress))
        try {
            New-Item -ItemType Junction -Path $alias -Target $aliasTarget|Out-Null
            $linkedKept=@(foreach($profileId in 'base-profile','missing-profile'){foreach($case in @(
                @('Invoke-NvidiaNipExecutor.ps1','-Operation','Restore','-ProfileId',$profileId,'-RollbackManifestPath',$linkedRecord,'-OutputPath',$linkedExport),
                @('Restore-NvidiaNipProfile.ps1','-ProfileId',$profileId,'-RollbackManifestPath',$linkedRecord,'-OutputPath',$linkedExport))){
                $null=Invoke-Shipped $shipped $case
                [IO.File]::ReadAllText($linkedExport) -ceq 'inert'
            }})
        } finally {if([IO.Directory]::Exists($alias)){[IO.Directory]::Delete($alias)}}
        Assert ($linkedKept.Count -eq 4 -and -not @($linkedKept|Where-Object {-not $_}).Count) 'A release install never writes an NVIDIA report to an output path that passes the first path check and fails a later one'
        $onceOut=Join-Path $caseRoot 'nvidia-once-output.json'
        $once=@(foreach($case in @(@('Invoke-NvidiaNipExecutor.ps1','-Operation Restore'),@('Restore-NvidiaNipProfile.ps1',''))){
            $null=Invoke-ShippedCommand ("function Get-Item {if(@(`$args) -contains '"+$onceOut+"' -and ++`$global:outputChecks -eq 2){throw [IO.IOException]::new('A later path check failed.')};Microsoft.PowerShell.Management\Get-Item @args};& '"+(Join-Path $shipped $case[0])+"' "+$case[1]+" -ProfileId base-profile -RollbackManifestPath '"+$nvidiaRecords[$true]+"' -OutputPath '"+$onceOut+"'")
            -not (Test-Path -LiteralPath $onceOut)
        })
        Assert ($once.Count -eq 2 -and -not @($once|Where-Object {-not $_}).Count) 'A release install never writes an NVIDIA report to an output path a later path check rejected, even when the error handler would accept it on a second look'
        function Get-LateState {param([string]$Path)
            @(Get-ChildItem -LiteralPath $Path -Force|Sort-Object Name|ForEach-Object {
                $digest=try {(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash} catch {'unreadable'}
                $_.Name+'|'+$digest+'|'+$_.CreationTimeUtc.Ticks+'|'+$_.LastWriteTimeUtc.Ticks
            }) -join "`n"
        }
        $late=Join-Path $caseRoot 'late'
        [IO.Directory]::CreateDirectory($late)|Out-Null
        $lateRunner=Join-Path $late 'run.ps1'
        [IO.File]::WriteAllText($lateRunner,("param([string]`$Spec)`n`$ErrorActionPreference='Stop'`n`$global:LateSpec=[IO.File]::ReadAllText(`$Spec)|ConvertFrom-Json`nfunction global:Get-LateState {"+${function:Get-LateState}+"}`n"+@'
function global:ConvertFrom-Json {
    [CmdletBinding()]param([Parameter(ValueFromPipeline=$true)]$InputObject)
    process {
        $InputObject|Microsoft.PowerShell.Utility\ConvertFrom-Json
        if($null -eq $global:LateBefore -and ([string]$InputObject).Contains($global:LateSpec.marker)){
            [IO.File]::WriteAllText($global:LateSpec.final,$global:LateSpec.fixture)
            $global:LateBefore=Get-LateState $global:LateSpec.directory
            [IO.File]::WriteAllText($global:LateSpec.before,$global:LateBefore)
        }
    }
}
$named=@{}
foreach($property in $global:LateSpec.arguments.PSObject.Properties){$named[$property.Name]=$property.Value}
$global:LateBefore=$null
try {$null=& $global:LateSpec.script @named;'late:ran'} catch {'late:'+$_.Exception.Message}
'late:held='+($null -ne $global:LateBefore -and (Get-LateState $global:LateSpec.directory) -ceq $global:LateBefore -and -not [IO.File]::Exists($global:LateSpec.final+'.lock'))
'@))
        $lateRemover=Join-Path $late 'remover.txt'
        [IO.File]::WriteAllText($lateRemover,'inert')
        $lateOfficial=Join-Path $late 'official.json'
        [IO.File]::WriteAllText($lateOfficial,(@{schemaVersion=1;status='preview';commands=@(@{appId='fixture';displayName='Fixture';executable=$lateRemover;arguments=@();commandLine=('"'+$lateRemover+'"');executableSha256=('0'*64);blocked=$false;protected=$false;reviewRequired=$false});errors=@()}|ConvertTo-Json -Depth 6 -Compress))
        $lateCleanup=Join-Path $late 'cleanup.json'
        [IO.File]::WriteAllText($lateCleanup,(@{schemaVersion=1;appId='fixture';items=@();errors=@()}|ConvertTo-Json -Compress))
        $lateShas=@($lateOfficial,$lateCleanup|ForEach-Object {(Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant()})
        $lateJournal=@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256=$ordinarySha;plan=@{queueId='ordinary';owner=$owner;fixtureRoot='';entries=@()};entries=@()}
        $lateRecord=@{schemaVersion=1;manifestId='cleanup-rollback-late';appId='fixture';officialPreviewSha256=$lateShas[0];cleanupManifestSha256=$lateShas[1];fixtureRoot='';status='success';executionStarted=$true;fileBackups=@()}
        $lateCases=@(
            @{name='removal Apply';file='journal.json';saved=$lateJournal;marker='bulk-uninstall-journal';arguments=@{Action='Apply';InputPath=$ordinaryPlan;ReviewSha256=$ordinarySha;ConfirmApply=$true}},
            @{name='removal Dismiss';file='journal.json';saved=$lateJournal;marker='bulk-uninstall-journal';arguments=@{Action='Dismiss';ConfirmApply=$true}},
            @{name='removal Reconcile';file='journal.json';saved=$lateJournal;marker='bulk-uninstall-journal';arguments=@{Action='Reconcile';ConfirmApply=$true}},
            @{name='cleanup Apply';file='rollback.json';saved=$lateRecord;marker='cleanup-rollback-late';arguments=@{OfficialPreviewPath=$lateOfficial;CleanupManifestPath=$lateCleanup;ApprovedAppId='fixture';OfficialPreviewSha256=$lateShas[0];CleanupManifestSha256=$lateShas[1];ExecutorMode='Real';AllowedOfficialExecutablePath=$lateRemover;BackupRoot=(Join-Path $late 'backup');ConfirmApply=$true;OfficialUninstallCommandApproved=$true;CleanupDeletionManifestApproved=$true;UserApproved=$true;AllowRealSystemExecution=$true}}
        )
        $lateIndex=0
        foreach($case in $lateCases){
            $held=@(foreach($shell in $shells){
                $lateIndex++
                $directory=Join-Path $late ([string]$lateIndex)
                [IO.Directory]::CreateDirectory($directory)|Out-Null
                $final=Join-Path $directory $case.file
                $report=Join-Path $directory 'report.json'
                [IO.File]::WriteAllText($final,($case.saved|ConvertTo-Json -Depth 8 -Compress))
                $fixture=$case.saved.Clone()
                if($case.file -eq 'journal.json'){$fixture.plan=$fixture.plan.Clone();$fixture.plan.fixtureRoot=$folder}else{$fixture.fixtureRoot=$folder}
                $arguments=$case.arguments.Clone();$arguments.OutputPath=$report
                if($case.file -eq 'journal.json'){$arguments.JournalPath=$final}else{$arguments.RollbackManifestPath=$final}
                $spec=Join-Path $late ([string]$lateIndex+'.json')
                $before=Join-Path $late ([string]$lateIndex+'.before')
                [IO.File]::WriteAllText($spec,(@{script=(Join-Path $shipped $(if($case.file -eq 'journal.json'){'Invoke-BulkUninstall.ps1'}else{'Invoke-UninstallCleanupApplyPackage.ps1'}));arguments=$arguments;final=$final;fixture=($fixture|ConvertTo-Json -Depth 8 -Compress);directory=$directory;marker=$case.marker;before=$before}|ConvertTo-Json -Depth 8))
                $lines=@(& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $lateRunner -Spec $spec 2>&1|ForEach-Object {[string]$_}})
                $saved=Test-Path -LiteralPath $before
                if(-not ($saved -and ($lines -contains ('late:'+$refusal)) -and ($lines -contains 'late:held=True') -and (Get-LateState $directory) -ceq [IO.File]::ReadAllText($before) -and -not (Test-Path -LiteralPath $report))){
                    [IO.Path]::GetFileNameWithoutExtension($shell)+': save landed '+$saved+'; '+(@($lines|Where-Object {$_ -like 'late:*'}) -join '; ')+$(if(Test-Path -LiteralPath $report){'; report '+(@(([IO.File]::ReadAllText($report)|ConvertFrom-Json).errors|ForEach-Object {$_.message}) -join ' ')})
                }
            })
            Assert ($held.Count -eq 0) ('A release install refuses '+$case.name+' when a fixture save lands after its first read and before its locked read, releases its own lock and leaves the folder byte-identical (names, bytes, file times) with no report'+$(if($held.Count){': '+($held -join ' | ')}))
        }
        $null=Get-FileEvents
        $appRequest=Join-Path $caseRoot 'app-request.json'
        [IO.File]::WriteAllText($appRequest,(@{schemaVersion=1;appIds=@('fixture');includeAllAppxUsers=$false}|ConvertTo-Json -Compress))
        $ordinaryJournal=Join-Path $caseRoot 'ordinary-journal.json'
        [IO.File]::WriteAllText($ordinaryJournal,(@{schemaVersion=1;kind='bulk-uninstall-journal';status='ready';reviewSha256=$ordinarySha;plan=@{queueId='ordinary';owner=$owner;fixtureRoot='';entries=@()};entries=@()}|ConvertTo-Json -Depth 6 -Compress))
        $ordinaryManifest=Join-Path $caseRoot 'ordinary-manifest.json'
        [IO.File]::WriteAllText($ordinaryManifest,(@{manifestId='ordinary';fixtureRoot='';realSystemRollback=$true;fileBackups=@()}|ConvertTo-Json -Compress))
        foreach($case in @(
            @('Invoke-BulkUninstall.ps1','-JournalPath',$ordinaryJournal),
            @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$ordinaryManifest),
            @('Invoke-OptimizerRequest.ps1','-Feature','BulkUninstall','-Action','Preview','-RequestPath',$appRequest),
            @('Invoke-NvidiaNipExecutor.ps1','-Operation','Apply','-ProfileId','base-profile','-ExecutorMode','Preview','-ConfirmApply'),
            @('Invoke-NvidiaNipExecutor.ps1','-Operation','Restore','-ProfileId','base-profile','-RollbackManifestPath',$nvidiaRecords[$true]))){
            $output=Invoke-Shipped $shipped $case
            Assert ($output.Count -eq $shells.Count -and -not @($output|Where-Object {$_.Contains($refusal)}).Count) ('A release install runs '+$case[0]+' with the app''s own arguments without the fixture refusal')
        }
        $bound=@(foreach($shell in $shells){
            $null=& {$ErrorActionPreference='Continue';& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $shipped 'Restore-NvidiaNipProfile.ps1') -RollbackManifestPath $nvidiaRecords[$true] -OutputPath $out 2>&1}
            if(Test-Path -LiteralPath $out){@(([IO.File]::ReadAllText($out)|ConvertFrom-Json).gates|Where-Object {$_.gateId -eq 'rollback-manifest-bound'})[0].satisfied;Remove-Item -LiteralPath $out -Force}
        })
        Assert ($bound.Count -eq $shells.Count -and -not @($bound|Where-Object {$_ -ne $true}).Count) 'A release install binds the rollback record a real NVIDIA apply saves, in the shape versions 0.10 to 0.11.2 wrote'
        $pauseState=Join-Path $caseRoot 'game-tune-state'
        [IO.Directory]::CreateDirectory($pauseState)|Out-Null
        [IO.File]::WriteAllText((Join-Path $pauseState 'test-pause-ms.txt'),'60000')
        [IO.File]::WriteAllText((Join-Path $install 'backend\test-hooks.enabled'),'')
        $pauseRun="`$ErrorActionPreference='Stop';. '"+(Join-Path $shipped 'GameTuneSession.Common.ps1')+"';function Start-Sleep {'slept'};function Test-Path {`$global:probed='probed';Microsoft.PowerShell.Management\Test-Path @args};Wait-RooIndustriesGameTuneTestPause '"+$pauseState+"';`$global:probed;'checked'"
        $pause=@(& {$ErrorActionPreference='Continue';foreach($shell in $shells){@(& $shell -NoProfile -NonInteractive -Command $pauseRun 2>&1|ForEach-Object {[string]$_}) -join ''}})
        Assert ($pause.Count -eq $shells.Count -and -not @($pause|Where-Object {-not $_.Contains('checked') -or $_.Contains('slept') -or $_.Contains('probed')}).Count) 'A release install ignores the Game Tune test pause marker and state file without looking for them'
        $inventory=@('Get-InstalledAppInventory.ps1','-FixtureUninstallKey',$key,'-AllowFixtureExecution')
        $variantHost=Join-Path $caseRoot 'variant\backend\bin\optimizer'
        [IO.Directory]::CreateDirectory($variantHost)|Out-Null
        Copy-Item -LiteralPath $shipped -Destination (Join-Path $caseRoot 'variant\backend') -Recurse
        $variantCore=Join-Path $variantHost 'Optimizer.Core.dll'
        $devBytes=[IO.File]::ReadAllBytes($devCore)
        $malformed=[byte[]]$devBytes.Clone()
        $malformed[[Text.Encoding]::ASCII.GetString($devBytes).IndexOf('BSJB')]=0
        $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $held=@{}
        $helpers=[ordered]@{
            'a missing helper'={}
            'a helper whose build cannot be read'={[IO.File]::WriteAllBytes($variantCore,[byte[]]$devBytes[0..1023])}
            'a malformed helper that still holds the allowed text'={[IO.File]::WriteAllBytes($variantCore,$malformed)}
            'a helper without the mark, as every earlier build'={Copy-Item -LiteralPath (Join-Path $releaseHost 'Optimizer.Host.dll') -Destination $variantCore}
            'a link to a development helper'={New-Item -ItemType SymbolicLink -Path $variantCore -Value $devCore|Out-Null}
            'a helper folder linked to a development helper'={[IO.Directory]::Delete($variantHost);New-Item -ItemType Junction -Path $variantHost -Value $devHost|Out-Null}
            'a development helper it may not read'={[IO.File]::WriteAllBytes($variantCore,$devBytes);$null=& icacls.exe $variantCore /deny ('*'+$sid+':(R)')}
            'a development helper another program holds open'={[IO.File]::WriteAllBytes($variantCore,$devBytes);$held.stream=[IO.File]::Open($variantCore,'Open','Read','None')}
        }
        foreach($name in $helpers.Keys){
            & $helpers[$name]
            $treeBefore=Get-TreeState $caseRoot
            $output=Invoke-Shipped (Join-Path $caseRoot 'variant\backend\scripts') $inventory
            $unchanged=(Get-TreeState $caseRoot) -ceq $treeBefore
            if($held.stream){$held.stream.Dispose();$held.stream=$null}
            if((Get-Item -LiteralPath $variantHost -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){[IO.Directory]::Delete($variantHost);[IO.Directory]::CreateDirectory($variantHost)|Out-Null}
            if(Test-Path -LiteralPath $variantCore){$null=& icacls.exe $variantCore /remove:d ('*'+$sid);Remove-Item -LiteralPath $variantCore -Force}
            Assert ((Test-Refused $output) -and $unchanged) ('An install with '+$name+' refuses a fixture input and changes no file')
        }
        Copy-Item -LiteralPath $shipped -Destination (Join-Path $devInstall 'backend') -Recurse
        $output=Invoke-Shipped (Join-Path $devInstall 'backend\scripts') @('Get-CleanupAuthority.ps1','-QueueJournalPath',$journal,'-AppId','fixture','-AllowFixtureExecution')
        Assert (@($output|Where-Object {-not $_.Contains($refusal) -and $_.Contains('"appId"')}).Count -eq $shells.Count) 'A development install still accepts a fixture input'
        $devScripts=Join-Path $devInstall 'backend\scripts'
        foreach($name in 'Measure-RooIndustriesBackendFootprint.ps1','ResidentSessionHost.Common.ps1','Invoke-UninstallCleanupRunners.ps1','BackendExecutor.Common.ps1'){if(-not (Test-Path -LiteralPath (Join-Path $devScripts $name))){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $devScripts}}
        $ownDir=Join-Path $caseRoot 'own'
        [IO.Directory]::CreateDirectory($ownDir)|Out-Null
        $ownBytes=[Text.Encoding]::UTF8.GetBytes('{"own":1}')
        $separate='must use separate paths'
        $notReport='a report, so nothing was written to it'
        function Test-NotReportRefusal([object[]]$Outputs){return $Outputs.Count -eq $shells.Count -and -not @($Outputs|Where-Object {-not ([string]$_).Contains($notReport)}).Count}
        function Test-Report([string]$Path){return [bool]$script:RooIndustriesReportMarker -and (Test-Path -LiteralPath $Path) -and [IO.File]::ReadAllText($Path).StartsWith($script:RooIndustriesReportMarker)}
        function Invoke-InShell([string]$Shell,[string]$Folder,[object[]]$Case){$ErrorActionPreference='Continue';(@(& $Shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Folder $Case[0]) @($Case[1..($Case.Count-1)]) 2>&1|ForEach-Object {[string]$_}) -join '') -replace '\x1b\[[0-9;]*m',''}
        foreach($row in @(
            @('Apply-ProcessProfile.ps1','journal.json','-RecoveryJournal','{own}','-RecoveryGeneration',('0'*32),'-ConfirmApply'),
            @('Build-StandbyMemoryHelper.ps1','source.cs','-SourcePath','{own}'),
            @('Get-AppClassification.ps1','inventory.json','-InventoryPath','{own}'),
            @('Get-GameTuneSessionStatus.ps1','session.json','-SessionPath','{own}'),
            @('Get-GameTuneSessionStatus.ps1','session.json','-SessionPath','{dir}'),
            @('Get-ProcessClassification.ps1','profile.json','-ProfilePath','{own}'),
            @('Get-ProcessGovernorSessionStatus.ps1','session.json','-SessionPath','{own}'),
            @('Get-ProcessGovernorSessionStatus.ps1','session.json','-SessionPath','{dir}'),
            @('Invoke-NvidiaNipCapabilityProbe.ps1','export.nip','-ExportPath','{own}'),
            @('Invoke-NvidiaNipExecutor.ps1','catalog.json','-CatalogPath','{own}'),
            @('Invoke-StutterOptimization.ps1','shim.ps1','-ServiceShimPath','{own}','-OptimizationId','service-pause-preview'),
            @('Invoke-StutterOptimizationRealExecutor.ps1','shim.ps1','-ServiceShimPath','{own}','-OptimizationId','service-pause-preview'),
            @('Invoke-UninstallCleanupApplyPackage.ps1','rollback-manifest.json','-RollbackManifestPath','{own}'),
            @('Invoke-UninstallCleanupApplyPackage.ps1','rollback-manifest.json','-BackupRoot','{dir}'),
            @('Invoke-UninstallCleanupRunners.ps1','rollback-manifest.json','-RollbackManifestPath','{own}'),
            @('Measure-RooIndustriesBackendFootprint.ps1','budget.json','-BudgetProfilePath','{own}','-SampleDurationSeconds','1'),
            @('New-CleanupDeletionManifest.ps1','scan.json','-ScanPath','{own}'),
            @('New-UninstallCleanupExecutionPlan.ps1','manifest.json','-CleanupManifestPath','{own}'),
            @('Preview-LeftoverScan.ps1','inventory.json','-InventoryPath','{own}','-AppId','fixture'),
            @('Preview-NvidiaNipProfile.ps1','export.nip','-ExportPath','{own}','-ProfileId','missing-profile'),
            @('Preview-OfficialUninstall.ps1','inventory.json','-InventoryPath','{own}','-AppId','fixture'),
            @('Preview-StutterOptimization.ps1','memory.json','-MemorySnapshotPath','{own}'),
            @('Restore-NvidiaNipProfile.ps1','catalog.json','-CatalogPath','{own}'),
            @('Restore-StutterOptimization.ps1','rollback.json','-RollbackManifestPath','{own}'),
            @('Restore-UninstallCleanupExecution.ps1','rollback.json','-RollbackManifestPath','{own}'),
            @('Start-GameTuneSession.ps1','review.json','-ReviewPath','{own}'),
            @('Start-ProcessGovernorSession.ps1','profile.json','-ProfilePath','{own}'),
            @('Stop-GameTuneSession.ps1','backup.json','-BackupPath','{own}'),
            @('Stop-GameTuneSession.ps1','session.json','-SessionPath','{dir}','-BackupPath','{dir}\none.json'),
            @('Stop-ProcessGovernorSession.ps1','backup.json','-BackupPath','{own}'),
            @('Stop-ProcessGovernorSession.ps1','session.json','-SessionPath','{dir}','-BackupPath','{dir}\none.json'))){
            $own=Join-Path $ownDir $row[1]
            [IO.File]::WriteAllBytes($own,$ownBytes)
            $outputs=Invoke-Shipped $devScripts (@($row[0])+@($row[2..($row.Count-1)]|ForEach-Object {$_.Replace('{own}',$own).Replace('{dir}',$ownDir)})+@('-OutputPath',(Join-Path $ownDir ('elsewhere\..\'+$row[1].ToUpperInvariant()))))
            $kept=[Convert]::ToBase64String([IO.File]::ReadAllBytes($own)) -ceq [Convert]::ToBase64String($ownBytes)
            Assert ($kept -and (Test-NotReportRefusal $outputs)) ('A report sent to the '+$row[1]+' that '+$row[0]+' '+$row[2]+' '+$(if($row[3] -eq '{dir}'){'leads to'}else{'names'})+' leaves it byte-identical and reports the failure on standard output')
            Remove-Item -LiteralPath $own -Force
        }
        $queue=Join-Path $ownDir 'queue.json'
        [IO.File]::WriteAllBytes($queue,$ownBytes)
        $pairOut=Join-Path $ownDir 'leftovers-report.json'
        $outputs=Invoke-Shipped $devScripts @('Invoke-RemovalLeftovers.ps1','-QueueJournalPath',$queue,'-ReviewPath',(Join-Path $ownDir 'elsewhere\..\QUEUE.JSON'),'-AppId','fixture','-OutputPath',$pairOut)
        Assert ((Test-Report $pairOut) -and [IO.File]::ReadAllText($pairOut).Contains($separate) -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($queue)) -ceq [Convert]::ToBase64String($ownBytes) -and -not @($outputs|Where-Object {-not $_.Contains($separate)}).Count) 'Invoke-RemovalLeftovers keeps its journal when the journal and review are one file and writes that failure to its own report path'
        Remove-Item -LiteralPath $ownDir -Recurse -Force
        $tree=Join-Path $caseRoot 'tree'
        [IO.Directory]::CreateDirectory((Join-Path $tree 'backend\catalogs'))|Out-Null
        Copy-Item -LiteralPath $shipped -Destination (Join-Path $tree 'backend') -Recurse
        Copy-Item -LiteralPath (Join-Path $install 'backend\catalogs\nvidia-profile-inspector-nip-catalog.json') -Destination (Join-Path $tree 'backend\catalogs')
        $treeScripts=Join-Path $tree 'backend\scripts'
        $rule=@(foreach($shell in $shells){
            $ruleDir=Join-Path $caseRoot ('rule-'+[IO.Path]::GetFileNameWithoutExtension($shell))
            $ruleOut=Join-Path $ruleDir 'reports\status.json'
            $status={(Invoke-InShell $shell $treeScripts @('Get-GameTuneSessionStatus.ps1','-OutputPath',$ruleOut))}
            $null=& $status
            $created=(Test-Report $ruleOut) -and ([IO.File]::ReadAllText($ruleOut)|ConvertFrom-Json).status -eq 'notFound'
            [IO.File]::WriteAllText($ruleOut,$script:RooIndustriesReportMarker+',"stale":true}')
            $null=& $status
            $replaced=(Test-Report $ruleOut) -and -not [IO.File]::ReadAllText($ruleOut).Contains('stale') -and ([IO.File]::ReadAllText($ruleOut)|ConvertFrom-Json).status -eq 'notFound'
            $reportText=[IO.File]::ReadAllText($ruleOut)
            $kept=foreach($bytes in $ownBytes,[Text.Encoding]::UTF8.GetBytes('{"line":1}'+"`n"+$reportText)){
                [IO.File]::WriteAllBytes($ruleOut,$bytes)
                $output=& $status
                $output.Contains($notReport) -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($ruleOut)) -ceq [Convert]::ToBase64String($bytes)
            }
            Remove-Item -LiteralPath $ruleDir -Recurse -Force
            [pscustomobject]@{created=$created;replaced=$replaced;refused=$kept[0];embedded=$kept[1]}
        })
        Assert ($rule.Count -eq $shells.Count -and -not @($rule|Where-Object {-not $_.created}).Count) 'A report goes to a report path that does not exist yet'
        Assert ($rule.Count -eq $shells.Count -and -not @($rule|Where-Object {-not $_.replaced}).Count) 'A report replaces an earlier report at its path'
        Assert ($rule.Count -eq $shells.Count -and -not @($rule|Where-Object {-not $_.refused}).Count) 'A report never replaces a file that is not a report, which stays byte-identical, and the failure goes to standard output'
        Assert ($rule.Count -eq $shells.Count -and -not @($rule|Where-Object {-not $_.embedded}).Count) 'A file that holds a report''s text after its first line is not a report and stays byte-identical'
        foreach($kind in @(@('game-tune-sessions','performance.gameTune.startSession','Get-GameTuneSessionStatus.ps1','Stop-GameTuneSession.ps1','Game Tune'),@('process-governor-sessions','performance.governor.startSession','Get-ProcessGovernorSessionStatus.ps1','Stop-ProcessGovernorSession.ps1','Process Governor'))){
            $sessionDir=Join-Path $tree ('backend\state\'+$kind[0]+'\s-1')
            foreach($case in 'status','stop','backup','relative'){
                [IO.Directory]::CreateDirectory($sessionDir)|Out-Null
                $session=Join-Path $sessionDir 'session.json'
                $backup=Join-Path $sessionDir 'backup.json'
                $events=Join-Path $sessionDir 'events.jsonl'
                [IO.File]::WriteAllText($backup,(@{actionId=$kind[1];dryRun=$false;sessionId='s-1';profileId='p';snapshots=@()}|ConvertTo-Json))
                [IO.File]::WriteAllText($session,(@{sessionId='s-1';profileId='p';sessionStatus='restorable';status='restorable';restorable=$true;completedAtUtc=$null;restoredItems=@();skippedItems=@();activeRestraints=@();backupManifestPath=$backup;sessionPath=$session;startedAtUtc='2026-01-01T00:00:00Z'}|ConvertTo-Json))
                [IO.File]::WriteAllText($events,'{"message":"saved event"}'+"`n")
                $saved=@(foreach($file in $session,$backup,$events){[IO.File]::ReadAllText($file)})
                $outputs=@(switch($case){
                    'status'{Invoke-Shipped $treeScripts @($kind[2],'-OutputPath',$events)}
                    'stop'{Invoke-Shipped $treeScripts @($kind[3],'-BackupPath',$backup,'-ConfirmApply','-OutputPath',$events)}
                    'backup'{Invoke-Shipped $treeScripts @($kind[3],'-BackupPath',$backup,'-ConfirmApply','-OutputPath',$session)}
                    'relative'{Invoke-ShippedCommand ("Set-Location -LiteralPath '"+(Split-Path $sessionDir)+"';& '"+(Join-Path $treeScripts $kind[3])+"' -BackupPath '"+$backup+"' -ConfirmApply -OutputPath 's-1\session.json'")}
                })
                $kept=-not @(foreach($i in 0..2){if([IO.File]::ReadAllText(@($session,$backup,$events)[$i]) -cne $saved[$i]){$i}}).Count
                $name=switch($case){
                    'status'{'The '+$kind[4]+' status never writes its report over the session event log it reads'}
                    'stop'{'A confirmed '+$kind[4]+' Stop refuses a report path on its session event log before it changes the session or the log'}
                    'backup'{'A confirmed '+$kind[4]+' Stop that finds its session through the backup refuses a report path on that session before it updates it'}
                    'relative'{'A confirmed '+$kind[4]+' Stop resolves a relative report path from the current folder, as it writes it, and refuses it on the session file before any change'}
                }
                Assert ($kept -and (Test-NotReportRefusal $outputs)) $name
                Remove-Item -LiteralPath $sessionDir -Recurse -Force
            }
        }
        $work=Join-Path $caseRoot 'report-work'
        $backups=Join-Path $work 'backups'
        [IO.Directory]::CreateDirectory($backups)|Out-Null
        $backupFile=Join-Path $backups 'b1.bin'
        [IO.File]::WriteAllText($backupFile,'original bytes')
        $cleanupTarget=Join-Path $work 'gone\app.cfg'
        $record=Join-Path $work 'rollback.json'
        [IO.File]::WriteAllText($record,(@{realSystemRollback=$true;backupRoot=$backups;exactTargetAllowlist=@($cleanupTarget);fileBackups=@(@{source=$cleanupTarget;backupPath=$backupFile;type='file';copied=$true})}|ConvertTo-Json -Depth 5))
        $recordText=[IO.File]::ReadAllText($record)
        $outputs=Invoke-Shipped $treeScripts @('Restore-UninstallCleanupExecution.ps1','-RollbackManifestPath',$record,'-OutputPath',$backupFile)
        Assert ([IO.File]::ReadAllText($backupFile) -ceq 'original bytes' -and [IO.File]::ReadAllText($record) -ceq $recordText -and (Test-NotReportRefusal $outputs)) 'A cleanup restore preview never writes its report over a backup its rollback record names'
        $outputs=Invoke-ShippedCommand ("Set-Location -LiteralPath '"+$work+"';& '"+(Join-Path $treeScripts 'Restore-UninstallCleanupExecution.ps1')+"' -RollbackManifestPath '"+$record+"' -OutputPath 'rollback.json'")
        Assert ([IO.File]::ReadAllText($record) -ceq $recordText -and (Test-NotReportRefusal $outputs)) 'A cleanup restore preview resolves a relative report path from the current folder and never writes it over the rollback record it was given by full path'
        $export=Join-Path $work 'export.nip'
        [IO.File]::WriteAllText($export,'inert')
        $outputs=Invoke-ShippedCommand ("Set-Location -LiteralPath '"+$work+"';& '"+(Join-Path $treeScripts 'Preview-NvidiaNipProfile.ps1')+"' -ProfileId missing-profile -ExportPath '"+$export+"' -OutputPath 'export.nip'")
        Assert ([IO.File]::ReadAllText($export) -ceq 'inert' -and (Test-NotReportRefusal $outputs)) 'An NVIDIA preview resolves a relative report path from the current folder and never writes it over the export it was given by full path'
        $catalog=Join-Path $tree 'backend\catalogs\nvidia-profile-inspector-nip-catalog.json'
        $catalogText=[IO.File]::ReadAllText($catalog)
        $outputs=Invoke-Shipped $treeScripts @('Preview-NvidiaNipProfile.ps1','-ProfileId','missing-profile','-OutputPath',$catalog)
        Assert ([IO.File]::ReadAllText($catalog) -ceq $catalogText -and (Test-NotReportRefusal $outputs)) 'An NVIDIA preview never writes its report over the default catalog it reads'
        $official=Join-Path $work 'official.json'
        [IO.File]::WriteAllText($official,'{"commands":[]}')
        $cleanupManifest=Join-Path $work 'manifest.json'
        [IO.File]::WriteAllText($cleanupManifest,'{"appId":"fixture","items":[]}')
        $applyBackups=Join-Path $work 'apply-backups'
        $unusedDefault=Join-Path $applyBackups 'rollback-manifest.json'
        $written=@(foreach($shell in $shells){
            if(Test-Path -LiteralPath $unusedDefault){Remove-Item -LiteralPath $unusedDefault -Force}
            $null=Invoke-InShell $shell $treeScripts @('Invoke-UninstallCleanupApplyPackage.ps1','-OfficialPreviewPath',$official,'-CleanupManifestPath',$cleanupManifest,'-BackupRoot',$applyBackups,'-RollbackManifestPath',(Join-Path $work 'record.json'),'-OutputPath',$unusedDefault)
            (Test-Report $unusedDefault) -and ([IO.File]::ReadAllText($unusedDefault)|ConvertFrom-Json).status -eq 'preview'
        })
        Assert ($written.Count -eq $shells.Count -and -not @($written|Where-Object {-not $_}).Count) 'A cleanup Apply preview given its own rollback record path writes its report to the unused default record path in the backup folder'
        Remove-Item -LiteralPath $work,$tree -Recurse -Force
        $savedBackend=$env:ROO_INDUSTRIES_BACKEND_ROOT
        $env:ROO_INDUSTRIES_BACKEND_ROOT=$devInstall
        $treeBefore=Get-TreeState $caseRoot
        try {$output=Invoke-Shipped $shipped $inventory} finally {[Environment]::SetEnvironmentVariable('ROO_INDUSTRIES_BACKEND_ROOT',$savedBackend,'Process')}
        Assert ((Test-Refused $output) -and (Get-TreeState $caseRoot) -ceq $treeBefore) 'A release install refuses a fixture input while an environment override points at a development helper'
        Assert (-not (Test-Path -LiteralPath ('HKCU:\'+$key)) -and -not (Test-Path -LiteralPath ('HKLM:\'+$key))) 'Refused fixture inputs to the shipped scripts create no registry key'
        $background=@(foreach($name in 'HostFixtureUpdater','HostFixtureWebHelper'){
            $exe=Join-Path $caseRoot ($name+'.exe');Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $exe
            $process=Start-Process -FilePath $exe -ArgumentList '-t 127.0.0.1' -WindowStyle Hidden -PassThru;$process.PriorityClass='AboveNormal';$process
        })
        try {
            $roundTrip="`$ErrorActionPreference='Stop';. '"+(Join-Path $shipped 'ProcessProfile.Common.ps1')+"';. '"+(Join-Path $repoRoot 'tools\validation\Update\ShippedPresetRoundTrip.ps1')+"';`$ids="+(@($background|ForEach-Object {$_.Id}) -join ',')+";function Read-Lowered {Write-Host ('lowered='+(@(`$ids|ForEach-Object {[string](Get-Process -Id `$_).PriorityClass}) -join ','))}"
            foreach($run in @(
                @{name='A release install applies the Lower preset the way the app asks and restores it';state='lower-state';step='Read-Lowered';expect='finished'},
                @{name='The update rehearsal restores the preset it applied when writing its receipt fails';state='receipt-state';step='Read-Lowered;throw ''receipt write failed''';expect='receipt write failed'})){
                $text=& {$ErrorActionPreference='Continue';(@(& $shells[0] -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ($roundTrip+";try{`$null=Invoke-ShippedPresetRoundTrip '"+$shipped+"' '"+(Join-Path $caseRoot $run.state)+"' lower {"+$run.step+"};'finished'}catch{'stopped: '+`$_.Exception.Message}") 2>&1|ForEach-Object {[string]$_}) -join "`n")}
                $after=@($background|ForEach-Object {$_.Refresh();[string]$_.PriorityClass})
                Assert ($text.Contains('lowered=BelowNormal,BelowNormal') -and $text.Contains($run.expect) -and -not $text.Contains('Restore left') -and ($after -join ',') -ceq 'AboveNormal,AboveNormal') $run.name
                foreach($process in $background){$process.PriorityClass='AboveNormal'}
            }
        } finally {foreach($process in $background){if(-not $process.HasExited){$process.Kill();$process.WaitForExit()}}}
    } finally {
        if($watcher){foreach($kind in 'Created','Changed','Deleted','Renamed'){Unregister-Event -SourceIdentifier ('request-files-'+$kind) -ErrorAction SilentlyContinue};$watcher.Dispose()}
        if($listening){$opens.stop=$true;$stopper=[IO.Pipes.NamedPipeClientStream]::new('.',$probeName,[IO.Pipes.PipeDirection]::In);try {$stopper.Connect(5000)} catch {} finally {$stopper.Dispose()};$null=$listening.AsyncWaitHandle.WaitOne(5000);$listener.Dispose()}
        foreach($item in $netNames){[Environment]::SetEnvironmentVariable($item.name,$item.value,'Process')}
        foreach($leftover in $caseRoot,$buildRoot){if($leftover -and (Test-Path -LiteralPath $leftover)){Remove-Item -LiteralPath $leftover -Recurse -Force}}
    }
    Assert (-not(Test-Path -LiteralPath $caseRoot) -and -not(Test-Path -LiteralPath $buildRoot)) 'The request file scenario removes its folder'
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
    Assert ((Get-RooIndustriesAssemblyMetadata (Join-Path $hostDirectory 'Optimizer.Core.dll'))['RooIndustriesFixtures'] -ceq 'allowed') 'A test build of the helper carries the fixtures allowed mark'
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
