$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$dotnet=(Get-Command dotnet.exe -ErrorAction Stop).Source
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-modes-crash-proof-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$data=Join-Path $work 'data'
$out=Join-Path $root 'artifacts\modes'
$misses=0
function Check([bool]$Condition,[string]$Name){if($Condition){Write-Output ('PASS '+$Name)}else{Write-Output ('FAIL '+$Name);$script:misses++}}
New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend'),$data,$out|Out-Null
[IO.File]::WriteAllText((Join-Path $work 'roo-industries-fixture.marker'),'')
try{
    Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory|Where-Object Name -notin 'native','bin','state'|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $dotnet publish (Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper build failed'}
    & $dotnet build (Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj') -c Release -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app build failed'}
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_DOTNET_EXE=$dotnet
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tools\validation\LoadTimes\Test-ModesAndErrors.ps1') -OutDir $out -Exe (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe')
    Write-Output ('modes exit code '+$LASTEXITCODE)
    $log=[IO.File]::ReadAllText((Join-Path $out 'modes.log'))
    Write-Output $log
    $crash=$log.IndexOf('proof: ended the app with exit code 0xFFFFFFFF')
    Check ($crash -ge 0 -and $log.LastIndexOf('simple mode True -> False',$crash) -ge 0) 'the app was ended with a nonzero exit code right after simple mode was switched off'
    Check ($log -match '(?m)^\S+ FATAL The app ended with exit code 0xFFFFFFFF instead of 0') 'the cleanup restart logs the ended app as FATAL'
    Check ($crash -ge 0 -and $log.IndexOf('simple mode False -> True',$crash) -gt $crash) 'the cleanup restart launched the app and put simple mode back on'
    Check ($log -notmatch 'CLEANUP NEEDED') 'no CLEANUP NEEDED line'
    $result=[regex]::Match($log,'RESULT failures=(\d+)')
    Check ($result.Success -and [int]$result.Groups[1].Value -ge 2) ('the run counts the failed check and the ended app as failures: '+$result.Value)
    Check (@(Get-Process RooIndustries.OptimizationSuite.* -ErrorAction SilentlyContinue).Count -eq 0) 'no app process remains'
}finally{
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue
}
if($misses){Write-Output ('RESULT failures='+$misses);exit 1}
Write-Output 'RESULT failures=0'
