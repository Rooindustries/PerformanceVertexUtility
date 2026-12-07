param([Parameter(Mandatory=$true)][string]$Source,[Parameter(Mandatory=$true)][string]$OutDir)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$Source=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
$OutDir=Join-Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir) ('installed-launcher-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
New-Item -ItemType Directory -Path $OutDir|Out-Null
$headRoot=(Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
. (Join-Path $headRoot 'tools\scripts\Release.Checks.ps1')
. (Join-Path $headRoot 'backend\scripts\Validation.Common.ps1')
function Write-Manifest([string]$Folder){Write-ReleaseFileManifest $Folder 'Optimizer.Host'}
$checks=New-Object System.Collections.Generic.List[object]
function Check([bool]$Passed,[string]$Name,[string]$Detail=''){
    $checks.Add([pscustomobject]@{passed=$Passed;check=$Name;detail=$Detail})
    $(if($Passed){'PASS '}else{'FAIL '})+$Name+' :: '+$Detail
}
$DotNetPath=(Get-Command dotnet.exe -CommandType Application -ErrorAction Stop|Select-Object -First 1).Source
$fixture=New-RooIndustriesProtectedFixtureRoot
$userRoot=Join-Path $env:LOCALAPPDATA ('Temp\roo-industries-launcher-'+[Guid]::NewGuid().ToString('N'))
$users='*S-1-5-32-545'
$icacls=Join-Path ([Environment]::SystemDirectory) 'icacls.exe'
$developmentCore=Join-Path $Source ('backend\bin\installed-launcher-core-'+[Guid]::NewGuid().ToString('N').Substring(0,12))
$policy=Join-Path $fixture 'release policy\process-rules'
$release=Join-Path $fixture 'release'
$releaseFolder=Join-Path $release 'backend\bin\optimizer'
$releaseHost=Join-Path $releaseFolder 'Optimizer.Host.exe'
$selfContained='{"runtimeOptions":{"tfm":"net8.0","includedFrameworks":[{"name":"Microsoft.NETCore.App","version":"8.0.0"}]}}'
$frameworkDependent='{"runtimeOptions":{"tfm":"net8.0","framework":{"name":"Microsoft.NETCore.App","version":"8.0.0"}}}'
$ps=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$scrub="Get-ChildItem Env:|Where-Object {`$_.Name -match '^(DOTNET_|COMPlus_|CORECLR_|COR_|COREHOST_)'}|Remove-Item"
function Invoke-Child([string]$Name,[string]$Command,[string]$Prefix){
    $body=@"
`$ErrorActionPreference='Stop';`$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.UTF8Encoding]::new(`$false);`$OutputEncoding=[Console]::OutputEncoding
`$env:USERPROFILE='$(Join-Path $fixture 'profile')';`$env:PATH='$(Join-Path $fixture 'path');'+`$env:PATH;$Prefix
try { $Command } catch { Write-Output ('FATAL '+`$_.Exception.Message) }
"@
    $output=Join-Path $OutDir ($Name+'.out')
    $errorLog=[IO.Path]::ChangeExtension($output,'.err')
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))) -Wait -RedirectStandardOutput $output -RedirectStandardError $errorLog|Out-Null
    return [IO.File]::ReadAllText($output)+[IO.File]::ReadAllText($errorLog)
}
function Get-ReleaseTask {@(Get-ScheduledTask -TaskName 'RooIndustriesOptimizationSuite.ProcessRules.*' -ErrorAction SilentlyContinue|Where-Object {$_.Description -like ('*| '+$policy)})}
function Get-ReleaseGovernors {@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'"|Where-Object {$_.ExecutablePath -eq $releaseHost})}
function ConvertFrom-Child([string]$Text){
    try {return $Text|ConvertFrom-Json} catch {return [pscustomobject]@{status='unreadable';error=[pscustomobject]@{message=$Text};errors=@([pscustomobject]@{message=$Text})}}
}
$owned=$true
try {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    Check ([Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) 'The routes run from an elevated caller, as setup and the scheduled tasks run them'
    $sourceRoot=[IO.Path]::GetFullPath($Source).TrimEnd('\')+'\'
    Check (-not ([IO.Path]::GetFullPath($fixture)+'\').StartsWith($sourceRoot,[StringComparison]::OrdinalIgnoreCase)) 'The installed layouts sit outside the source checkout' $fixture
    $standIn=Join-Path $fixture 'stand-in.exe'
    Add-Type -OutputAssembly $standIn -OutputType ConsoleApplication -TypeDefinition @'
public static class StandIn {
    public static int Main() {
        string self = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
        System.IO.File.WriteAllText(self + ".started", self);
        System.Console.WriteLine("{\"status\":\"failed\",\"error\":{\"message\":\"stand-in started\"}}");
        return 1;
    }
}
'@
    $others=@((Join-Path $fixture 'other\dotnet.exe'),(Join-Path $fixture 'profile\.dotnet\dotnet.exe'),(Join-Path $fixture 'path\dotnet.exe'),(Join-Path $fixture 'cwd\dotnet.exe'))
    foreach($other in $others){New-Item -ItemType Directory -Path (Split-Path $other -Parent) -Force|Out-Null;Copy-Item -LiteralPath $standIn -Destination $other}
    function New-Layout([string]$Name,[bool]$Installed,[bool]$Stamped=$Installed,[string]$Parent=$fixture){
        $root=Join-Path $Parent $Name
        if($Stamped){Copy-ReleaseScripts $Source $root}
        else {
            $scripts=Join-Path $root 'backend\scripts'
            New-Item -ItemType Directory -Path $scripts -Force|Out-Null
            foreach($name in @(Get-ReleaseScriptNames $Source)){Copy-Item -LiteralPath (Join-Path $Source ('backend\scripts\'+$name)) -Destination (Join-Path $scripts $name)}
        }
        Copy-Item -LiteralPath (Join-Path $Source 'backend\profiles') -Destination (Join-Path $root 'backend') -Recurse
        if(-not $Installed){
            $marker=Join-Path $root 'backend\native\Optimizer.Core'
            New-Item -ItemType Directory -Path $marker -Force|Out-Null
            Copy-Item -LiteralPath (Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj') -Destination $marker
        }
        $hostFolder=Join-Path $root 'backend\bin\optimizer'
        New-Item -ItemType Directory -Path $hostFolder -Force|Out-Null
        Copy-Item -LiteralPath $standIn -Destination (Join-Path $hostFolder 'Optimizer.Host.exe')
        foreach($name in @('Optimizer.Host.dll','Optimizer.Host.deps.json','Optimizer.Core.dll')+@(if($Installed){'hostfxr.dll','hostpolicy.dll','coreclr.dll','System.Private.CoreLib.dll'})){[IO.File]::WriteAllText((Join-Path $hostFolder $name),'stand-in')}
        [IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$(if($Installed){$selfContained}else{$frameworkDependent}))
        if($Installed){Write-Manifest $hostFolder}
        return $root
    }
    $routes=@(
        @{name='cleanup exclusions';script='Invoke-CleanupExclusions.ps1';arguments={param($Arm) "-Action Status"}},
        @{name='process policy worker';script='Invoke-ProcessPolicyWorker.ps1';arguments={param($Arm) "-Action Status -PolicyRoot '"+(Join-Path $fixture ('policy-'+$Arm))+"'"}},
        @{name='protected game session';script='Invoke-ProtectedGameSession.ps1';arguments={param($Arm) "-Action Status -SessionRoot '"+(Join-Path $fixture ('session-'+$Arm))+"'"}}
    )
    function Invoke-Arm([string]$Root,$Route,[string]$Arm){
        $hostFolder=Join-Path $Root 'backend\bin\optimizer'
        $bundled=Join-Path $hostFolder 'Optimizer.Host.exe'
        $manifest=Test-Path -LiteralPath (Join-Path $hostFolder 'release-files.sha256')
        foreach($file in @($bundled)+$others){Remove-Item -LiteralPath ($file+'.started') -Force -ErrorAction SilentlyContinue}
        if($Arm -eq 'missing'){
            Remove-Item -LiteralPath (Join-Path $hostFolder 'hostpolicy.dll') -Force -ErrorAction SilentlyContinue
        }
        if($Arm -eq 'config'){[IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$frameworkDependent)}
        if($Arm -eq 'core'){[IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Core.dll'),'another build')}
        try {
            $variable=if($Arm -eq 'variable'){"`$env:ROO_INDUSTRIES_DOTNET_EXE='"+$others[0]+"'"}else{"Remove-Item Env:\ROO_INDUSTRIES_DOTNET_EXE -ErrorAction SilentlyContinue"}
            if($Arm -eq 'bare'){$variable+=";Set-Location -LiteralPath '"+(Split-Path $others[3] -Parent)+"';[Environment]::CurrentDirectory=(Get-Location).ProviderPath"}
            $explicit=@{explicit=" -DotNetPath '"+$others[0]+"'";bare=" -DotNetPath 'dotnet.exe'"}[$Arm]
            $text=Invoke-Child ($Route.script+'-'+(Split-Path $Root -Leaf)+'-'+$Arm) ("& '"+(Join-Path $Root ('backend\scripts\'+$Route.script))+"' "+(& $Route.arguments $Arm)+$explicit) $variable
            return [pscustomobject]@{
                text=$text
                bundled=(Test-Path -LiteralPath ($bundled+'.started'))
                other=@($others|Where-Object {Test-Path -LiteralPath ($_+'.started')})
            }
        } finally {
            foreach($name in @('Optimizer.Core.dll')+@(if($manifest){'hostpolicy.dll'})){[IO.File]::WriteAllText((Join-Path $hostFolder $name),'stand-in')}
            [IO.File]::WriteAllText((Join-Path $hostFolder 'Optimizer.Host.runtimeconfig.json'),$(if($manifest){$selfContained}else{$frameworkDependent}))
            if($manifest){Write-Manifest $hostFolder}
        }
    }
    $installed=New-Layout 'installed' $true
    $development=New-Layout 'development' $false
    $unstamped=New-Layout 'unstamped' $true $false
    $userLayout=New-Layout 'user' $true $true $userRoot
    $userList=Join-Path $userLayout 'backend\bin\optimizer\release-files.sha256'
    $run=Invoke-Arm $userLayout $routes[1] 'explicit'
    Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match ('App folder is not protected: '+[regex]::Escape($userList))) 'A process policy worker installed under the user profile refuses its user-owned app folder by path and starts nothing' ('bundled='+$run.bundled+' other='+($run.other -join ',')+' '+$run.text)
    foreach($route in $routes){
        foreach($arm in @('variable','explicit','bare')){
            $run=Invoke-Arm $installed $route $arm
            Check ($run.bundled -and $run.other.Count -eq 0) ('Installed '+$route.name+' with the runtime override '+@{variable='variable';explicit='passed as DotNetPath';bare='passed as a bare name'}[$arm]+' starts only its bundled host') ('other='+($run.other -join ',')+' '+$run.text)
        }
        $run=Invoke-Arm $installed $route 'missing'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'hostpolicy\.dll is missing') ('Installed '+$route.name+' without hostpolicy.dll refuses, names the file and starts no other runtime') ('other='+($run.other -join ',')+' '+$run.text)
        $run=Invoke-Arm $installed $route 'config'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'Optimizer\.Host\.runtimeconfig\.json does not match') ('Installed '+$route.name+' whose runtime config changed to a shared-runtime one after the release file list was written refuses and names the config') ('other='+($run.other -join ',')+' '+$run.text)
        $run=Invoke-Arm $installed $route 'core'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'Optimizer\.Core\.dll does not match') ('Installed '+$route.name+' whose Optimizer.Core.dll differs from the release file list refuses, names the file and starts nothing') ('other='+($run.other -join ',')+' '+$run.text)
        $run=Invoke-Arm $unstamped $route 'explicit'
        Check (-not $run.bundled -and $run.other.Count -eq 0 -and $run.text -match 'BrandCompatibility\.Common\.ps1 does not match') ('An installed '+$route.name+' whose shared script lost its release mark refuses, names the script and takes no development override') ('bundled='+$run.bundled+' other='+($run.other -join ',')+' '+$run.text)
        foreach($arm in @('variable','explicit','missing','bare')){
            $run=Invoke-Arm $development $route $arm
            $expected=@{variable=$others[0];explicit=$others[0];missing=$others[1];bare=$others[2]}[$arm]
            $honored=if($route.script -eq 'Invoke-ProtectedGameSession.ps1' -and $arm -eq 'variable'){$run.bundled -and $run.other.Count -eq 0}else{-not $run.bundled -and $run.other.Count -eq 1 -and $run.other[0] -eq $expected}
            Check $honored ('Development '+$route.name+' keeps its '+@{variable='runtime override variable';explicit='explicit DotNetPath';missing='development .NET for a framework-dependent bundle';bare='bare runtime name, found on PATH and not in the working folder'}[$arm]) ('bundled='+$run.bundled+' other='+($run.other -join ',')+' '+$run.text)
        }
    }

    Copy-ReleaseScripts $Source $release
    Copy-Item -LiteralPath (Join-Path $Source 'backend\profiles') -Destination (Join-Path $release 'backend') -Recurse
    & $DotNetPath build (Join-Path $Source 'backend\native\Optimizer.Core\Optimizer.Core.csproj') -c Release -o $developmentCore|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Development Core build failed.'}
    & $DotNetPath publish (Join-Path $Source 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release -r win-x64 --self-contained true -p:RooIndustriesRelease=true -o $releaseFolder|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Release host publish failed.'}
    Write-Manifest $releaseFolder
    $userHost=Join-Path $userRoot 'host\backend\bin\optimizer'
    New-Item -ItemType Directory -Path (Split-Path $userHost -Parent) -Force|Out-Null
    Copy-Item -LiteralPath $releaseFolder -Destination (Split-Path $userHost -Parent) -Recurse
    $direct=ConvertFrom-Child (Invoke-Child 'user-host' ("'{}'|& '"+(Join-Path $userHost 'Optimizer.Host.exe')+"' policy-status '-'") $scrub)
    Check ($direct.status -eq 'failed' -and $direct.error.message -match ('App folder is not protected: '+[regex]::Escape((Join-Path $userHost 'release-files.sha256')))) 'A release host started from a copy under the user profile refuses its user-owned app folder by path' ($direct|ConvertTo-Json -Compress -Depth 6)
    $request="@{schemaVersion=1;repoRoot='"+$release+"';policyRoot='"+$policy+"';confirm=`$true"
    function Invoke-Host([string]$Name,[string]$Action){ConvertFrom-Child (Invoke-Child $Name ($request+"}|ConvertTo-Json -Compress|& '"+$releaseHost+"' "+$Action+" '-'") $scrub)}
    function Invoke-Worker([string]$Action){
        foreach($file in $others){Remove-Item -LiteralPath ($file+'.started') -Force -ErrorAction SilentlyContinue}
        ConvertFrom-Child (Invoke-Child ('release-worker-'+$Action) ("& '"+(Join-Path $release 'backend\scripts\Invoke-ProcessPolicyWorker.ps1')+"' -Action "+$Action+" -PolicyRoot '"+$policy+"' -DotNetPath '"+$others[0]+"' -ConfirmApply") ($scrub+";`$env:ROO_INDUSTRIES_DOTNET_EXE='"+$others[0]+"'"))
    }
    function Invoke-Action($Action,[string]$Name){
        $output=Join-Path $OutDir ($Name+'.out')
        $process=Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -ArgumentList $Action.Arguments.Substring($Action.Arguments.IndexOf('cmd.exe" ')+9) -WorkingDirectory $Action.WorkingDirectory -RedirectStandardOutput $output -RedirectStandardError ([IO.Path]::ChangeExtension($output,'.err')) -PassThru
        $null=$process.Handle
        if(-not $process.WaitForExit(30000)){Stop-Process -Id $process.Id -Force}
        [pscustomobject]@{exit=$process.ExitCode;text=[IO.File]::ReadAllText([IO.Path]::ChangeExtension($output,'.err'))}
    }
    function Move-Aside([string]$Name){Move-Item -LiteralPath (Join-Path $releaseFolder $Name) -Destination (Join-Path $fixture ('aside-'+$Name))}
    function Restore-Aside([string]$Name){if(Test-Path -LiteralPath (Join-Path $fixture ('aside-'+$Name))){Move-Item -LiteralPath (Join-Path $fixture ('aside-'+$Name)) -Destination (Join-Path $releaseFolder $Name) -Force}}
    $rule="`$rule=@{schemaVersion=1;ruleId=[Guid]::NewGuid().ToString('N');owner=(Get-RooIndustriesOperationOwner);name='Disposable launcher route';enabled=`$true;matchMode='path';executablePath='"+(Join-Path $fixture 'never started\absent.exe')+"';executableHash=`$null;controls=@{cpuPriority='AboveNormal'};cpuSelection=`$null}"
    $saved=ConvertFrom-Child (Invoke-Child 'release-rule-save' (". '"+(Join-Path $release 'backend\scripts\BrandCompatibility.Common.ps1')+"';. '"+(Join-Path $release 'backend\scripts\OperationState.Common.ps1')+"';"+$rule+";"+$request+";rule=`$rule}|ConvertTo-Json -Depth 32 -Compress|& '"+$releaseHost+"' rule-save '-'") $scrub)
    Check ($saved.status -eq 'completed') 'The installed host saves a disposable rule for a program that never runs' ($saved|ConvertTo-Json -Compress -Depth 6)

    Move-Aside 'hostpolicy.dll'
    try {$refused=Invoke-Worker 'Sync'} finally {Restore-Aside 'hostpolicy.dll'}
    $started=@($others|Where-Object {Test-Path -LiteralPath ($_+'.started')})
    Check ($refused.status -eq 'failed' -and (@($refused.errors|ForEach-Object {$_.message}) -join ' ') -match 'hostpolicy\.dll is missing' -and (Get-ReleaseTask).Count -eq 0 -and $started.Count -eq 0) 'Installed governor Sync without hostpolicy.dll refuses, names the file, registers no task and starts no other runtime' ('other='+($started -join ',')+' '+($refused|ConvertTo-Json -Compress -Depth 6))

    $list=Join-Path $releaseFolder 'release-files.sha256'
    $scripts=Join-Path $release 'backend\scripts'
    foreach($target in @(@($list,'release file list'),@($scripts,'scripts folder'))){
        & $icacls $target[0] '/grant' ($users+':(W)')|Out-Null
        if($LASTEXITCODE -ne 0){throw ('Could not grant Users write access to '+$target[0])}
        try {$refused=Invoke-Worker 'Sync'} finally {& $icacls $target[0] '/remove:g' $users|Out-Null}
        Check ($refused.status -eq 'failed' -and (@($refused.errors|ForEach-Object {$_.message}) -join ' ') -match ('App folder is not protected: '+[regex]::Escape($target[0])+' can be changed by ') -and (Get-ReleaseTask).Count -eq 0) ('Installed governor Sync refuses a '+$target[1]+' ordinary users can change, names it and registers no task') ($refused|ConvertTo-Json -Compress -Depth 6)
    }

    $synced=Invoke-Worker 'Sync'
    $task=@(Get-ReleaseTask)
    $requestFile=Join-Path $policy 'worker-request.json'
    $action=if($task.Count -eq 1){$task[0].Actions[0]}
    Check ($synced.status -eq 'completed' -and $synced.data.registered -and $synced.data.enabled -and $action -and $action.Arguments.EndsWith('call "'+(Join-Path $release 'backend\scripts\Start-RooIndustriesHelper.cmd')+'" " ?'+$releaseHost+'?policy-run?'+$requestFile+'"',[StringComparison]::Ordinal) -and $action.WorkingDirectory -eq $releaseFolder) 'Installed governor Sync with a runtime override registers the clean launcher with the bundled host and the protected request' ($(if($action){$action.Execute+' '+$action.Arguments})+' '+($synced|ConvertTo-Json -Compress -Depth 4))
    $governor=if($synced.data.worker.state.host.processId){Get-Process -Id $synced.data.worker.state.host.processId -ErrorAction SilentlyContinue}
    $started=@($others|Where-Object {Test-Path -LiteralPath ($_+'.started')})
    Check ($synced.data.worker.hostRunning -eq $true -and $governor -and $governor.Path -eq $releaseHost -and $started.Count -eq 0) 'The scheduled task Sync starts runs the bundled host as the governor, and no other runtime starts' ('governor='+$(if($governor){$governor.Path})+' other='+($started -join ','))

    if($task.Count -eq 1){
        Invoke-Host 'release-stop' 'policy-stop'|Out-Null
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do {Start-Sleep -Milliseconds 500;$status=Invoke-Host 'release-status' 'policy-status'}while($status.data.hostRunning -ne $false -and $clock.Elapsed.TotalSeconds -lt 30)
        Move-Aside 'Optimizer.Core.dll'
        try {
            Copy-Item -LiteralPath (Join-Path $developmentCore 'Optimizer.Core.dll') -Destination $releaseFolder
            $before=[DateTime]::Now.AddSeconds(-1)
            Start-ScheduledTask -TaskName $task[0].TaskName
            $clock=[Diagnostics.Stopwatch]::StartNew()
            do {Start-Sleep -Milliseconds 500;$info=Get-ScheduledTaskInfo -TaskName $task[0].TaskName;$state=[string](Get-ScheduledTask -TaskName $task[0].TaskName).State}while(($state -eq 'Running' -or $info.LastRunTime -lt $before) -and $clock.Elapsed.TotalSeconds -lt 30)
            $running=Get-ReleaseGovernors
            Check ($status.data.hostRunning -eq $false -and $state -ne 'Running' -and $info.LastRunTime -ge $before -and $info.LastTaskResult -eq 86 -and $running.Count -eq 0) 'A scheduled run of the registered action with a development Core in the installed folder ends with the launcher refusal before any runtime starts' ('state='+$state+' result='+$info.LastTaskResult+' running='+$running.Count)
            $direct=Invoke-Action $task[0].Actions[0] 'release-action-core'
            Check ($direct.exit -eq 86 -and $direct.text -match 'Optimizer\.Core\.dll does not match' -and (Get-ReleaseGovernors).Count -eq 0) 'The registered action refuses the changed Optimizer.Core.dll by name before it starts the host' ('exit='+$direct.exit+' '+$direct.text)
        } finally {Remove-Item -LiteralPath (Join-Path $releaseFolder 'Optimizer.Core.dll') -Force -ErrorAction SilentlyContinue;Restore-Aside 'Optimizer.Core.dll'}
        $kept=[IO.File]::ReadAllLines($list)
        try {
            [IO.File]::WriteAllLines($list,[string[]]@($kept|Where-Object {$_ -notlike '* hostpolicy.dll'}))
            $short=Invoke-Action $task[0].Actions[0] 'release-action-short-list'
            Remove-Item -LiteralPath $list
            $absent=Invoke-Action $task[0].Actions[0] 'release-action-no-list'
        } finally {[IO.File]::WriteAllLines($list,$kept)}
        Check ($short.exit -eq 86 -and $short.text -match 'release-files\.sha256' -and $absent.exit -eq 86 -and $absent.text -match 'release-files\.sha256' -and (Get-ReleaseGovernors).Count -eq 0) 'The registered action refuses a release file list that is missing or lacks a file, and starts nothing' ('short='+$short.exit+' '+$short.text+' absent='+$absent.exit+' '+$absent.text)
    }

    Move-Aside 'Optimizer.Host.runtimeconfig.json'
    try {$direct=Invoke-Host 'release-start-check' 'policy-status'} finally {Restore-Aside 'Optimizer.Host.runtimeconfig.json'}
    Check ($direct.status -eq 'failed' -and $direct.error.message -match 'Optimizer\.Host\.runtimeconfig\.json is missing') 'The installed host started without its runtime config refuses at its own start check and names the file' ($direct|ConvertTo-Json -Compress -Depth 6)

    $removed=Invoke-Worker 'Remove'
    Check ($removed.status -eq 'completed' -and (Get-ReleaseTask).Count -eq 0 -and (Get-ReleaseGovernors).Count -eq 0) 'Installed governor Remove stops the bundled governor and unregisters its task' ($removed|ConvertTo-Json -Compress -Depth 4)
} catch {
    Check $false 'The launcher routes ran to the end' ($_|Out-String)
} finally {
    if($owned){
        foreach($task in @(Get-ReleaseTask)){Stop-ScheduledTask -TaskName $task.TaskName -ErrorAction SilentlyContinue;Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false}
        foreach($process in @(Get-ReleaseGovernors)){Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue}
        if(Test-Path -LiteralPath $developmentCore){Remove-Item -LiteralPath $developmentCore -Recurse -Force}
        if(Test-Path -LiteralPath $userRoot){Remove-Item -LiteralPath $userRoot -Recurse -Force}
        $markers=Get-Item -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots' -ErrorAction SilentlyContinue
        if($markers){foreach($name in @($markers.GetValueNames()|Where-Object {$_ -like ('*\'+(Split-Path $fixture -Leaf).ToUpperInvariant()+'\*')})){Remove-ItemProperty -LiteralPath $markers.PSPath -Name $name}}
        Remove-RooIndustriesProtectedFixtureRoot $fixture
    }
    $passed=@($checks|Where-Object {-not $_.passed}).Count -eq 0
    [pscustomobject]@{passed=$passed;checks=$checks.ToArray();source=$Source}|ConvertTo-Json -Depth 8|Set-Content -LiteralPath (Join-Path $OutDir 'result.json') -Encoding UTF8
}
'RESULT '+(Join-Path $OutDir 'result.json')
exit [int](-not $passed)
