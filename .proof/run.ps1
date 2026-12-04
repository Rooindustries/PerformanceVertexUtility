param([string]$Steps)
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
$dotnet=(Get-Command dotnet.exe).Source
$product='backend/native/ProcessOutput/RooIndustriesProcessStop.cs','tools/validation/ProcessOutput/RooIndustriesProcessStopHooks.cs','backend/scripts/BrandCompatibility.Common.ps1','tools/release/SetupProcess.iss','backend/scripts/Invoke-GovernorSetup.ps1','backend/scripts/Invoke-ProcessPolicyWorker.ps1'
$launcherScenarios='LauncherCleansEnvironment,LauncherClearsByPrefix,LauncherFailsClosed,LauncherOwnEnvironment,LauncherTaskOwnEnvironment'
function Suite([string]$Name){
    $ErrorActionPreference='Continue'
    switch($Name){
        'stop' {& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Baseline.ps1') -TestName 'Test-ProcessStopCallers.ps1'|Out-Host}
        'sessions' {& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Baseline.ps1') -TestName 'Test-ProtectedGameSessions.ps1'|Out-Host}
        'childenv' {& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-ChildEnvironment.ps1') -Scenario control-helper|Out-Host}
        'launcher' {& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-GovernorScenarios.ps1') -Scenario $launcherScenarios -ContinueAfterFailure|Out-Host}
        'launcher-cleans' {& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-GovernorScenarios.ps1') -Scenario LauncherCleansEnvironment -ContinueAfterFailure|Out-Host}
        'cleanup' {
            $frame='C:\RooBuild\roo-industries-fixture-cleanup-'+[Guid]::NewGuid().ToString('N')
            [void][IO.Directory]::CreateDirectory($frame)
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\validation\ProtectedSessions\Test-FixtureCleanup.ps1') -Frame $frame -Repo $repo -Dotnet $dotnet -ExpectedMachine $env:COMPUTERNAME -ExpectedUserSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)|Out-Host
            $c=$LASTEXITCODE
            foreach($f in 'process-leftovers.json','cleanup-result.json'){$x=Join-Path $frame $f;if(Test-Path $x){Write-Output ('== '+$f);Get-Content $x|Out-Host}}
            $dest=Join-Path $repo ('artifacts\validation\frame-'+[IO.Path]::GetFileName($frame));[void][IO.Directory]::CreateDirectory($dest)
            Get-ChildItem $frame -File -Include *.json,*.log -Recurse -ErrorAction SilentlyContinue|Where-Object {$_.FullName -notlike '*\bin\*'}|ForEach-Object {Copy-Item $_.FullName $dest -Force}
            Get-CimInstance Win32_Process|Where-Object {$_.CommandLine -and $_.CommandLine.IndexOf($frame,[StringComparison]::OrdinalIgnoreCase) -ge 0}|Select-Object ProcessId,ParentProcessId,CreationDate,ExecutablePath,CommandLine|Format-List|Out-Host
            $global:LASTEXITCODE=$c
        }
        'driver-before' {
            git show f35a6b95:tools/validation/ChildEnvironment/ChildEnv.cs | Set-Content -Encoding UTF8 (Join-Path $repo '.proof\ChildEnv.before.cs')
            & $dotnet run --project (Join-Path $repo '.proof\driver\Driver.csproj') -c Release "-p:ChildEnvPath=..\ChildEnv.before.cs" "-p:DefineConstants=BEFORE" -o (Join-Path $repo '.proof\out-before')|Out-Host
        }
        'driver-after' {& $dotnet run --project (Join-Path $repo '.proof\driver\Driver.csproj') -c Release "-p:ChildEnvPath=..\..\tools\validation\ChildEnvironment\ChildEnv.cs" -o (Join-Path $repo '.proof\out-after')|Out-Host}
    }
    return $LASTEXITCODE
}
$summary=@()
foreach($step in $Steps -split ','){
    $label,$prep,$suite=$step -split ':'
    git reset -q --hard HEAD
    if($prep -like 'ref=*'){git checkout ($prep.Substring(4)) -- $product;if($LASTEXITCODE){throw 'checkout failed'}}
    elseif($prep -like 'tree=*'){git checkout ($prep.Substring(5)) -- backend tools;if($LASTEXITCODE){throw 'checkout failed'}}
    elseif($prep -like 'patch=*'){git apply (Join-Path $repo ('.proof\faults\'+$prep.Substring(6)+'.patch'));if($LASTEXITCODE){throw 'patch failed'}}
    Write-Output ('STEP '+$label+' ('+$prep+') suite '+$suite)
    git diff --stat
    $code=Suite $suite
    Write-Output ('EXIT '+$label+' '+$code)
    $summary+=$label+' exit '+$code
}
git reset -q --hard HEAD
$summary
