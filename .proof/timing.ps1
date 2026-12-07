$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
$dotnet=(Get-Command dotnet.exe).Source
$head=(git rev-parse HEAD)
foreach($round in 1..3){
    foreach($side in @('main','branch')){
        if($side -eq 'main'){git checkout d171468c4 -- backend}else{git checkout $head -- backend}
        if($LASTEXITCODE){throw 'checkout failed'}
        $text=& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'backend\scripts\Test-GovernorScenarios.ps1') -Scenario 'ClaimsGameBackupFirst,ClaimsGameBackupFirst,ClaimsGameBackupFirst' -DotNetPath $dotnet|Out-String
        $seconds=@([regex]::Matches($text,'secondsToRecordedSession = ([0-9.]+)')|ForEach-Object {[math]::Round([double]$_.Groups[1].Value,2)})
        Write-Output ('TIMING round '+$round+' '+$side+': '+($seconds -join ', ')+' passed '+([regex]::Matches($text,'RESULT ClaimsGameBackupFirst PASSED').Count))
    }
}
git checkout $head -- backend
