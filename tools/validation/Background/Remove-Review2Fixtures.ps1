param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$OutRoot)
$ErrorActionPreference='Stop'
. (Join-Path $Source 'backend\scripts\Validation.Common.ps1')
$manifest=Join-Path $OutRoot 'fixtures.json'
if(Test-Path -LiteralPath $manifest){Remove-RooIndustriesProtectedFixtureRoot (Get-Content -LiteralPath $manifest -Raw|ConvertFrom-Json).timerAppRoot}
