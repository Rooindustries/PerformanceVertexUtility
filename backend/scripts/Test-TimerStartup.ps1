$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$out=Join-Path ([IO.Path]::GetTempPath()) ('timer-startup-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
try{& (Join-Path $root 'tools\validation\Tweaks\Test-TimerStartup.ps1') -OutRoot $out}finally{Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue}
exit $LASTEXITCODE
