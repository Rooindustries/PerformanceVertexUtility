param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[int]$Tries=12)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $root 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-close-while-loading-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$markerKey='Software\RooIndustriesCloseWhileLoadingFixture-'+[guid]::NewGuid().ToString('N')
$fixture=Join-Path $work 'windows.json'
$data=Join-Path $work 'data'
$app=$null
$failures=[Collections.Generic.List[string]]::new()
$helpers=[Collections.Generic.List[object]]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
function Check([bool]$Condition,[string]$Name){
    if($Condition){
        Write-Output ('PASS '+$Name)
        return
    }
    Write-Output ('FAIL '+$Name)
    $failures.Add($Name)
}
function Wait-Until([scriptblock]$Probe,[string]$What,[int]$Seconds=120){
    $deadline=[DateTime]::UtcNow.AddSeconds($Seconds)
    while([DateTime]::UtcNow -lt $deadline){
        try{$value=& $Probe}catch{$value=$null}
        if($value){return $value}
        Start-Sleep -Milliseconds 100
    }
    throw ('Timed out waiting for '+$What)
}
function Find-Id([string]$Id){
    $window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
    $window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))
}
function Get-Helper{
    $filter="ParentProcessId=$($app.Id) AND CommandLine LIKE '%tweak-status%'"
    Get-CimInstance Win32_Process -Filter $filter|Select-Object -First 1
}
function Wait-Settled{
    Wait-Until {$refresh=Find-Id 'WindowsTweaksRefresh';$status=(Find-Id 'WindowsTweaksStatus').Current.Name;$refresh.Current.IsEnabled -and $status -match '^\d+ settings' -and $status -notmatch 'checking'} 'the Windows tweaks page to finish reading' 300|Out-Null
}
function Start-Read{
    (Find-Id 'WindowsTweaksRefresh').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $found=Wait-Until {Get-Helper} 'the Windows tweaks read to start' 60
    $script:helpers.Add($found)
    $process=Get-Process -Id $found.ProcessId
    $null=$process.Handle
    $process
}
function Stop-Helpers{
    foreach($helper in $script:helpers){
        $deadline=[DateTime]::UtcNow.AddSeconds(60)
        while([DateTime]::UtcNow -lt $deadline -and (Get-CimInstance Win32_Process -Filter ('ProcessId='+$helper.ProcessId))){Start-Sleep -Milliseconds 200}
        Stop-OwnedRow $helper
    }
    $script:helpers.Clear()
}
function Stop-App{
    if(-not $script:app -or $script:app.HasExited){return}
    $script:app.CloseMainWindow()|Out-Null
    if($script:app.WaitForExit(20000)){return}
    $problem=Stop-RooIndustriesTestProcess $script:app
    if($problem){throw $problem}
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_TEST_TWEAK_FIXTURE','ROO_INDUSTRIES_INITIAL_NAV','ROO_INDUSTRIES_DOTNET_EXE')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend')|Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory
    $backend|Where-Object Name -notin 'native','bin','state'|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject -c Release --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    & $DotNetPath build $appProject -c Release -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $request=@{schemaVersion=1;repoRoot=$appRoot;fixturePath=$fixture;confirm=$true}|ConvertTo-Json
    $output=$request|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') 'tweak-fixture-create' '-'
    if($LASTEXITCODE -ne 0){throw ('The tweak fixture could not be made: '+($output -join ' '))}
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows'
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $offsets=@(50,150,250,350)
    $counted=0
    for($attempt=0;$counted -lt $Tries -and $attempt -lt 2*$Tries;$attempt++){
        $offset=$offsets[$attempt%$offsets.Count]
        $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
        $receipt=New-OwnedProcess $app
        Wait-Settled
        $read=Start-Read
        if(-not $read.WaitForExit(60000)){throw 'The timed Windows tweaks read did not end within 60 s'}
        $length=[int]($read.ExitTime-$read.StartTime).TotalMilliseconds
        Wait-Settled
        $read=Start-Read
        Start-Sleep -Milliseconds ([Math]::Max(0,[int]($read.StartTime.AddMilliseconds($length-$offset)-(Get-Date)).TotalMilliseconds))
        $reading=-not $read.HasExited
        $watch=[Diagnostics.Stopwatch]::StartNew()
        try{
            Stop-OwnedValidationApp $app $receipt
            $closed=''
        }catch{$closed=': '+$_.Exception.Message}
        $ended=$watch.ElapsedMilliseconds
        Stop-Helpers
        if($reading){$counted++}
        $when=if($reading){'while the Windows tweaks read ran'}else{'after the Windows tweaks read had ended'}
        Check (-not $closed) ('Attempt '+($attempt+1)+': Stop-OwnedValidationApp closes the window '+$when+' (aimed '+$offset+' ms before a '+$length+' ms read ends, the app ended '+$ended+' ms after its window closed) and the app ends with exit code 0'+$closed)
    }
    Check ($counted -eq $Tries) ('The window closed while the Windows tweaks read ran in '+$counted+' of '+$Tries+' tries')
} finally {
    try {
        try{Stop-App}finally{Stop-Helpers}
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force
        }
    }
}
if($failures.Count){throw ('Close while loading checks failed: '+($failures -join '; '))}
