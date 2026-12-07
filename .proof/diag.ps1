param([string]$Prep='',[int]$Times=1,[string]$Scenario='ClaimsGameBackupFirst',[switch]$Shard)
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
foreach($item in @($Prep -split ';'|Where-Object {$_})){$ref,$path=$item -split '=',2;git checkout $ref -- $path;if($LASTEXITCODE){throw 'checkout failed'}}
git apply (Join-Path $repo '.proof\diag.patch');if($LASTEXITCODE){throw 'patch failed'}
git status --short|Out-Host
$dotnet=(Get-Command dotnet.exe).Source
$failed=0
for($i=1;$i -le $Times;$i++){
    if($Shard){
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\scripts\Test-Baseline.ps1') -TestName Test-GovernorScenarios.ps1 -ScenarioShardCount 2 -ScenarioShardIndex 1|Out-Host
        $code=$LASTEXITCODE
        Get-ChildItem -LiteralPath (Join-Path $repo 'artifacts\validation') -Recurse -Filter 'Test-GovernorScenarios.stdout.log'|ForEach-Object {Select-String -LiteralPath $_.FullName -Pattern '^(DIAG|FAIL|RESULT|SUMMARY|MEASURE secondsToRecordedSession)'|ForEach-Object {$_.Line}}
    } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-GovernorScenarios.ps1') -Scenario ($Scenario -split ',') -DotNetPath $dotnet|Out-Host
        $code=$LASTEXITCODE
    }
    Write-Output ('RUN '+$i+' exit '+$code)
    if($code){$failed++}
}
exit $failed
