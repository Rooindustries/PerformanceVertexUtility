param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[string]$OlderHost='')
$ErrorActionPreference='Stop'
$script:Failed=0
function Check([bool]$Passed,[string]$Message){if($Passed){Write-Output ('PASS '+$Message)}else{$script:Failed++;Write-Output ('FAIL '+$Message)}}
if(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){Write-Output 'SKIP Governor setup needs administrator rights to suspend its own scratch task';return}
$others=@(Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*' -ErrorAction SilentlyContinue)
if($others.Count -gt 0){Write-Output ('SKIP This PC has '+$others.Count+' real governor tasks, which setup would suspend');return}
$watchdog='RooIndustriesOptimizationSuite.GovernorSetupWatchdog'
$watchdogGate=[Threading.Mutex]::new($false,'Global\RooIndustriesGovernorSetupWatchdogFixture');$gateHeld=$false;try{$gateHeld=$watchdogGate.WaitOne(0)}catch [Threading.AbandonedMutexException]{$gateHeld=$true}
if(-not $gateHeld){Write-Output 'SKIP Another validation run is using the setup recovery task';return}
if(Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue){Write-Output 'SKIP This PC has a pending setup recovery task, which setup would replace';return}
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$id=[Guid]::NewGuid().ToString('N').Substring(0,19).ToUpperInvariant()
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$app=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-marked-'+$id)
$parent=Join-Path $env:ProgramData ('roo-industries-setup-marked-'+$id)
$policy=Join-Path $parent 'process-rules'
$away=Join-Path $parent 'process-rules-away'
$task='RooIndustriesOptimizationSuite.ProcessRules.'+$id+'A'
$appMarkers='SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots'
$marker=Get-RooIndustriesDataRootMarkerName $policy
$alone=Join-Path $app 'setup-alone\Invoke-GovernorSetup.ps1'
$state=Join-Path $app 'setup\governor-suspended.json'
$hostExe=Join-Path $app 'backend\bin\optimizer\Optimizer.Host.exe'
$fullSetup=Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1'
$fakeHost=@'
using System;
using System.IO;
using System.Threading;
public static class FakeHost {
    public static int Main(string[] args) {
        var mode = File.ReadAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "fake-mode.txt")).Trim();
        Console.In.ReadToEnd();
        if (mode == "json") { Console.WriteLine("not json"); return 0; }
        if (mode == "crash") { Console.Write("{\"schemaVersion\":1,\"status\":"); return unchecked((int)0xE0434352); }
        var completed = "{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"trusted\":";
        if (mode == "fields") { Console.WriteLine(completed + "\"yes\"}}"); return 0; }
        if (mode == "after") { Console.WriteLine(completed + "true}}"); return 1; }
        var rest = ",\"status\":\"completed\",\"data\":{\"trusted\":true}}";
        if (mode == "version-text") { Console.WriteLine("{\"schemaVersion\":\"1\"" + rest); return 0; }
        if (mode == "version-flag") { Console.WriteLine("{\"schemaVersion\":true" + rest); return 0; }
        if (mode == "version-twice") { Console.WriteLine("{\"schemaVersion\":\"1\",\"schemaVersion\":1" + rest); return 0; }
        var listed = completed.Replace("{\"trusted", "[{\"trusted") + "true}]}";
        if (mode == "data-list") { Console.WriteLine(listed); return 0; }
        if (mode == "answer-list") { Console.WriteLine("[" + completed + "true}}]"); return 0; }
        if (mode == "older") {
            Console.Write("{\"schemaVersion\":1,\"status\":\"failed\",");
            Console.WriteLine("\"error\":{\"message\":\"Unknown optimizer action.\"}}");
            return 1;
        }
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
'@
$fakeWorker=@'
param([string]$Action,[string]$PolicyRoot,[string]$HostDirectory,[switch]$ConfirmApply)
if($Action -ne 'Sync'){throw 'unexpected worker action'}
$version=(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'worker-version.txt') -Raw).Trim()
if($version -eq '1'){Enable-ScheduledTask -TaskName 'TASK'|Out-Null}
'{"schemaVersion":'+$version+',"status":"completed","data":{"registered":true,"enabled":true,"paused":false}}'
'@
$clm='$ExecutionContext.SessionState.LanguageMode=''ConstrainedLanguage''; '
function Invoke-Setup([string]$Name,[string]$Script,[string]$Action,[string]$Prefix='',[string]$Extra=''){
    $log=Join-Path $app ($Name+'.log')
    $command=$Prefix+"try { & '"+$Script+"' -Action "+$Action+" -AppRoot '"+$app+"' -StatePath '"+$state+"'"
    $command+=" -LogPath '"+$log+"'"+$Extra
    $command+="; exit `$LASTEXITCODE } catch { `$_ | Out-String | Write-Error; exit 99 }"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $process=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded) -WindowStyle Hidden -PassThru
    if(-not $process.WaitForExit(300000)){
        $stopped=Stop-RooIndustriesProcess $process
        return [pscustomobject]@{exit=-1;log=('setup did not finish within 5 minutes '+$stopped)}
    }
    $text=if(Test-Path -LiteralPath $log){(Get-Content -LiteralPath $log) -join ' / '}else{''}
    return [pscustomobject]@{exit=$process.ExitCode;log=$text}
}
function Get-HostProcess {
    $all=@(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'")
    return @($all|Where-Object {$_.ExecutablePath -ieq $hostExe})
}
function Test-Refused([string]$Name,[string]$Script,[string]$Label,[string]$Prefix='',[string]$Extra=''){
    $run=Invoke-Setup $Name $Script 'Suspend' $Prefix $Extra
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $left=(Get-HostProcess).Count
    $refused=$run.exit -notin 0,-1 -and $run.log -match 'could not say whether a governor rules folder is protected'
    Check ($refused -and $untouched -and -not $recovery -and $left -eq 0) ($Label+': '+$run.log)
}
function Get-Identity {
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($appMarkers)
    try {return $key.GetValue($marker+'|identity')} finally {$key.Dispose()}
}
function Remove-Identity {
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($appMarkers,$true)
    try {$key.DeleteValue($marker+'|identity',$false)} finally {$key.Dispose()}
}
try {
    $hostDirectory=Join-Path $app 'backend\bin\optimizer'
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -o $hostDirectory|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed'}
    $incomingDirectory=Join-Path $app 'incoming\backend\bin\optimizer'
    [IO.Directory]::CreateDirectory((Split-Path $incomingDirectory -Parent))|Out-Null
    Copy-Item -LiteralPath $hostDirectory -Destination $incomingDirectory -Recurse
    [IO.Directory]::CreateDirectory((Join-Path $app 'backend\profiles'))|Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination (Join-Path $app 'backend\profiles')
    [IO.Directory]::CreateDirectory((Split-Path $alone -Parent))|Out-Null
    [IO.Directory]::CreateDirectory((Split-Path $state -Parent))|Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1') -Destination $alone
    $launcher=Join-Path $app 'backend\scripts\Start-RooIndustriesHelper.cmd'
    [IO.Directory]::CreateDirectory((Split-Path $launcher -Parent))|Out-Null
    [IO.File]::WriteAllText($launcher,"@echo off`r`nexit /b 0`r`n")
    Protect-RooIndustriesFixtureFolder $policy $appMarkers ([DateTime]::UtcNow.AddMinutes(-1))
    [IO.Directory]::CreateDirectory((Join-Path $policy 'rules'))|Out-Null
    [IO.File]::WriteAllText((Join-Path $policy 'rules\rule.json'),'{}')
    $scriptsRoot=$script:RooIndustriesScriptsRoot
    $script:RooIndustriesScriptsRoot=Split-Path $launcher -Parent
    $request=@('policy-run',(Join-Path $policy 'worker-request.json'))
    try {$action=New-RooIndustriesElevatedTaskAction (Join-Path $hostDirectory 'Optimizer.Host.exe') $request $hostDirectory}
    finally {$script:RooIndustriesScriptsRoot=$scriptsRoot}
    $definition=@{
        Action=$action
        Trigger=(New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddYears(2)))
        Principal=(New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest)
        Description=('Roo Industries process rules | '+$sid+' | '+$policy)
    }
    Register-ScheduledTask -TaskName $task @definition|Out-Null
    $runs=@(
        @{name='scheduler';script=$alone;prefix='';label='Task Scheduler only'},
        @{name='constrained';script=$fullSetup;prefix=$clm;label='Constrained Language Mode'}
    )
    foreach($run in $runs){
        Remove-Identity
        $suspended=Invoke-Setup ($run.name+'-suspend') $run.script 'Suspend' $run.prefix
        $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
        $message='In '+$run.label+', setup recognizes the governor of a protected rules folder outside the local folder'
        Check ($suspended.exit -eq 0 -and $disabled) ($message+', from a marker older than its identity: '+$suspended.log)
        Check ((Get-Identity) -is [string]) ('In '+$run.label+', the app''s check records that folder''s identity, as the app does at start')
        $resumed=Invoke-Setup ($run.name+'-resume') $run.script 'Resume' $run.prefix
        $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
        $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
        Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ('In '+$run.label+', setup turns the same governor back on: '+$resumed.log)
        $worker=Join-Path $app 'backend\scripts\Invoke-ProcessPolicyWorker.ps1'
        [IO.File]::WriteAllText($worker,$fakeWorker.Replace('TASK',$task))
        $versions=[ordered]@{text='"1"';'a yes or no'='true';number='1'}
        foreach($version in $versions.Keys){
            [IO.File]::WriteAllText((Join-Path $app 'backend\scripts\worker-version.txt'),$versions[$version])
            $name=$run.name+'-sync-'+$version.Replace(' ','-')
            Invoke-Setup ($name+'-suspend') $run.script 'Suspend' $run.prefix|Out-Null
            $synced=Invoke-Setup ($name+'-resume') $run.script 'Resume' $run.prefix
            $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
            $message='In '+$run.label+', setup '
            if($version -eq 'number'){
                $accepted=$synced.exit -eq 0 -and $synced.log -match 'Governor synced'
                Check ($accepted -and $enabled) ($message+'accepts the governor worker''s reply: '+$synced.log)
            } else {
                $refused=$synced.exit -eq 2 -and $synced.log -match 'Sync failed: invalid response'
                $message+='refuses a governor worker reply with its version as '+$version+': '
                Check ($refused -and $enabled) ($message+$synced.log)
            }
        }
        Remove-Item -LiteralPath $worker
    }
    $incoming=" -VerdictHost '"+(Join-Path $incomingDirectory 'Optimizer.Host.exe')+"'"
    $catalog=Join-Path $app 'backend\profiles\protected-processes.json'
    Remove-Item -LiteralPath $catalog
    $suspended=Invoke-Setup 'repair-suspend' $fullSetup 'Suspend' $clm $incoming
    $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
    $message='A repair over an install that lost its protected process list still suspends the governor: '
    Check ($suspended.exit -eq 0 -and $disabled) ($message+$suspended.log)
    $resumed=Invoke-Setup 'repair-resume' $fullSetup 'Resume' $clm $incoming
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $message='After that repair, setup turns the governor back on: '
    Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ($message+$resumed.log)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $catalog
    $acl=(Get-Item -LiteralPath $policy).GetAccessControl()
    Rename-Item -LiteralPath $policy -NewName (Split-Path $away -Leaf)
    [IO.Directory]::CreateDirectory((Join-Path $policy 'rules'))|Out-Null
    (Get-Item -LiteralPath $policy).SetAccessControl($acl)
    [IO.File]::WriteAllText((Join-Path $policy 'rules\rule.json'),'{}')
    $replaced=Invoke-Setup 'replaced-suspend' $alone 'Suspend'
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $message='Setup does not treat a replaced rules folder as protected, even with the same permissions: '
    Check ($replaced.exit -eq 0 -and $untouched -and $replaced.log -match 'Ignoring a task') ($message+$replaced.log)
    $fake=Join-Path $app 'fake-host.exe'
    Add-Type -TypeDefinition $fakeHost -OutputAssembly $fake -OutputType ConsoleApplication
    Rename-Item -LiteralPath $hostExe -NewName 'Optimizer.Host.real'
    $failures=[ordered]@{
        absent='is missing'
        json='answers with something that is not JSON'
        crash='crashes partway through its answer'
        hang='never answers'
        fields='answers without a yes or no'
        after='answers and then fails'
        'version-text'='answers with its version as text'
        'version-flag'='answers with its version as a yes or no'
        'version-twice'='answers with its version twice'
        'data-list'='answers with a list where its answer belongs'
        'answer-list'='answers with a list instead of an answer'
        older='is an older version that cannot check the folder'
    }
    foreach($mode in $failures.Keys){
        if($mode -ne 'absent'){
            Copy-Item -LiteralPath $fake -Destination $hostExe -Force
            [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),$mode)
        }
        $label='When the app''s helper '+$failures[$mode]+', setup changes no governor task and stops'
        Test-Refused ('host-'+$mode) $alone $label
    }
    Remove-Item -LiteralPath $policy -Recurse -Force
    Rename-Item -LiteralPath $away -NewName (Split-Path $policy -Leaf)
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'version-twice')
    $suspended=Invoke-Setup 'twice-suspend' $fullSetup 'Suspend' $clm $incoming
    $resumed=Invoke-Setup 'twice-resume' $fullSetup 'Resume' $clm $incoming
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $refused=$suspended.log -match 'policy-status failed' -and $resumed.log -match 'Timer startup refresh failed'
    $message='In Constrained Language Mode, setup refuses the installed helper''s answer with its version twice: '
    Check ($refused -and $resumed.exit -eq 0 -and $enabled) ($message+$suspended.log+' / '+$resumed.log)
    [IO.File]::WriteAllText((Join-Path $hostDirectory 'fake-mode.txt'),'older')
    if($OlderHost){
        Remove-Item -LiteralPath $hostDirectory -Recurse -Force
        Copy-Item -LiteralPath $OlderHost -Destination $hostDirectory -Recurse
    }
    $label='In Constrained Language Mode, over an older helper and with no new one, setup stops before skipping a governor'
    Test-Refused 'upgrade-alone' $fullSetup $label $clm
    $suspended=Invoke-Setup 'upgrade-suspend' $fullSetup 'Suspend' $clm $incoming
    $disabled=[string](Get-ScheduledTask -TaskName $task).State -eq 'Disabled'
    $message='In Constrained Language Mode, an upgrade over an older helper asks the new one and suspends the governor: '
    Check ($suspended.exit -eq 0 -and $disabled) ($message+$suspended.log)
    $resumed=Invoke-Setup 'upgrade-resume' $fullSetup 'Resume' $clm $incoming
    $enabled=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
    $message='After that upgrade, setup turns the governor back on: '
    Check ($resumed.exit -eq 0 -and $enabled -and -not $recovery) ($message+$resumed.log)
} finally {
    Get-HostProcess|Invoke-CimMethod -MethodName Terminate|Out-Null
    Unregister-ScheduledTask -TaskName $watchdog -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($appMarkers,$true)
    if($key){foreach($suffix in '','|protected-at','|identity'){$key.DeleteValue($marker+$suffix,$false)};$key.Dispose()}
    foreach($path in @($parent,$app)){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Recurse -Force}}
}
$left=@(Get-ScheduledTask -TaskName ('*'+$id+'*') -ErrorAction SilentlyContinue).Count
$recovery=Get-ScheduledTask -TaskName $watchdog -ErrorAction SilentlyContinue
$folders=(Test-Path -LiteralPath $parent) -or (Test-Path -LiteralPath $app)
Check (-not $folders -and $left -eq 0 -and $null -eq $recovery) 'The scenario removes its tasks, setup recovery, folders and marker values'
$watchdogGate.ReleaseMutex()
if($script:Failed -gt 0){throw ($script:Failed.ToString()+' governor setup checks failed')}
