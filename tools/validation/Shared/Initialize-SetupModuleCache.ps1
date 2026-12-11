param([Parameter(Mandatory = $true)][string]$IsccPath)
$ErrorActionPreference = 'Stop'
$isDepotRunner = $env:RUNNER_ENVIRONMENT -eq 'self-hosted' -and $env:RUNNER_NAME -like 'depot-*' -and -not [string]::IsNullOrWhiteSpace($env:DEPOT_ORG_ID)
$isDisposableRunner = $env:GITHUB_ACTIONS -eq 'true' -and ($env:RUNNER_ENVIRONMENT -eq 'github-hosted' -or $isDepotRunner)
if (-not $isDisposableRunner) {
    Write-Output 'Setup module cache warm-up skipped: this is not a disposable CI runner.'
    return
}
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$cache = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\Windows\PowerShell\ModuleAnalysisCache'
$work = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-cache-' + [Guid]::NewGuid().ToString('N'))
function Get-CacheSize { $file = Get-Item -LiteralPath $cache -Force -ErrorAction SilentlyContinue; if ($file) { $file.Length } else { 0 } }
function Start-SetupShell([int]$HoldSeconds) {
    Remove-Item -LiteralPath (Join-Path $work 'warm-report.txt') -ErrorAction SilentlyContinue
    $setup = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), ('/warm=' + $HoldSeconds)) -PassThru
    $setup.WaitForExit()
    $report = @(Get-Content -LiteralPath (Join-Path $work 'warm-report.txt'))
    $quick = [regex]::Match(($report -join "`n"), '(?m)^quick ran=1 exit=0 ms=(\d+)$')
    if (-not $quick.Success) { throw ('A setup-style PowerShell start did not finish: ' + ($report -join ', ')) }
    [int]$quick.Groups[1].Value
}
try {
    [IO.Directory]::CreateDirectory((Join-Path $work 'setup-temp')) | Out-Null
    & $IsccPath /Q "/DOutputDir=$work" (Join-Path $repoRoot 'tools\release\SetupProcess.Test.iss')
    if ($LASTEXITCODE -ne 0) { throw 'The setup process check did not compile.' }
    $before = Get-CacheSize
    $cold = Start-SetupShell 0
    if ($cold -lt 3000) {
        Write-Output ('Setup module cache already warm: a setup-style start took ' + $cold + ' ms; ' + $cache + ' is ' + $before + ' bytes.')
        return
    }
    $warm = Start-SetupShell 30
    $after = Get-CacheSize
    $seen = 'a setup-style start took ' + $cold + ' ms before and ' + $warm + ' ms after a 30 s hold; ' + $cache + ' went from ' + $before + ' to ' + $after + ' bytes'
    if ($warm -ge 3000 -or $after -le $before) { throw ('Warming the setup module cache did not take: ' + $seen) }
    Write-Output ('Setup module cache warmed: ' + $seen + '.')
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
