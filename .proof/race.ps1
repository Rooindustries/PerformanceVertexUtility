param([string]$Ref='')
$ErrorActionPreference='Stop'
$repo=(Get-Location).Path
if($Ref){git checkout $Ref -- backend/scripts;if($LASTEXITCODE){throw 'checkout failed'}}
. (Join-Path $repo 'backend\scripts\GameTuneSession.Common.ps1')
$dir=[IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP ('race-'+[guid]::NewGuid().ToString('N')))).FullName
$target=Join-Path $dir 'session.json'
Write-RooIndustriesGameTuneJsonFile ([pscustomobject]@{n=0}) $target
foreach($share in @('Read','ReadWrite','ReadWrite, Delete')){
    $held=[IO.File]::Open($target,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]$share)
    try {Write-RooIndustriesGameTuneJsonFile ([pscustomobject]@{n=1}) $target;$said='replaced'}
    catch {$e=$_.Exception;while($e.InnerException){$e=$e.InnerException};$said='threw '+$e.GetType().Name+' 0x'+('{0:X8}' -f $e.HResult)+': '+$e.Message}
    finally {$held.Dispose()}
    Write-Output ('HELD reader share '+$share+': '+$said)
}
$stop=Join-Path $dir 'stop'
foreach($pause in @(0,100)){
    if(Test-Path -LiteralPath $stop){Remove-Item -LiteralPath $stop}
    $reader=[powershell]::Create().AddScript({param($Path,$Stop,$Pause) $reads=0;while(-not [IO.File]::Exists($Stop)){try{$null=[IO.File]::ReadAllText($Path)|ConvertFrom-Json}catch{};$reads++;if($Pause){Start-Sleep -Milliseconds $Pause}};$reads}).AddArgument($target).AddArgument($stop).AddArgument($pause)
    $async=$reader.BeginInvoke()
    $writes=0;$failures=0;$first=''
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($clock.Elapsed.TotalSeconds -lt 60){
        try {Write-RooIndustriesGameTuneJsonFile ([pscustomobject]@{n=$writes;restorable=$true}) $target}
        catch {$failures++;if(-not $first){$e=$_.Exception;while($e.InnerException){$e=$e.InnerException};$first=$e.Message}}
        $writes++
    }
    [IO.File]::WriteAllText($stop,'')
    $reads=$reader.EndInvoke($async)
    $reader.Dispose()
    Write-Output ('RACE reader pause '+$pause+' ms: '+$writes+' writes, '+$failures+' threw, reads '+$reads+$(if($first){', first: '+$first}))
}
