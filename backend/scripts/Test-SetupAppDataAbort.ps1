$ErrorActionPreference='Stop'
$principal=[Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if(-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    Write-Output 'SKIP The setup AppData check needs administrator rights'
    return
}
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $root 'tools\validation\Shared\FixtureTree.ps1')
$temp=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp'
$out=Join-Path $temp ('roo-industries-setup-abort-'+[Guid]::NewGuid().ToString('N'))
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$check=Join-Path $root 'tools\validation\Release\Test-SetupAppDataAbort.ps1'
try{
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $check -Source $root -OutDir $out
    $exit=$LASTEXITCODE
    if($exit -ne 0){
        $result=Join-Path $out 'result.json'
        $steps=@()
        if(Test-Path -LiteralPath $result){
            $rows=Get-Content -LiteralPath $result -Raw -Encoding UTF8
            $rows
            $steps=@(($rows|ConvertFrom-Json).detail -match 'step=fixture-')
        }
        throw ((@("The setup AppData check failed with exit $exit")+$steps) -join '; ')
    }
}
finally{
    Remove-RooIndustriesFixtureTree $out -IfPresent
}
