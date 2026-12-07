$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$out=Join-Path ([IO.Path]::GetTempPath()) ('release-app-start-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
New-Item -ItemType Directory -Path $out|Out-Null
try{& (Join-Path $root 'tools\validation\AppSweepUi\Test-ReleaseAppStart.ps1') -Source $root -OutDir $out}finally{Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue}
exit $LASTEXITCODE
