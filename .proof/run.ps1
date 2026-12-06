param([string]$Steps)
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
$dotnet=(Get-Command dotnet.exe).Source
$product=@(Get-Content (Join-Path $repo '.proof\product.txt'))
function Baseline([string[]]$Arguments){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Baseline.ps1') @Arguments|Out-Host;return $LASTEXITCODE}
function Suite([string]$Name){
    $ErrorActionPreference='Continue'
    $failed=0
    $names=switch($Name){
        'touched' {'Test-ReportDestinations.ps1','Test-ProcessCpuSets.ps1','Test-BulkUninstall.ps1','Test-UninstallCleanupApplyPackage.ps1','Test-NvidiaNipExecutor.ps1','host'}
        'shard0' {'shard0'} 'shard1' {'shard1'} 'shard2' {'shard2'}
        default {$Name}
    }
    foreach($test in $names){
        if($test -eq 'host'){& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-OptimizerHost.ps1') -Scenario RequestFiles -DotNetPath $dotnet|Out-Host;$code=$LASTEXITCODE}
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
    elseif($prep -like 'patch=*'){git apply (Join-Path $repo ('.proof\faults\'+$prep.Substring(6)+'.patch'));if($LASTEXITCODE){throw 'patch failed'}}
    Write-Output ('STEP '+$label+' ('+$prep+') suite '+$suite)
    git diff --stat
    $code=Suite $suite
    Write-Output ('EXIT '+$label+' '+$code)
    $summary+=$label+' failed suites '+$code
}
git reset -q --hard HEAD
$summary
