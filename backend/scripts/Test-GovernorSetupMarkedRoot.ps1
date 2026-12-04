param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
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
$clm='$ExecutionContext.SessionState.LanguageMode=''ConstrainedLanguage''; '
function Invoke-Setup([string]$Name,[string]$Script,[string]$Action,[string]$Prefix=''){
    $log=Join-Path $app ($Name+'.log')
    $command=$Prefix+"try { & '"+$Script+"' -Action "+$Action+" -AppRoot '"+$app+"' -StatePath '"+$state+"' -LogPath '"+$log+"'; exit `$LASTEXITCODE } catch { `$_ | Out-String | Write-Error; exit 99 }"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $process=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded) -WindowStyle Hidden -PassThru
    if(-not $process.WaitForExit(300000)){
        $stopped=Stop-RooIndustriesProcess $process
        return [pscustomobject]@{exit=-1;log=('setup did not finish within 5 minutes '+$stopped)}
    }
    $text=if(Test-Path -LiteralPath $log){(Get-Content -LiteralPath $log) -join ' / '}else{''}
    return [pscustomobject]@{exit=$process.ExitCode;log=$text}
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
        @{name='constrained';script=(Join-Path $PSScriptRoot 'Invoke-GovernorSetup.ps1');prefix=$clm;label='Constrained Language Mode'}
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
    }
    $acl=(Get-Item -LiteralPath $policy).GetAccessControl()
    Rename-Item -LiteralPath $policy -NewName (Split-Path $away -Leaf)
    [IO.Directory]::CreateDirectory((Join-Path $policy 'rules'))|Out-Null
    (Get-Item -LiteralPath $policy).SetAccessControl($acl)
    [IO.File]::WriteAllText((Join-Path $policy 'rules\rule.json'),'{}')
    $replaced=Invoke-Setup 'replaced-suspend' $alone 'Suspend'
    $untouched=[string](Get-ScheduledTask -TaskName $task).State -ne 'Disabled'
    $message='Setup does not treat a replaced rules folder as protected, even with the same permissions: '
    Check ($replaced.exit -eq 0 -and $untouched -and $replaced.log -match 'Ignoring a task') ($message+$replaced.log)
} finally {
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
