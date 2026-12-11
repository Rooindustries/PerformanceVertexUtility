$ErrorActionPreference='Stop'
$governor=Join-Path $PSScriptRoot '..\..\tools\validation\Governor'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-governor-cleanup-'+[Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($fixture)|Out-Null
$failed=@()
try {
    foreach($run in @(
        @{name='Test-GovernorOtherUserCleanup.ps1';passes=18;arguments=@('-OutDir',(Join-Path $fixture 'other-user'))},
        @{name='Test-GovernorOtherUserInterrupted.ps1';passes=3;arguments=@()},
        @{name='Test-GovernorEnvironmentCleanup.ps1';passes=6;arguments=@('-Script',(Join-Path $PSScriptRoot 'GovernorScenarios\Launcher.ps1'),'-OutDir',(Join-Path $fixture 'environment'))},
        @{name='Test-GovernorFixtureCleanup.ps1';passes=3;arguments=@('-Script',(Join-Path $governor 'Test-GovernorSetupFallbacks.ps1'),'-OutDir',(Join-Path $fixture 'identity'))}
    )){
        $arguments=$run.arguments
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $governor $run.name) @arguments|Tee-Object -Variable answer
        if($LASTEXITCODE -ne 0 -or @(@($answer) -match '^FAIL ').Count -or @(@($answer) -match '^PASS ').Count -ne $run.passes){$failed+=$run.name}
    }
} finally {
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
if($failed.Count){throw ('These governor cleanup harnesses did not pass: '+($failed -join ', '))}
'Completed 4 governor cleanup harnesses.'
