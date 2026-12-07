$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$out=Join-Path ([IO.Path]::GetTempPath()) ('release-ownership-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
try{& (Join-Path $root 'tools\validation\Release\Test-ReleaseOwnershipMenu.ps1') -Source $root -OutDir $out}finally{Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue}
exit $LASTEXITCODE
