param([string]$Source,[Parameter(Mandatory=$true)][string]$OutDir,[switch]$WriterOnly)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$OutDir=Join-Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir) ('list-conformance-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
New-Item -ItemType Directory -Path $OutDir|Out-Null
$headRoot=(Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
. (Join-Path $headRoot 'tools\scripts\Release.Checks.ps1')
$checks=New-Object System.Collections.Generic.List[object]
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){
    $checks.Add([pscustomobject]@{passed=$Passed;check=$Name;detail=$Detail})
    $(if($Passed){'PASS '}else{'FAIL '})+$Name+' :: '+$Detail
}
$names=@('Optimizer.Host.exe','Optimizer.Host.dll','Optimizer.Host.runtimeconfig.json','Optimizer.Host.deps.json','Optimizer.Core.dll','hostfxr.dll','hostpolicy.dll','coreclr.dll','System.Private.CoreLib.dll')
$selfContained='{"runtimeOptions":{"tfm":"net8.0","includedFrameworks":[{"name":"Microsoft.NETCore.App","version":"8.0.0"}]}}'
$frameworkDependent='{"runtimeOptions":{"tfm":"net8.0","framework":{"name":"Microsoft.NETCore.App","version":"8.0.0"}}}'
function Get-Digest([byte[]]$Bytes){$sha=[Security.Cryptography.SHA256]::Create();try{[BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','')}finally{$sha.Dispose()}}

$writer=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-list-writer-'+[Guid]::NewGuid().ToString('N'))
$fixture=$null;$task=$null
try {
    New-Item -ItemType Directory -Path $writer|Out-Null
    foreach($name in $names){[IO.File]::WriteAllText((Join-Path $writer $name),$(if($name -like '*.runtimeconfig.json'){$selfContained}else{$name}))}
    Write-ReleaseFileManifest $writer 'Optimizer.Host'
    $expected=-join @(foreach($name in $names){(Get-Digest ([IO.File]::ReadAllBytes((Join-Path $writer $name))))+' '+$name+"`r`n"})
    $written=[IO.File]::ReadAllBytes((Join-Path $writer 'release-files.sha256'))
    Check ([Convert]::ToBase64String($written) -ceq [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes($expected))) ('The release writer in '+$PSVersionTable.PSEdition+' PowerShell '+$PSVersionTable.PSVersion+' writes nine upper-case digest lines in order, CR LF ended, no byte order mark') ([Text.Encoding]::ASCII.GetString($written))
    Remove-Item -LiteralPath (Join-Path $writer 'release-files.sha256')
    [IO.File]::WriteAllText((Join-Path $writer 'Optimizer.Host.runtimeconfig.json'),$frameworkDependent)
    $refusal=try {Write-ReleaseFileManifest $writer 'Optimizer.Host';''} catch {$_.Exception.Message}
    Check ($refusal -match 'Optimizer\.Host\.runtimeconfig\.json is not a self-contained runtime config' -and -not (Test-Path -LiteralPath (Join-Path $writer 'release-files.sha256'))) 'The release writer refuses a shared-runtime config and writes no list' $refusal
    if(-not $WriterOnly){

        if([string]::IsNullOrWhiteSpace($Source)){throw 'Source is required unless -WriterOnly is set.'}
        $Source=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
        . (Join-Path $headRoot 'backend\scripts\Validation.Common.ps1')
        $DotNetPath=(Get-Command dotnet.exe -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
        $ps=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        $fixture=New-RooIndustriesProtectedFixtureRoot
        $release=Join-Path $fixture 'release'
        $hostFolder=Join-Path $release 'backend\bin\optimizer'
        $releaseHost=Join-Path $hostFolder 'Optimizer.Host.exe'
        $list=Join-Path $hostFolder 'release-files.sha256'
        Copy-ReleaseScripts $Source $release
        Copy-Item -LiteralPath (Join-Path $Source 'backend\profiles') -Destination (Join-Path $release 'backend') -Recurse
        & $DotNetPath publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -p:RooIndustriesRelease=true -o $hostFolder|Out-Null
        if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed.'}
        Write-ReleaseFileManifest $hostFolder 'Optimizer.Host'
        $valid=[IO.File]::ReadAllBytes($list)
        $other=Join-Path $fixture 'other\Optimizer.Host.exe'
        New-Item -ItemType Directory -Path (Split-Path $other -Parent)|Out-Null
        Copy-Item -LiteralPath $releaseHost -Destination $other

        . (Join-Path $release 'backend\scripts\BrandCompatibility.Common.ps1')
        $taskName='RooIndustriesListConformance-'+[Guid]::NewGuid().ToString('N')
        function Invoke-Cmd([string]$Program,[string]$Name){
            $action=New-RooIndustriesElevatedTaskAction -Executable $Program -WorkingDirectory $release
            $script:task=Register-ScheduledTask -TaskName $taskName -Action $action -Principal (New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest) -Force
            $started=[DateTime]::UtcNow
            Start-ScheduledTask -TaskName $taskName
            $deadline=$started.AddSeconds(60)
            do {Start-Sleep -Milliseconds 250;$info=Get-ScheduledTaskInfo -TaskName $taskName} while(((Get-ScheduledTask -TaskName $taskName).State -eq 'Running' -or $info.LastRunTime.ToUniversalTime() -lt $started.AddSeconds(-2)) -and [DateTime]::UtcNow -lt $deadline)
            $output=Join-Path $OutDir ('cmd-'+$Name+'.out')
            $line=$action.Arguments -replace '^--headless "[^"]+" ',''
            $direct=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -ArgumentList $line -WorkingDirectory $release -Wait -PassThru -NoNewWindow -RedirectStandardOutput $output -RedirectStandardError ([IO.Path]::ChangeExtension($output,'.err'))
            return [pscustomobject]@{task=$info.LastTaskResult;exit=$direct.ExitCode;text=[IO.File]::ReadAllText($output)+[IO.File]::ReadAllText([IO.Path]::ChangeExtension($output,'.err'))}
        }
        function Invoke-Host([string]$Name){
            $output=Join-Path $OutDir ('host-'+$Name+'.out')
            $run=Start-Process -FilePath $releaseHost -WorkingDirectory $release -Wait -PassThru -NoNewWindow -RedirectStandardOutput $output -RedirectStandardError ([IO.Path]::ChangeExtension($output,'.err'))
            return [pscustomobject]@{exit=$run.ExitCode;text=[IO.File]::ReadAllText($output)+[IO.File]::ReadAllText([IO.Path]::ChangeExtension($output,'.err'))}
        }
        function Invoke-Worker([string]$Name){
            $modules=(Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules')+';'+(Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsPowerShell\Modules')
            $command="`$ProgressPreference='SilentlyContinue'; `$env:PSModulePath='"+$modules+"'; [Console]::OutputEncoding=[Text.UTF8Encoding]::new(`$false); try{`$ErrorActionPreference='Stop';& '"+(Join-Path $release 'backend\scripts\Invoke-ProcessPolicyWorker.ps1')+"' -Action Status -PolicyRoot '"+(Join-Path $fixture ('policy-'+$Name))+"'}catch{[Console]::Error.WriteLine(`$_.Exception.Message);exit 1}"
            $output=Join-Path $OutDir ('worker-'+$Name+'.out')
            Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) -WorkingDirectory $release -Wait -NoNewWindow -RedirectStandardOutput $output -RedirectStandardError ([IO.Path]::ChangeExtension($output,'.err'))|Out-Null
            return [IO.File]::ReadAllText($output)+[IO.File]::ReadAllText([IO.Path]::ChangeExtension($output,'.err'))
        }
        $ascii=[Text.Encoding]::ASCII
        $lines=@(($ascii.GetString($valid) -split "`r`n")[0..8])
        $crlf="`r`n"
        function Join-List([string[]]$Lines,[string]$End="`r`n"){$ascii.GetBytes((($Lines -join $End)+$End))}
        function Set-Line([int]$Index,[string]$Text){$copy=[string[]]$lines.Clone();$copy[$Index]=$Text;Join-List $copy}
        $digest=($lines[7] -split ' ')[0]
        $cases=[ordered]@{
            'valid'=@((Join-List $lines),'accept','accept')
            'wrong digest'=@((Set-Line 4 (('0'*64)+' Optimizer.Core.dll')),'file:Optimizer.Core.dll','file:Optimizer.Core.dll')
            'missing name'=@((Set-Line 7 ($digest+' ')),'list','list')
            'duplicate displacing coreclr'=@((Set-Line 7 $lines[6]),'list','list')
            'eight records'=@((Join-List @($lines[0..6]+$lines[8])),'list','list')
            'tenth record'=@((Join-List @($lines+($digest+' extra.dll'))),'list','list')
            'unknown name'=@((Set-Line 7 ($digest+' coreclr2.dll')),'list','list')
            'upper-case name'=@((Set-Line 7 ($digest+' CORECLR.DLL')),'list','list')
            'non-ASCII name'=@(([byte[]]((Set-Line 7 ($digest+' corecl?.dll'))|ForEach-Object {if($_ -eq 63){0xE9}else{$_}})),'list','list')
            'trailing blank line'=@((Join-List @($lines+'')),'list','list')
            'quote in a name'=@((Set-Line 7 ($digest+' core"clr.dll')),'list','list')
            'semicolon line'=@((Set-Line 7 (';'+$lines[7])),'list','list')
            'malformed slot'=@((Set-Line 7 ($digest.Substring(1)+' coreclr.dll')),'list','file:coreclr.dll')
            'byte order mark'=@(([byte[]](0xEF,0xBB,0xBF)+(Join-List $lines)),'list','file:Optimizer.Host.exe')
            'tab'=@((Set-Line 7 ($lines[7] -replace ' ',"`t")),'list','list')
            'LF only'=@((Join-List $lines "`n"),'list','limit')
            'missing last CR LF'=@(($ascii.GetBytes($lines -join $crlf)),'list','limit')
            'lower-case hex'=@((Join-List @($lines|ForEach-Object {$h,$n=$_ -split ' ',2;$h.ToLowerInvariant()+' '+$n})),'list','limit')
            'two spaces'=@((Set-Line 7 ($lines[7] -replace ' ','  ')),'list','limit')
            'lone CR'=@(($ascii.GetBytes(($lines[0..3] -join $crlf)+"`r"+($lines[4..8] -join $crlf)+$crlf)),'list','limit')
        }
        function Get-Pattern([string]$Verdict){
            if($Verdict -eq 'list'){return 'App files are missing or damaged: release-files\.sha256 does not match'}
            if($Verdict -like 'file:*'){return 'App files are missing or damaged: '+[regex]::Escape($Verdict.Substring(5))+' does not match'}
            return 'Provide an action'
        }
        $accepted='Provide an action'
        $limits=[ordered]@{}
        foreach($case in $cases.Keys){
            $bytes,$verdict,$cmdVerdict=$cases[$case]
            [IO.File]::WriteAllBytes($list,[byte[]]$bytes)
            try {
                $run=Invoke-Host $case
                Check ($run.text -match (Get-Pattern $verdict)) ('Optimizer.Host started directly, list '+$case+': '+$verdict) $run.text
                $text=Invoke-Worker $case
                $workerOk=if($verdict -eq 'accept'){$text -notmatch 'App files are missing or damaged|App folder is not protected'}else{$text -match (Get-Pattern $verdict)}
                Check $workerOk ('Process policy worker, list '+$case+': '+$verdict) $text
                $run=Invoke-Cmd $releaseHost ($case -replace '\W','-')
                if($cmdVerdict -eq 'limit'){
                    $refused=$run.task -eq 86 -and $run.text -match (Get-Pattern 'list')
                    $limits[$case]=if($refused){'refused the list'}else{'started'}
                    Check ($refused -or ($run.task -notin 86,87,91 -and $run.text -match $accepted)) ('Clean launcher, list '+$case+': refuses the list or starts with every digest matching') ($limits[$case]+'; task '+$run.task+' '+$run.text)
                } else {
                    $cmdOk=if($cmdVerdict -eq 'accept'){$run.task -notin 86,87,91 -and $run.exit -notin 86,87,91 -and $run.text -match $accepted}else{$run.task -eq 86 -and $run.exit -eq 86 -and $run.text -match (Get-Pattern $cmdVerdict)}
                    Check $cmdOk ('Clean launcher through Task Scheduler, list '+$case+': '+$cmdVerdict) ('task '+$run.task+' exit '+$run.exit+' '+$run.text)
                }
            } finally {[IO.File]::WriteAllBytes($list,$valid)}
        }
        $run=Invoke-Cmd $other 'wrong-bundle'
        Check ($run.task -eq 86 -and $run.text -match 'Optimizer\.Host\.exe is not part of the installed app') 'Clean launcher asked to start a program outside the installed bundles refuses it by name' ('task '+$run.task+' '+$run.text)
    }
} catch {
    Check $false 'The conformance run finished' $_.Exception.Message
} finally {
    if($task){Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue}
    Remove-Item -LiteralPath $writer -Recurse -Force -ErrorAction SilentlyContinue
    if($fixture){Remove-RooIndustriesProtectedFixtureRoot $fixture}
    [IO.File]::WriteAllText((Join-Path $OutDir 'result.json'),([pscustomobject]@{checks=@($checks);limits=$limits}|ConvertTo-Json -Depth 4))
}
exit [int](@($checks|Where-Object {-not $_.passed}).Count -gt 0 -or $checks.Count -eq 0)
