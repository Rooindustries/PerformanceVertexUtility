$ErrorActionPreference='Stop'
$release=Join-Path $PSScriptRoot '..\..\tools\validation\Release'
$frame=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-data-guards-'+[Guid]::NewGuid().ToString('N'))
$evidence=Join-Path $frame 'evidence'
[IO.Directory]::CreateDirectory($frame)|Out-Null
$passed=$false
try {
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $release 'Test-DataFolderGuardEvidence.ps1') -Runner (Join-Path $release 'Invoke-IntegrationVerification.ps1') -Evidence $evidence -ExpectedMachine $env:COMPUTERNAME|Tee-Object -Variable answer
    $exit=$LASTEXITCODE
    $proof=Join-Path $evidence 'result.json'
    $result=if(Test-Path -LiteralPath $proof){Get-Content -LiteralPath $proof -Raw -Encoding UTF8|ConvertFrom-Json}
    $checks=@($result.checks)
    $lines=@($answer)
    $passed=$exit -eq 0 -and -not @($lines -cmatch '^(FAIL|SKIP)').Count -and @($lines -cmatch '^PASS ').Count -eq 1 -and $result.passed -eq $true -and $result.fixtureRemoved -eq $true -and $result.actualGuardFailures -eq 2 -and $checks.Count -eq 3 -and -not @($checks|Where-Object {$_.passed -ne $true}).Count
} finally {
    if(Test-Path -LiteralPath $frame){Remove-Item -LiteralPath $frame -Recurse -Force}
}
if(-not$passed){throw 'Test-DataFolderGuardEvidence.ps1 did not pass'}
'Completed 1 data-folder guard harness.'
