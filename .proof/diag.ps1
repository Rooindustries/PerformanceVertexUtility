param([string]$Prep='',[int]$Times=1,[string]$Scenario='ClaimsGameBackupFirst')
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
foreach($item in @($Prep -split ';'|Where-Object {$_})){$ref,$path=$item -split '=',2;git checkout $ref -- $path;if($LASTEXITCODE){throw 'checkout failed'}}
git apply (Join-Path $repo '.proof\diag.patch');if($LASTEXITCODE){throw 'patch failed'}
git status --short|Out-Host
$dotnet=(Get-Command dotnet.exe).Source
$failed=0
for($i=1;$i -le $Times;$i++){
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-GovernorScenarios.ps1') -Scenario $Scenario -DotNetPath $dotnet|Out-Host
    Write-Output ('RUN '+$i+' exit '+$LASTEXITCODE)
    if($LASTEXITCODE){$failed++}
}
exit $failed
