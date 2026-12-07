param([string]$Steps)
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
$dotnet=(Get-Command dotnet.exe).Source
$product=@(Get-Content (Join-Path $repo '.proof\product.txt'))
function Baseline([string[]]$Arguments){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Baseline.ps1') @Arguments|Out-Host;return $LASTEXITCODE}
function Script([string]$Name,[string[]]$Arguments){$text=& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo ('backend\scripts\'+$Name)) @Arguments 2>&1|Out-String;return [pscustomobject]@{exit=$LASTEXITCODE;text=$text}}
function MainWritten{
    $failed=0
    $folder=[IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP ('main-written-'+[Guid]::NewGuid().ToString('N')))).FullName
    foreach($case in @(@{name='Get-GameTuneSessionStatus.ps1';args=@('-StateRoot',(Join-Path $folder 'missing-state'))},@{name='Get-SystemOptimizationFacts.ps1';args=@()},@{name='Get-CleanupToolFacts.ps1';args=@('-UtilitiesRoot',$folder)})){
        $path=Join-Path $folder ($case.name+'.json')
        git checkout 4288c6f59 -- $product;if($LASTEXITCODE){throw 'checkout failed'}
        $main=Script $case.name ($case.args+@('-OutputPath',$path))
        $written=(Get-FileHash -LiteralPath $path).Hash
        git reset -q --hard HEAD
        $head=Script $case.name ($case.args+@('-OutputPath',$path))
        $kept=(Get-FileHash -LiteralPath $path).Hash -eq $written
        $ok=$main.exit -eq 0 -and $head.exit -ne 0 -and $head.text -like '*REPORT_NOT_WRITTEN*' -and $kept
        Write-Output ('MAINWRITTEN '+$case.name+' main exit '+$main.exit+', head exit '+$head.exit+', bytes kept '+$kept+': '+$(if($ok){'PASS'}else{'FAIL'}))
        if(-not $ok){$failed++;Write-Output $head.text}
    }
    return $failed
}
function Suite([string]$Name){
    $ErrorActionPreference='Continue'
    $failed=0
    $names=switch($Name){
        'touched' {'Test-ReportDestinations.ps1','Test-ProcessCpuSets.ps1','Test-BulkUninstall.ps1','Test-UninstallCleanupApplyPackage.ps1','Test-NvidiaNipExecutor.ps1','Test-OptimizerCore.ps1','hostfull'}
        'shard0' {'shard0'} 'shard1' {'shard1'} 'shard2' {'shard2'}
        default {$Name}
    }
    foreach($test in $names){
        if($test -eq 'host'){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-OptimizerHost.ps1') -Scenario RequestFiles -DotNetPath $dotnet|Out-Host;$code=$LASTEXITCODE}
        elseif($test -eq 'hostfull'){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-OptimizerHost.ps1') -DotNetPath $dotnet|Out-Host;$code=$LASTEXITCODE}
        elseif($test -eq 'frontend'){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Frontend.ps1') -DotNetPath $dotnet|Out-Host;$code=$LASTEXITCODE}
        elseif($test -eq 'mainwritten'){$code=MainWritten}
        elseif($test -eq 'taskname'){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo '.proof\taskname.ps1')|Out-Host;$code=$LASTEXITCODE}
        elseif($test -like 'shard*'){$code=Baseline @('-ExcludeTestName','Test-GovernorScenarios.ps1','-ShardCount','3','-ShardIndex',$test.Substring(5))}
        else{$code=Baseline @('-TestName',$test)}
        Write-Output ('SUITE '+$test+' exit '+$code)
        if($code -ne 0){$failed++}
    }
    return $failed
}
$summary=@()
foreach($step in $Steps -split ','){
    $label,$prep,$suite=$step -split ':'
    git reset -q --hard HEAD
    if($prep -like 'ref=*'){git checkout ($prep.Substring(4)) -- $product;if($LASTEXITCODE){throw 'checkout failed'}}
    elseif($prep -like 'file=*'){$ref,$path=$prep.Substring(5) -split '=',2;git checkout $ref -- $path;if($LASTEXITCODE){throw 'checkout failed'}}
    elseif($prep -like 'patch=*'){git apply (Join-Path $repo ('.proof\faults\'+$prep.Substring(6)+'.patch'));if($LASTEXITCODE){throw 'patch failed'}}
    Write-Output ('STEP '+$label+' ('+$prep+') suite '+$suite)
    git diff --stat
    $code=Suite $suite
    Write-Output ('EXIT '+$label+' '+$code)
    $summary+=$label+' failed suites '+$code
}
git reset -q --hard HEAD
$summary
