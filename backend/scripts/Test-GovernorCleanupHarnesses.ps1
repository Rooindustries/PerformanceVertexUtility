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
        $arguments=$run.arguments;$answer=$null
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $governor $run.name) @arguments|Tee-Object -Variable answer
        $passes=@(@($answer) -match '^PASS ').Count;$fails=@(@($answer) -match '^FAIL ').Count;$skips=@(@($answer) -cmatch '^SKIP').Count
        if($LASTEXITCODE -ne 0 -or $fails -or $skips -or $passes -ne $run.passes){$failed+=$run.name+': exit '+$LASTEXITCODE+', PASS '+$passes+' of '+$run.passes+', FAIL '+$fails+', SKIP '+$skips}
    }
} finally {
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
if($failed.Count){throw ('These governor cleanup harnesses did not pass: '+($failed -join '; '))}
'Completed 4 governor cleanup harnesses.'
