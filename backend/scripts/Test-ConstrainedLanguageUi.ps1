param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-constrained-ui-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$data=Join-Path $work 'data'
$markerKey='Software\RooIndustriesConstrainedFixture-'+[guid]::NewGuid().ToString('N')
$sentence='Windows locks down PowerShell on this PC (Constrained Language mode), so this can''t run here. Nothing was changed.'
$expected=$sentence+' (code 1)'
$app=$null
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
function Has($Property,$Value){[Windows.Automation.PropertyCondition]::new($Property,$Value)}
function Get-Texts{
    $window=$A::RootElement.FindFirst($TS::Children,(Has $A::ProcessIdProperty $app.Id))
    if(-not $window){return @()}
    @($window.FindAll($TS::Descendants,(Has $A::ControlTypeProperty ([Windows.Automation.ControlType]::Text)))|ForEach-Object {$_.Current.Name})
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_INITIAL_NAV')
$setNames+=@('ROO_INDUSTRIES_DOTNET_EXE','ROO_INDUSTRIES_TEST_LANGUAGE_MODE')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend')|Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory
    $backend=$backend|Where-Object Name -notin 'native','bin','state'
    $backend|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App'
    $appProject=Join-Path $appProject 'RooIndustries.OptimizationSuite.App.csproj'
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject -c Debug --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    & $DotNetPath build $appProject -c Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_INITIAL_NAV='dashboard'
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE='ConstrainedLanguage'
    $app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    $deadline=[DateTime]::UtcNow.AddSeconds(240)
    $shown=@()
    while([DateTime]::UtcNow -lt $deadline -and -not @($shown|Where-Object {$_ -like '*Constrained Language*'}).Count){
        Start-Sleep -Milliseconds 250
        try{$shown=Get-Texts}catch{$shown=@()}
    }
    $refusal=@($shown|Where-Object {$_ -like '*Constrained Language*'})
    if($refusal.Count -ne 1 -or $refusal[0] -cne $expected){
        throw ('The dashboard did not show the Constrained Language sentence. Shown: '+($shown -join ' | '))
    }
    Write-Output ('PASS With the app''s PowerShell locked down, the dashboard says: '+$refusal[0])
    $request='{"schemaVersion":1,"repoRoot":'+(ConvertTo-Json $appRoot)+',"queueJournalPath":"fixture","appId":"fixture"}'
    $ErrorActionPreference='Continue'
    $reply=(@($request|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') 'cleanup-authority' '-' 2>$null) -join "`n").Trim()
    $ErrorActionPreference='Stop'
    $message=[string]($reply|ConvertFrom-Json).error.message
    if($message -notmatch 'FULL_LANGUAGE_REQUIRED' -or $message -match 'core types'){
        throw ('The helper did not pass on the refusal of its provider script first. Reply: '+$reply)
    }
    Write-Output 'PASS The helper''s provider script refuses first and the helper passes the refusal on'
    $app.CloseMainWindow()|Out-Null
    if(-not $app.WaitForExit(20000)){
        $problem=Stop-RooIndustriesProcess $app
        if($problem){throw $problem}
    }
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows'
    $app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    $deadline=[DateTime]::UtcNow.AddSeconds(240)
    $searched=$false
    $shown=@()
    while([DateTime]::UtcNow -lt $deadline -and -not ($shown -ccontains $sentence)){
        Start-Sleep -Milliseconds 250
        try{
            if(-not $searched){
                $window=$A::RootElement.FindFirst($TS::Children,(Has $A::ProcessIdProperty $app.Id))
                $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksSearch'))
                $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('Teredo')
                $searched=$true
            }
            $shown=Get-Texts
        }catch{$shown=@()}
    }
    if(-not ($shown -ccontains $sentence) -or @($shown|Where-Object {$_ -like '*FULL_LANGUAGE_REQUIRED*'}).Count){
        throw ('The Teredo row did not show the Constrained Language sentence. Shown: '+($shown -join ' | '))
    }
    Write-Output 'PASS The helper''s Windows control read refuses first and the Teredo row says why'
} finally {
    try {
        if($app -and -not $app.HasExited){
            $app.CloseMainWindow()|Out-Null
            if(-not $app.WaitForExit(20000)){
                $problem=Stop-RooIndustriesProcess $app
                if($problem){throw $problem}
            }
        }
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
