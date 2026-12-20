param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$out=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-wide-temp-check-'+[Guid]::NewGuid().ToString('N'))
$shell=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
try{
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tools\validation\Release\Test-WideDataFolderTemp.ps1') -Source $root -OutDir $out -DotNetPath $DotNetPath
    if($LASTEXITCODE -ne 0){throw ('The wide data folder temp check failed with exit '+$LASTEXITCODE)}
}
finally{
    if(Test-Path -LiteralPath $out){Remove-Item -LiteralPath $out -Recurse -Force}
}
