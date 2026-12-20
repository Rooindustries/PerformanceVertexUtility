$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$root=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Add-Type -Path (Join-Path $root 'tools\validation\BackgroundPolling\BackgroundPollingWatch.cs') -ReferencedAssemblies System.Management
$governor=Join-Path $root 'tools\validation\Governor'
$runner=Join-Path $root 'tools\validation\Release\Invoke-IntegrationVerification.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($runner,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'The integration runner does not parse'}
foreach($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Assert-PlainRecoveryPath','New-SealedDirectory','Assert-SealedRecovery'},$false)){. ([scriptblock]::Create($node.Extent.Text))}
$frame='C:\Windows\Temp\roo-industries-percent-folders'
$marker=Join-Path $frame 'fixture-owner.txt'
$frameId=[Guid]::NewGuid().ToString('N')
$fixture=Join-Path $frame $frameId
$source=Join-Path $fixture 'source'
$failed=@()
$createdFixture=$false
New-SealedDirectory $frame
try {
    New-SealedDirectory $fixture
    $createdFixture=$true
    [IO.File]::WriteAllText($marker,'Roo Industries percent folders owned scratch')
    New-SealedDirectory $source
    foreach($folder in 'tools','tools\validation','tools\validation\Governor','tools\validation\LoadTimes','tools\validation\Shared','backend','backend\scripts','backend\native','backend\native\ProcessOutput'){
        New-SealedDirectory (Join-Path $source $folder)
    }
    New-SealedDirectory (Join-Path $source 'backend\native\Storage')
    $files=@{}
    foreach($name in @(
        'tools/validation/Governor/Test-GovernorInstalled.ps1'
        'tools/validation/LoadTimes/CleanupOwnership.Common.ps1'
        'tools/validation/Shared/RegistryRedirect.ps1'
        'backend/native/Storage/RooIndustriesPublication.cs'
        'backend/scripts/Invoke-GovernorSetup.ps1'
        'backend/scripts/BrandCompatibility.Common.ps1'
        'backend/scripts/Start-RooIndustriesHelper.cmd'
        'backend/native/ProcessOutput/RooIndustriesProcessStop.cs'
    )){
        $original=Join-Path $root $name
        $files[$name]=(Get-FileHash -LiteralPath $original).Hash
        [IO.File]::Copy($original,(Join-Path $source $name))
    }
    $manifest=@{
        protocol='roo-industries-source-snapshot/v2'
        machine=$env:COMPUTERNAME
        sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        frameId=$frameId
        files=$files
    }
    $manifest|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $source 'source-verification.json') -Encoding UTF8
    foreach($run in @(
        @{name='Test-GovernorOtherUserCleanup.ps1';passes=20;arguments=@('-OutDir',(Join-Path $fixture 'other-user'))},
        @{name='Test-GovernorOtherUserInterrupted.ps1';passes=3;arguments=@()},
        @{name='Test-GovernorEnvironmentCleanup.ps1';passes=6;arguments=@('-Script',(Join-Path $PSScriptRoot 'GovernorScenarios\Launcher.ps1'),'-OutDir',(Join-Path $fixture 'environment'))},
        @{name='Test-GovernorFixtureCleanup.ps1';passes=3;arguments=@('-Script',(Join-Path $governor 'Test-GovernorSetupFallbacks.ps1'),'-OutDir',(Join-Path $fixture 'identity'))},
        @{name='Test-InstalledFixtureOwnership.ps1';passes=15;arguments=@('-Source',$source,'-OutDir',(Join-Path $fixture 'installed'),'-ExpectedMachine',$env:COMPUTERNAME)},
        @{name='Test-SetupResumeUsers.ps1';passes=12;arguments=@('-Source',$source,'-OutDir',(Join-Path $fixture 'setup-resume'))}
    )){
        $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'))
        $start.Arguments=Join-RooIndustriesWindowsArguments (@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',(Join-Path $governor $run.name))+$run.arguments)
        $child=[RooIndustriesJobChild]::Start($start)
        $watch=$null
        try {
            $watch=[BackgroundPollingWatch]::new($child.Id)
            $child.Process.WaitForExit()
            Write-Host "Harness pid=$($child.Id) image=$($start.FileName) command=$($start.Arguments.Replace($env:COMPUTERNAME,'[machine]')) alive=$(-not $child.HasExited)"
            $seen=$watch.Polled()
            foreach($row in $seen){
                $command=if($row.Name -in 'net.exe','net1.exe'){'[account operation]'}else{$row.CommandLine}
                Write-Host "Fixture pid=$($row.Pid) image=$($row.Name) command=$command alive=$($watch.Running($row.Pid))"
            }
            foreach($row in $watch.Traced()){
                if($row.Pid -notin $seen.Pid){Write-Host "Fixture pid=$($row.Pid) image=$($row.Name) command=unavailable (start trace only)"}
            }
            if(-not $child.TryFinish(5000)){
                $members=$child.GetProcessIds()
                Write-Host "Remaining job members for $($run.name): $($members -join ', ')"
                foreach($id in $members){
                    $row=Get-CimInstance Win32_Process -Filter "ProcessId=$id"
                    $command=if($row.Name -in 'net.exe','net1.exe'){'[account operation]'}else{$row.CommandLine}
                    Write-Host "Remaining pid=$id parent=$($row.ParentProcessId) image=$($row.Name) command=$command"
                }
                $child.Stop("$($run.name) exited but its job or output stayed open")
            }
            $answer=$child.Output -split '\r?\n'
            $code=$child.ExitCode
        } finally {
            try{if($watch){$watch.Dispose()}}finally{$child.Dispose();$child.Release()}
        }
        $passes=@(@($answer) -match '^PASS ').Count;$fails=@(@($answer) -match '^FAIL ').Count;$skips=@(@($answer) -cmatch '^SKIP').Count
        if($code -ne 0 -or $fails -or $skips -or $passes -ne $run.passes){$detail=@(@($answer) -match '^FAIL ');if(-not$detail.Count){$detail=@(@($answer) -match '\S'|Select-Object -Last 3)};$failed+=$run.name+': exit '+$code+', PASS '+$passes+' of '+$run.passes+', FAIL '+$fails+', SKIP '+$skips+' :: '+($detail -join ' | ')}
    }
} finally {
    if($createdFixture){
        Assert-PlainRecoveryPath $fixture
        Remove-Item -LiteralPath $fixture -Recurse -Force
        [IO.File]::Delete($marker)
    }
    [IO.Directory]::Delete($frame)
}
if($failed.Count){throw ('These governor cleanup harnesses did not pass: '+($failed -join '; '))}
'Completed 5 governor cleanup harnesses.'
