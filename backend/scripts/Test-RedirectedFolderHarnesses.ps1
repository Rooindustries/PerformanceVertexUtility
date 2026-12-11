$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$root=(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$harness=Join-Path $root 'tools\validation\RedirectedFolders'
$userProfile=[Environment]::GetFolderPath('UserProfile')
if(-not $userProfile -or -not [IO.Directory]::Exists($userProfile)){throw 'The token profile folder is missing.'}
$scratch=Join-Path $userProfile ('roo-industries-redirected-'+[Guid]::NewGuid().ToString('N'))
$machine=Join-Path ([IO.Path]::GetPathRoot([Environment]::SystemDirectory)) ('roo-industries-redirected-machine-'+[Guid]::NewGuid().ToString('N'))
$before=Join-Path $scratch 'live-before.json'
$after=Join-Path $scratch 'live-after.json'
$failures=New-Object System.Collections.Generic.List[string]
$iscc=@((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),(Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'))|Where-Object {Test-Path -LiteralPath $_}|Select-Object -First 1
if(-not $iscc){throw 'Inno Setup 6 was not found.'}
function Read-LiveState([string]$Path){@((Get-Content -LiteralPath $Path -Raw|ConvertFrom-Json).PSObject.Properties|ForEach-Object {$_.Name+'='+$_.Value}|Sort-Object)}
function Invoke-Harness([string]$Name,[string]$Phase,[int]$Rows,[string[]]$Key,[string[]]$Arguments){
    $ErrorActionPreference='Continue'
    'RUN '+$Name
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $harness ($Name+'.ps1')) -Repo $root -Scratch $scratch @Arguments|Tee-Object -Variable answer
    $exit=$LASTEXITCODE
    $skipped=@($answer) -cmatch '^SKIP'
    $result=@($answer) -cmatch '^RESULT '
    $file=Join-Path $scratch ($Phase+'.jsonl')
    $found=@(if(Test-Path -LiteralPath $file){Get-Content -LiteralPath $file -Encoding UTF8|Where-Object {$_}|ForEach-Object {$_|ConvertFrom-Json}})
    $cases=@($found|ForEach-Object {$row=$_;@($Key|ForEach-Object {$row.$_}) -join '|'}|Sort-Object -Unique)
    $failed=@($found|Where-Object {$_.passed -ne $true}|ForEach-Object {$_|ConvertTo-Json -Compress})
    if($exit -ne 0 -or $found.Count -ne $Rows -or $cases.Count -ne $Rows -or $failed.Count -or $skipped.Count -or $result.Count -ne 1){$failures.Add($Name+': exit '+$exit+', '+$cases.Count+' of '+$Rows+' cases'+$(if($failed.Count){', failed '+($failed -join ', ')})+$(if($skipped.Count){', '+($skipped -join ', ')})+$(if($result.Count -ne 1){', '+$result.Count+' RESULT lines'}))}
}
try {
    [IO.Directory]::CreateDirectory($scratch)|Out-Null
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)')
    [IO.Directory]::SetAccessControl($scratch,$acl)
    $acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    foreach($path in $machine,(Join-Path $machine 'ProgramData')){[IO.Directory]::CreateDirectory($path,$acl)|Out-Null}
    $folders=Join-Path $scratch 'folders'
    [IO.File]::WriteAllText((Join-Path $scratch 'fixture-owner.txt'),'Redirected folder fixture')
    [IO.File]::WriteAllText((Join-Path $scratch 'fixture-folders.txt'),$folders)
    [IO.File]::WriteAllText((Join-Path $scratch 'fixture-machine.txt'),$machine)
    foreach($name in 'Local','Roaming'){[IO.Directory]::CreateDirectory((Join-Path $folders ('redir\'+$name)))|Out-Null}
    & (Join-Path $harness 'Capture-LiveState.ps1') -Out $before
    Invoke-Harness 'Test-RedirectedFolders' 'after' 89 @('host','scenario') @('-ExpectedMachine',$env:COMPUTERNAME)
    Invoke-Harness 'Test-RedirectedSetup' 'after-setup' 30 @('host','scenario') @('-ExpectedMachine',$env:COMPUTERNAME,'-IsccPath',$iscc)
    Invoke-Harness 'Test-InstallOverlap' 'overlap' 8 @('host','scenario','layout') @()
} finally {
    try {
        if(Test-Path -LiteralPath $before){
            if((Get-Content -LiteralPath $before -Raw|ConvertFrom-Json).'missing-poison-exists' -eq 'False'){
                try {& (Join-Path $harness 'Clear-DirectPoisonControl.ps1') -Scratch $scratch -ExpectedMachine $env:COMPUTERNAME} catch {$failures.Add($_.Exception.Message)}
            }
            & (Join-Path $harness 'Capture-LiveState.ps1') -Out $after
            $changed=@(Compare-Object (Read-LiveState $before) (Read-LiveState $after)|ForEach-Object {$_.InputObject})
            if($changed.Count){$failures.Add('Live state changed: '+($changed -join ', '))}
        }
    } finally {
        if(Test-Path -LiteralPath $machine){Remove-Item -LiteralPath $machine -Recurse -Force}
        Remove-RooIndustriesFixtureLinks $scratch
        if(Test-Path -LiteralPath $scratch){Remove-Item -LiteralPath $scratch -Recurse -Force}
    }
}
if($failures.Count){throw ('Redirected folder harnesses failed: '+($failures -join '; '))}
'Completed 3 redirected folder harnesses.'
