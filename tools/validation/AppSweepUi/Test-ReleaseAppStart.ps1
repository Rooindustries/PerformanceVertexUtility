param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$Source=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
$OutDir=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$headRoot=(Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
. (Join-Path $headRoot 'tools\scripts\Release.Checks.ps1')
. (Join-Path $headRoot 'backend\scripts\Validation.Common.ps1')
$checks=New-Object System.Collections.Generic.List[object]
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){
    $checks.Add([pscustomobject]@{passed=$Passed;check=$Name;detail=$Detail})
    $(if($Passed){'PASS '}else{'FAIL '})+$Name+' :: '+$Detail
}
$DotNetPath=(Get-Command dotnet.exe -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
$markerKey='Software\RooIndustriesReleaseAppStartFixture-'+[Guid]::NewGuid().ToString('N')
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-app-start-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope]
$watch='RooIndustriesReleaseAppStart-'+[Guid]::NewGuid().ToString('N')
$saved=Save-RooIndustriesEnvironment @('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','ROO_INDUSTRIES_TEST_CHILD_LAUNCH')
$fixture=$null;$app=$null;$watching=$false
function Stop-App{
    if(-not $script:app -or $script:app.HasExited){return}
    $script:app.CloseMainWindow()|Out-Null
    if(-not $script:app.WaitForExit(20000)){$script:app.Kill();$script:app.WaitForExit(20000)|Out-Null}
}
function Get-State([string]$Data){
    $log=-join @(Get-ChildItem -LiteralPath $Data -Recurse -Filter 'app.log' -File -ErrorAction SilentlyContinue|ForEach-Object {try{[IO.File]::ReadAllText($_.FullName)}catch{''}})
    $started=@(Get-Event -SourceIdentifier $watch -ErrorAction SilentlyContinue|Where-Object {$_.SourceEventArgs.NewEvent.ParentProcessID -eq $script:app.Id}).Count -gt 0
    $dialog=try{-join @($A::RootElement.FindAll($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$script:app.Id))|ForEach-Object {$_.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,[Windows.Automation.ControlType]::Text))}|ForEach-Object {$_.Current.Name+"`n"})}catch{''}
    [pscustomobject]@{log=$log;started=$started;exited=$script:app.HasExited;dialog=$dialog}
}
function Invoke-Arm([string]$Name,[string]$Launch,[scriptblock]$Done){
    $data=Join-Path $work ('data-'+$Name)
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_CHILD_LAUNCH=$Launch
    Get-Event -SourceIdentifier $watch -ErrorAction SilentlyContinue|Remove-Event
    $script:app=Start-Process -FilePath $appExe -WorkingDirectory $appFolder -PassThru
    try{
        $deadline=[DateTime]::UtcNow.AddSeconds(120)
        do{Start-Sleep -Milliseconds 500;$state=Get-State $data}until((& $Done $state) -or [DateTime]::UtcNow -gt $deadline)
        Start-Sleep -Seconds 5
        Get-State $data
    }finally{Stop-App}
}
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    $fixture=New-RooIndustriesProtectedFixtureRoot
    $release=Join-Path $fixture 'release'
    $optimizer=Join-Path $release 'backend\bin\optimizer'
    $session=Join-Path $optimizer 'session'
    $appFolder=Join-Path $release 'app'
    $appExe=Join-Path $appFolder 'RooIndustries.OptimizationSuite.App.exe'
    $hostExe=Join-Path $optimizer 'Optimizer.Host.exe'
    Copy-ReleaseScripts $Source $release
    $common=@('-c','Release','-r','win-x64','--self-contained','true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    $appProject='docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
    $appShape=@('-p:GovernorTestHooks=true','-p:RooIndustriesTestHooks=true','-p:RooIndustriesReleaseEntry=true','-p:Platform=x64','-p:WindowsAppSDKSelfContained=true','-p:WindowsPackageType=None',('-p:SelfContainedIntermediateOutputPath='+(Join-Path $OutDir 'wasdk')+'/'))
    foreach($bundle in @(
        @('backend\native\Optimizer.Host\Optimizer.Host.csproj',$optimizer,'Optimizer.Host',@('-p:RooIndustriesRelease=true')),
        @('backend\native\Optimizer.SessionHost\Optimizer.SessionHost.csproj',$session,'RooIndustries.SessionHost',@('-p:RooIndustriesRelease=true')),
        @($appProject,$appFolder,'RooIndustries.OptimizationSuite.App',$appShape))){
        & $DotNetPath publish (Join-Path $Source $bundle[0]) -o $bundle[1] @common @($bundle[3])
        if($LASTEXITCODE -ne 0){throw ('Publish failed: '+$bundle[0])}
        Write-ReleaseFileManifest $bundle[1] $bundle[2]
    }
    $cores=[ordered]@{helper=(Join-Path $optimizer 'Optimizer.Core.dll');session=(Join-Path $session 'Optimizer.Core.dll');app=(Join-Path $appFolder 'Optimizer.Core.dll')}
    $originals=@{}
    foreach($path in @($cores.Values)+$hostExe){$originals[$path]=[IO.File]::ReadAllBytes($path)}
    Register-WmiEvent -Query "SELECT * FROM Win32_ProcessStartTrace WHERE ProcessName='Optimizer.Host.exe'" -SourceIdentifier $watch
    $watching=$true
    $damaged='App files are missing or damaged'

    $state=Invoke-Arm 'clean' '' {param($s)$s.started}
    Check ($state.started -and $state.log -notmatch [regex]::Escape($damaged)) 'Release app, clean bundles: the helper starts and nothing is logged as damaged' $state.log

    $state=Invoke-Arm 'damage' 'damage=app:Optimizer.Core.dll' {param($s)$s.dialog -match $damaged -or $s.exited}
    Check (-not $state.started -and $state.dialog -match ($damaged+': Optimizer\.Core\.dll does not match')) 'Release app, helper damaged as the first open secures the data folder: no helper starts and the open error names Optimizer.Core.dll' $state.dialog
    foreach($path in $originals.Keys){[IO.File]::WriteAllBytes($path,$originals[$path])}

    Remove-Item -LiteralPath $hostExe
    $state=Invoke-Arm 'missing' '' {param($s)$s.dialog -match $damaged -or $s.exited}
    Check (-not $state.started -and $state.dialog -match ($damaged+': Optimizer\.Host\.exe is missing')) 'Release app, helper exe deleted: the open error names Optimizer.Host.exe as missing, not the generic text' $state.dialog
    foreach($path in $originals.Keys){[IO.File]::WriteAllBytes($path,$originals[$path])}

    foreach($name in $cores.Keys){
        [IO.File]::AppendAllText($cores[$name],' ')
        Remove-Item -LiteralPath (Join-Path $work 'data-clean\logs') -Recurse -Force -ErrorAction SilentlyContinue
        $state=Invoke-Arm 'clean' '' {param($s)$s.log -match '\[bundle\]'}
        $lines=@([regex]::Matches($state.log,'\[bundle\][^\r\n]*')|ForEach-Object {$_.Value})
        Check (-not $state.exited -and $lines.Count -eq 1 -and $lines[0] -match 'Optimizer\.Core\.dll does not match') ('Release app start, '+$name+' bundle damaged: the app keeps running and the app log names Optimizer.Core.dll once under bundle') ($lines -join ' | ')
        foreach($path in $originals.Keys){[IO.File]::WriteAllBytes($path,$originals[$path])}
    }

    & $DotNetPath publish (Join-Path $Source $appProject) -o $appFolder @common @($appShape -ne '-p:RooIndustriesReleaseEntry=true') '-p:RooIndustriesRelease=true'
    if($LASTEXITCODE -ne 0){throw 'Publish failed: the stamped app'}
    Write-ReleaseFileManifest $appFolder 'RooIndustries.OptimizationSuite.App'
    $helperHash=(Get-FileHash -LiteralPath $cores.helper).Hash
    $state=Invoke-Arm 'stamped' 'damage=app:Optimizer.Core.dll' {param($s)$s.started -or $s.dialog -match $damaged -or $s.exited}
    Check ($state.started -and $state.dialog -notmatch $damaged -and (Get-FileHash -LiteralPath $cores.helper).Hash -eq $helperHash) 'Release app stamped with test hooks: the child-launch input is compiled out, the helper starts and its Optimizer.Core.dll is unchanged' $state.dialog
} catch {
    Check $false 'The release app start run finished' $_.Exception.Message
} finally {
    try{Stop-App}finally{
        if($watching){Unregister-Event -SourceIdentifier $watch -ErrorAction SilentlyContinue}
        Restore-RooIndustriesEnvironment $saved
        try{[Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)}finally{try{Remove-RooIndustriesProtectedFixtureRoot $fixture}finally{Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue}}
    }
}
$passed=@($checks|Where-Object {-not $_.passed}).Count -eq 0 -and $checks.Count -gt 0
[pscustomobject]@{passed=$passed;checks=$checks.ToArray();source=$Source}|ConvertTo-Json -Depth 8|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
exit [int](-not $passed)
