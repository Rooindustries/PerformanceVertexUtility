param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $root 'tools\validation\Shared\RegistryRedirect.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$id=[Guid]::NewGuid().ToString('N')
$out=Join-Path ([IO.Path]::GetPathRoot([Environment]::SystemDirectory)) ('roo-industries-wide-temp-check-'+$id)
$suite=Join-Path (Get-RooIndustriesProgramData) 'RooIndustriesOptimizationSuite'
$aside=$suite+'-wide-temp-check-'+$id
$security=[Security.AccessControl.DirectorySecurity]::new()
$security.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$moved=$false
$problems=[Collections.Generic.List[string]]::new()
try{
    if(Test-Path -LiteralPath $suite){
        try{Assert-RooIndustriesDisposableMachine}catch{throw ('The shared helper folder '+$suite+' already exists. The check moves it aside only on a GitHub-hosted runner, a Depot runner or a booked test VM, so it changed nothing here.')}
        if(Test-Path -LiteralPath $aside){throw ('The shared helper folder '+$suite+' was not moved aside, because '+$aside+' already exists.')}
        $sddl=(Get-Acl -LiteralPath $suite).Sddl
        try{[IO.Directory]::Move($suite,$aside)}catch{throw ('The shared helper folder '+$suite+' could not be moved aside to '+$aside+': '+$_.Exception.Message)}
        $moved=$true
    }
    $null=[IO.Directory]::CreateDirectory($out,$security)
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tools\validation\Release\Test-WideDataFolderTemp.ps1') -Source $root -OutDir $out -DotNetPath $DotNetPath
    $exit=$LASTEXITCODE
    if($exit -ne 0){
        $build=Join-Path $out 'build.log'
        if(Test-Path -LiteralPath $build){Get-Content -LiteralPath $build}
        $result=Join-Path $out 'result.json'
        $failed='The wide data folder temp check failed with exit '+$exit
        if(Test-Path -LiteralPath $result){
            try{
                $rows=Get-Content -LiteralPath $result -Raw|ConvertFrom-Json
                $reasons=@($rows|Where-Object {-not $_.passed}|ForEach-Object {$_.check+$(if($_.detail){' :: '+$_.detail})}) -join '; '
                if($reasons){$failed+=': '+$reasons}
            }
            catch{$failed+=' and its result.json could not be read: '+$_.Exception.Message}
        }
        $problems.Add($failed)
    }
}
catch{$problems.Add($_.Exception.Message)}
finally{
    try{if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Recurse -Force}}catch{$problems.Add('The check folder '+$out+' was not removed: '+$_.Exception.Message)}
    if($moved){
        if(Test-Path -LiteralPath $suite){$problems.Add('Something recreated '+$suite+' during the check, so the original shared helper folder stays at '+$aside+' and both were kept.')}
        else{
            try{
                [IO.Directory]::Move($aside,$suite)
                if((Get-Acl -LiteralPath $suite).Sddl -cne $sddl){$problems.Add('The shared helper folder was put back from '+$aside+' to '+$suite+', but its permissions no longer match the ones it had before the check.')}
            }
            catch{$problems.Add('The shared helper folder was not put back from '+$aside+' to '+$suite+': '+$_.Exception.Message)}
        }
    }
    if($problems.Count){throw ($problems -join ' ')}
}
