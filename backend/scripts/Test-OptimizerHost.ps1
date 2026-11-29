param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[switch]$SharedQueuePaths,[ValidateSet('','RequestFiles')][string]$Scenario='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'OperationState.Common.ps1')
if(-not $DotNetPath){$DotNetPath=(Get-Command dotnet.exe -ErrorAction Stop).Source}
$env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$caseId=[Guid]::NewGuid().ToString('N')
$root=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-contract-'+$caseId)
$hostDirectory=Join-Path $root 'host'
$operations=Join-Path $root 'operations'
$registrationRoot='Software\RooIndustriesHostUninstallFixture-'+$caseId
$dataRoot='Software\RooIndustriesHostFixture-'+$caseId
$fixturePrefix=$registrationRoot+'\RooIndustriesHostFixture-'+$caseId+'-'
$apps=@();$reviews=@();$current=@()
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
$dataFolder=Join-Path $root 'data'
$exclusionPath=Join-Path $dataFolder 'cleanup-exclusions.json'
$hive=[Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser,[Microsoft.Win32.RegistryView]::Registry64)
function Assert([bool]$Condition,[string]$Message){if(-not $Condition){throw $Message};Write-Output ('PASS '+$Message)}
function Get-HostHooks([string]$Directory){
    $bytes=[IO.File]::ReadAllBytes((Join-Path $Directory 'Optimizer.Core.dll'))
    $text=[Text.Encoding]::Unicode.GetString($bytes)+[Text.Encoding]::Unicode.GetString($bytes,1,$bytes.Length-1)
    return @(@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT')|Where-Object {$text.Contains($_)})
}
if($Scenario -eq 'RequestFiles'){
    $caseRoot=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-host-request-files-'+[Guid]::NewGuid().ToString('N'))
    $stdinOnly='Requests must be passed on standard input.'
    $netNames=@(Get-ChildItem Env:|Where-Object {$_.Name -match '^(DOTNET_|COMPlus_|CORECLR_|COR_|COREHOST_)'}|ForEach-Object {[pscustomobject]@{name=$_.Name;value=$_.Value}})
    foreach($item in $netNames){Remove-Item -LiteralPath ('Env:\'+$item.name)}
    function Invoke-HostRaw([string]$Dll,[string]$HostAction,[string]$Argument,[string]$Body){
        $ErrorActionPreference='Continue'
        $output=@(if($Argument -eq '-'){$Body|& $DotNetPath $Dll $HostAction '-' 2>&1}else{& $DotNetPath $Dll $HostAction $Argument 2>&1})
        $code=$LASTEXITCODE
        $text=@($output|Where-Object {$_ -isnot [Management.Automation.ErrorRecord]}) -join "`n"
        $diagnostics=@($output|Where-Object {$_ -is [Management.Automation.ErrorRecord]}|ForEach-Object {[string]$_}) -join "`n"
        $parsed=$null
        try {$parsed=$text|ConvertFrom-Json}catch{}
        return [pscustomobject]@{exit=$code;status=$parsed.status;message=$parsed.error.message;text=$text;stderr=$diagnostics}
    }
    try {
        [IO.Directory]::CreateDirectory($caseRoot)|Out-Null
        $releaseHost=Join-Path $caseRoot 'release-host'
        & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -p:RooIndustriesRelease=true -o $releaseHost|Out-Null
        if($LASTEXITCODE -ne 0){throw 'Release optimizer host publish failed.'}
        $dll=Join-Path $releaseHost 'Optimizer.Host.dll'
        $applyActions=@('tweak-apply','tweak-restore','tweak-recover','process-apply','process-restore','cleanup-apply','cleanup-restore','cleanup-batch-apply','cleanup-batch-restore','cleanup-exclusions-save','rule-save','policy-stop','tweak-preview','tweak-catalog')
        $bareRepo=Join-Path $caseRoot 'bare-repo'
        [IO.Directory]::CreateDirectory((Join-Path $bareRepo 'backend\profiles'))|Out-Null
        $profiles=Join-Path $repoRoot 'backend\profiles\protected-processes.json'
        Copy-Item -LiteralPath $profiles -Destination (Join-Path $bareRepo 'backend\profiles')
        $bareFixture=Join-Path $caseRoot 'tweak-fixture.json'
        foreach($name in $applyActions){
            $body=@{schemaVersion=1;repoRoot=$bareRepo;confirm=$true;fixturePath=$bareFixture}|ConvertTo-Json -Compress
            $file=Join-Path $caseRoot ($name+'.json')
            [IO.File]::WriteAllText($file,$body)
            $viaFile=Invoke-HostRaw $dll $name $file ''
            Assert ($viaFile.exit -ne 0 -and $viaFile.status -eq 'failed' -and $viaFile.message -ceq $stdinOnly) ('A release helper refuses a request file for '+$name)
            $viaInput=Invoke-HostRaw $dll $name '-' $body
            Assert ($viaInput.message -cne $stdinOnly) ('A release helper still reads the same request from standard input for '+$name)
        }
        $echoRoot=Join-Path $caseRoot 'echo-root'
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\scripts'))|Out-Null
        [IO.Directory]::CreateDirectory((Join-Path $echoRoot 'backend\bin\optimizer'))|Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-WindowsTweakRequest.ps1') -Destination (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1')
        [IO.File]::WriteAllText((Join-Path $echoRoot 'backend\bin\optimizer\Optimizer.Host.dll'),'fixture')
        [IO.File]::WriteAllText((Join-Path $echoRoot 'echo.cmd'),"@echo off`r`nmore > `"%~dp0stdin.txt`"`r`nexit /b 0`r`n")
        $echoBody='{"schemaVersion":1,"profileId":"echo","selections":[{"settingId":"a","optionId":"b"}]}'
        $echoFile=Join-Path $caseRoot 'echo-request.json'
        [IO.File]::WriteAllText($echoFile,$echoBody)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $echoRoot 'backend\scripts\Invoke-WindowsTweakRequest.ps1') -Action Preview -RequestPath $echoFile -DotNetPath (Join-Path $echoRoot 'echo.cmd')|Out-Null
        $echoed=if(Test-Path -LiteralPath (Join-Path $echoRoot 'stdin.txt')){([IO.File]::ReadAllText((Join-Path $echoRoot 'stdin.txt'))).Trim()}else{''}
        Assert ($echoed -ceq $echoBody) 'The tweak request script hands the Host the request text on standard input, not its bytes as numbers'
        $policyRoot=Join-Path $caseRoot 'policy'
        $policyFile=Join-Path $caseRoot 'worker-request.json'
        [IO.File]::WriteAllText($policyFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;policyRoot=$policyRoot}|ConvertTo-Json -Compress))
        $policy=Invoke-HostRaw $dll 'policy-run' $policyFile ''
        Assert ($policy.exit -ne 0 -and $policy.message -clike '*protected rules folder*') 'A release helper still reads the scheduled governor request but only from its protected rules folder'
        $watchFile=Join-Path $caseRoot 'watch-request.json'
        [IO.File]::WriteAllText($watchFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;sessionRoot=$caseRoot;operationId='fixture'}|ConvertTo-Json -Compress))
        $watch=Invoke-HostRaw $dll 'protected-session-watch' $watchFile ''
        Assert ($watch.exit -ne 0 -and $watch.message -cne $stdinOnly) 'A release helper still reads a session request file but refuses it outside the protected recovery folder'
        $runFile=Join-Path $caseRoot 'run-request.json'
        [IO.File]::WriteAllText($runFile,(@{schemaVersion=1;repoRoot=$repoRoot;confirm=$true;sessionRoot=$caseRoot}|ConvertTo-Json -Compress))
        $run=Invoke-HostRaw $dll 'protected-session-run' $runFile ''
        Assert ($run.exit -ne 0 -and $run.message -cne $stdinOnly) 'A release helper still reads a session run file but refuses it outside the protected recovery folder'
        $statusBody=(@{schemaVersion=1;repoRoot=$repoRoot}|ConvertTo-Json -Compress)
        foreach($set in @(@{name='DOTNET_NOLOGO';value='1'},@{name='COMPlus_ROO_INDUSTRIES_UNKNOWN_KNOB';value='1'},@{name='dotnet_gcserver';value='1'},@{name='COREHOST_TRACE';value='1'},@{name='COR_ENABLE_PROFILING';value='1'},@{name='CORECLR_ENABLE_PROFILING';value='1'})){
            [Environment]::SetEnvironmentVariable($set.name,$set.value,'Process')
            try {$refused=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable($set.name,$null,'Process')}
            Assert ($refused.exit -ne 0 -and $refused.message -like ('*will not run with these .NET settings in its environment: '+$set.name+'.*')) ('A release helper refuses '+$set.name+' even though no list names it')
            if($set.name -ceq 'COREHOST_TRACE'){Assert ($refused.stderr -match 'Tracing enabled @') 'The trace refusal captures native host diagnostics without emitting PowerShell errors';Write-Output ('Captured COREHOST_TRACE stderr lines: '+@($refused.stderr -split "`n").Count)}
        }
        [Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics','0','Process')
        try {$pinned=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics',$null,'Process')}
        Assert ($pinned.message -notlike '*will not run with these*') 'A release helper accepts the diagnostics switch the launcher sets to 0'
        [Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics','1','Process')
        try {$onValue=Invoke-HostRaw $dll 'policy-status' '-' $statusBody} finally {[Environment]::SetEnvironmentVariable('DOTNET_EnableDiagnostics',$null,'Process')}
        Assert ($onValue.exit -ne 0 -and $onValue.message -like '*DOTNET_EnableDiagnostics*') 'A release helper refuses the diagnostics switch when it holds anything but 0'
        $hooks=@(Get-HostHooks $releaseHost)
        Assert ($hooks.Count -eq 0) 'A helper built without test hooks has no test data folder or registry key setting'
    } finally {
        foreach($item in $netNames){[Environment]::SetEnvironmentVariable($item.name,$item.value,'Process')}
        if(Test-Path -LiteralPath $caseRoot){Remove-Item -LiteralPath $caseRoot -Recurse -Force}
    }
    Assert (-not(Test-Path -LiteralPath $caseRoot)) 'The request file scenario removes its folder'
    return
}
function Core([string]$CoreAction,[object]$Fields){
    $request=@{schemaVersion=1;repoRoot=$probeRepo}
    foreach($key in $Fields.Keys){$request[$key]=$Fields[$key]}
    $path=Join-Path $root ('request-'+[Guid]::NewGuid().ToString('N')+'.json')
    Write-RooIndustriesOperationJson $request $path
    $text=@(& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') $CoreAction $path) -join "`n"
    $exitCode=$LASTEXITCODE
    $result=$text|ConvertFrom-Json
    if($exitCode -ne 0 -or $result.status -ne 'completed'){throw ($CoreAction+' failed (exit '+$exitCode+'): '+$result.error.message)}
    return $result.data
}
function Get-HelperEnvironment {
    $null=Core 'cleanup-authority' @{queueJournalPath=$queue;appId=$apps[0].appId}
    return @([IO.File]::ReadAllLines($helperLog))[-1]
}
function Invoke-Viewed([string]$CoreAction,[object]$Fields){
    $before=@(if(Test-Path -LiteralPath $viewLog){[IO.File]::ReadAllLines($viewLog)}).Count
    $failure=$null;$data=$null
    try {$data=Core $CoreAction $Fields} catch {$failure=$_.Exception.Message}
    $lines=@(if(Test-Path -LiteralPath $viewLog){[IO.File]::ReadAllLines($viewLog)|Select-Object -Skip $before})
    $views=@($lines|ForEach-Object {$app,$view=$_ -split ' ',2;[pscustomobject]@{app=$app;view=$view}})
    return @{data=$data;failure=$failure;views=$views}
}
function Get-Review($App){
    while($true){
        $name=$App.label+'-'+[Guid]::NewGuid().ToString('N')
        $reviewPath=Join-Path $root ($name+'-review.json')
        $fields=@{queueJournalPath=$queue;appId=$App.appId;itemIds=$App.itemIds;outputPath=$reviewPath}
        $fields+=@{ownershipReviewed=$true;acceptKeyRecreation=$true}
        $call=Invoke-Viewed 'cleanup-preview' $fields
        $seen=@($call.views|Where-Object {$_.app -eq $App.appId}|ForEach-Object {$_.view}|Select-Object -Unique)
        if($call.failure -like '*Installed app ownership changed after review*'){
            $message='The review of '+$App.label+' is refused only after the Host saw installed apps change while it ran'
            Assert ($seen.Count -gt 1) $message|Out-Host
            Write-Host ('BRANCH changed: the review of '+$App.label+' was refused; reviewing again')
            continue
        }
        if($call.failure){throw $call.failure}
        $message='The review of '+$App.label+' completes only when every Host check saw the same installed apps'
        Assert ($seen.Count -eq 1) $message|Out-Host
        Write-Host ('BRANCH unchanged: the review of '+$App.label+' completed')
        $reviewHash=(Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash
        $operation=@{previewPath=$reviewPath;reviewHash=$reviewHash;journalPath=(Join-Path $root ($name+'-journal.json'))}
        $review=@{preview=$call.data;operation=$operation;view=$seen[0];app=$App}
        $script:reviews+=$review
        return $review
    }
}
function New-Batch {
    $script:current=@(foreach($app in $apps){Get-Review $app})
    $script:batchPath=Join-Path $root ('batch-'+[Guid]::NewGuid().ToString('N')+'.json')
    $script:batchJournal=Join-Path $operations ('batch-journal-'+[Guid]::NewGuid().ToString('N')+'.json')
    $parts=@($script:current|ForEach-Object {$_.operation})
    Core 'cleanup-batch-preview' @{cleanupOperations=$parts;outputPath=$script:batchPath}|Out-Null
}
function Test-FixturesIntact {
    foreach($app in $apps){
        $key=$hive.OpenSubKey($app.dataPath)
        $shared=$hive.OpenSubKey($dataRoot+'\SharedReferences')
        try {
            if($null -eq $key -or $null -eq $shared){return $false}
            if($key.GetValue('Original') -ne ($app.label+' original registry')){return $false}
            if($key.GetValue('VendorCreated') -ne 17 -or $shared.GetValue($app.label) -ne $app.install){return $false}
        } finally {if($key){$key.Dispose()};if($shared){$shared.Dispose()}}
        $preferences=Join-Path $app.install 'preferences.txt'
        if(-not(Test-Path -LiteralPath $preferences)){return $false}
        if([IO.File]::ReadAllText($preferences) -ne ($app.label+' original preferences')){return $false}
        $vendor=Join-Path $app.install 'vendor-created.txt'
        if(-not(Test-Path -LiteralPath $vendor) -or [IO.File]::ReadAllText($vendor) -ne 'created by fixture vendor'){return $false}
    }
    return $true
}
function Restore-RefusedBatch {
    $parts=@($script:current|ForEach-Object {$_.preview.registry.journalPath;$_.preview.files.journalPath})
    if(@($parts|Where-Object {$_ -and (Test-Path -LiteralPath $_)}).Count){
        $restored=Core 'cleanup-batch-restore' @{journalPath=$script:batchJournal;confirm=$true}
        Assert ($restored.status -eq 'restored') 'A refused batch restores what it had already changed'|Out-Host
    }
    Assert (Test-FixturesIntact) 'A refused batch leaves nothing of the applications changed'|Out-Host
}
function Invoke-BatchApply {
    $hash=(Get-FileHash -LiteralPath $script:batchPath -Algorithm SHA256).Hash
    $fields=@{previewPath=$script:batchPath;reviewHash=$hash;journalPath=$script:batchJournal;confirm=$true}
    $call=Invoke-Viewed 'cleanup-batch-apply' $fields
    if($call.failure){throw $call.failure}
    foreach($review in $script:current){
        $entry=@($call.data.entries|Where-Object {$_.operationId -eq $review.preview.operationId})[0]
        if($entry.status -eq 'pending'){continue}
        $seen=@($call.views|Where-Object {$_.app -eq $review.app.appId}|ForEach-Object {$_.view})
        $changed=@($seen|Where-Object {$_ -cne $review.view}).Count
        if($entry.error -like '*Installed app ownership changed after review*'){
            $message='The apply of '+$review.app.label+' is refused only after the Host saw its installed apps change'
            Assert ($seen.Count -gt 0 -and $changed -gt 0) $message|Out-Host
        } elseif($entry.status -eq 'applied'){
            $message='The apply of '+$review.app.label+' completes only when every Host check saw its reviewed installed apps'
            Assert ($seen.Count -gt 0 -and $changed -eq 0) $message|Out-Host
        } else {throw ('The batch stopped for a reason other than installed apps: '+$entry.error)}
    }
    return $call.data
}
function Invoke-ReviewedApply {
    while($true){
        $result=Invoke-BatchApply
        if($result.status -eq 'applied'){
            Write-Host 'BRANCH unchanged: the batch applied against its review'
            return $result
        }
        Restore-RefusedBatch
        New-Batch
        Write-Host 'BRANCH changed: the batch was refused after an installed-app change; reviewed again'
    }
}
try {
    [IO.Directory]::CreateDirectory($root)|Out-Null
    Start-RooIndustriesFixtureGuard -CurrentUserKeys @($registrationRoot,$dataRoot) -MachineKeys @($dataRoot) -Folders @($root)
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$dataRoot
    $rootSecurity=[Security.AccessControl.DirectorySecurity]::new()
    $rootSecurity.SetAccessRuleProtection($true,$false)
    foreach($sid in 'S-1-5-18','S-1-5-32-544',[Security.Principal.WindowsIdentity]::GetCurrent().User.Value){$rootSecurity.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    ([IO.DirectoryInfo]::new($root)).SetAccessControl($rootSecurity)
    & $DotNetPath publish (Join-Path $repoRoot 'backend\native\Optimizer.Host\Optimizer.Host.csproj') -c Release --self-contained false -p:GovernorTestHooks=true -o $hostDirectory|Out-Null
    if($LASTEXITCODE -ne 0){throw 'Optimizer host publish failed.'}
    $hooks=@(Get-HostHooks $hostDirectory)
    Assert ($hooks.Count -eq 2) 'The test helper reads this run''s data folder and registry key settings'
    $secured=@((@{schemaVersion=1;repoRoot=$repoRoot;operationsRoot=$operations;confirm=$true}|ConvertTo-Json -Compress)|& $DotNetPath (Join-Path $hostDirectory 'Optimizer.Host.dll') 'operations-secure' '-') -join "`n"
    if(($secured|ConvertFrom-Json).status -ne 'completed'){throw ('The fixture recovery folder could not be protected: '+$secured)}
    $markers=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($dataRoot)
    try {$marked=$null -ne $markers -and $null -ne $markers.GetValue((Get-RooIndustriesDataRootMarkerName $operations))}
    finally {if($markers){$markers.Dispose()}}
    Assert $marked 'The recovery folder protection marker stays in this run''s registry key'
    $outside=Join-Path $root 'outside'
    $linked=Join-Path $root 'linked-data'
    [IO.Directory]::CreateDirectory($outside)|Out-Null
    New-Item -ItemType Junction -Path $linked -Target $outside|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$linked
    $statusBody=@{schemaVersion=1;repoRoot=$repoRoot}|ConvertTo-Json -Compress
    $hostDll=Join-Path $hostDirectory 'Optimizer.Host.dll'
    try {$reply=@($statusBody|& $DotNetPath $hostDll 'cleanup-exclusions-status' '-') -join "`n"}
    finally {$env:ROO_INDUSTRIES_TEST_DATA_ROOT=$dataFolder;[IO.Directory]::Delete($linked)}
    $refused=($reply|ConvertFrom-Json).error.message -like '*without links*'
    Assert $refused 'A test helper refuses a data folder reached through a link'
    $probeRepo=Join-Path $root 'probe-repo'
    $helperLog=Join-Path $root 'helper-environment.log'
    $probeScripts=Join-Path $probeRepo 'backend\scripts'
    $probeProfiles=Join-Path $probeRepo 'backend\profiles'
    foreach($folder in $probeScripts,$probeProfiles){[IO.Directory]::CreateDirectory($folder)|Out-Null}
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\profiles\protected-processes.json') -Destination $probeProfiles
    $authority=@'
param([string]$QueueJournalPath,[string]$AppId)
$seen=[ordered]@{}
foreach($name in 'USERPROFILE','LOCALAPPDATA','APPDATA','TEMP','TMP','ComSpec'){
    $seen[$name]=[Environment]::GetEnvironmentVariable($name)
}
[IO.File]::AppendAllText('@LOG@',($seen|ConvertTo-Json -Compress)+[Environment]::NewLine)
[IO.File]::WriteAllText('@APP@',$AppId)
& '@SCRIPTS@\Get-CleanupAuthority.ps1' -QueueJournalPath $QueueJournalPath -AppId $AppId
'@
    $checkedApp=Join-Path $root 'checked-app.txt'
    $authority=$authority.Replace('@LOG@',$helperLog.Replace("'","''")).Replace('@APP@',$checkedApp.Replace("'","''"))
    $authority=$authority.Replace('@SCRIPTS@',$PSScriptRoot.Replace("'","''"))
    [IO.File]::WriteAllText((Join-Path $probeScripts 'Get-CleanupAuthority.ps1'),$authority)
    $viewLog=Join-Path $root 'inventory-views.log'
    $forcePath=Join-Path $root 'install-after-registry.json'
    $inventory=@'
$force='@FORCE@'
if([IO.File]::Exists($force)){
    $plan=[IO.File]::ReadAllText($force)|ConvertFrom-Json
    $journal=if([IO.File]::Exists($plan.journal)){[IO.File]::ReadAllText($plan.journal)|ConvertFrom-Json}
    $found=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($plan.key)
    if($found){$found.Dispose()}
    elseif($journal.registryStatus -eq 'applied'){
        $late=[Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($plan.key)
        try {$late.SetValue('DisplayName',$plan.name);$late.SetValue('InstallLocation',$plan.install)}
        finally {$late.Dispose()}
    }
}
$output=& '@SCRIPTS@\Get-InstalledAppInventory.ps1' -FixtureUninstallKey '@UNINSTALL@' -AllowFixtureExecution
$rows=@((($output|Out-String)|ConvertFrom-Json).apps|ForEach-Object {
    @($_.appId,$_.displayName,$_.publisher,$_.installLocation,$_.packageFamilyName) -join '|'
})
$set=[Collections.Generic.SortedSet[string]]::new([string[]]$rows,[StringComparer]::Ordinal)
$sha=[Security.Cryptography.SHA256]::Create()
try {$view=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]::Join("`n",$set))))}
finally {$sha.Dispose()}
$app=[IO.File]::ReadAllText('@APP@')
[IO.File]::AppendAllText('@VIEWS@',$app+' '+$view.Replace('-','')+[Environment]::NewLine)
$output
'@
    $inventory=$inventory.Replace('@FORCE@',$forcePath.Replace("'","''")).Replace('@VIEWS@',$viewLog.Replace("'","''"))
    $inventory=$inventory.Replace('@APP@',$checkedApp.Replace("'","''")).Replace('@UNINSTALL@',$registrationRoot)
    $inventory=$inventory.Replace('@SCRIPTS@',$PSScriptRoot.Replace("'","''"))
    [IO.File]::WriteAllText((Join-Path $probeScripts 'Get-InstalledAppInventory.ps1'),$inventory)
    $remover=Join-Path $root 'RooIndustriesHostRemover.exe'
    Add-Type @'
using System;
using System.IO;
using Microsoft.Win32;
public class RooIndustriesHostRemover {
 public static int Main(string[] args) {
  if(args.Length!=3 || !args[0].StartsWith(@"Software\RooIndustriesHostUninstallFixture-",StringComparison.Ordinal) || !args[2].StartsWith(@"Software\RooIndustriesHostFixture-",StringComparison.Ordinal) || !Path.GetFullPath(args[1]).StartsWith(Path.GetTempPath(),StringComparison.OrdinalIgnoreCase))return 2;
  Registry.CurrentUser.DeleteSubKeyTree(args[0],false);
  File.WriteAllText(Path.Combine(args[1],"vendor-created.txt"),"created by fixture vendor");
  using(var key=Registry.CurrentUser.CreateSubKey(args[2]))key.SetValue("VendorCreated",17,RegistryValueKind.DWord);
  return 0;
 }
}
'@ -OutputAssembly $remover -OutputType WindowsApplication
    foreach($label in @('One','Two')){
        $keyName='RooIndustriesHostFixture-'+$caseId+'-'+$label
        $display='Roo Industries Host '+$label+' '+$caseId.Substring(0,8)
        $install=Join-Path $root ($label+' application files')
        if($SharedQueuePaths -and $label -eq 'Two'){$install=Join-Path $apps[0].install 'Shared add-on'}
        [IO.Directory]::CreateDirectory($install)|Out-Null
        [IO.File]::WriteAllText((Join-Path $install 'preferences.txt'),$label+' original preferences')
        $dataPath=$dataRoot+'\'+$display
        $key=$hive.CreateSubKey($dataPath)
        try {$key.SetValue('Original',$label+' original registry',[Microsoft.Win32.RegistryValueKind]::String)}finally{$key.Dispose()}
        $shared=$hive.CreateSubKey($dataRoot+'\SharedReferences')
        try {$shared.SetValue($label,$install,[Microsoft.Win32.RegistryValueKind]::String)}finally{$shared.Dispose()}
        $registration=$hive.CreateSubKey($registrationRoot+'\'+$keyName)
        try {
            $registration.SetValue('DisplayName',$display);$registration.SetValue('Publisher','Roo Industries');$registration.SetValue('DisplayVersion','1.0');$registration.SetValue('InstallLocation',$install)
            $registration.SetValue('UninstallString',('"'+$remover+'" "'+$registrationRoot+'\'+$keyName+'" "'+$install+'" "'+$dataPath+'"'))
        } finally {$registration.Dispose()}
        $apps+=@{keyName=$keyName;displayName=$display;install=$install;dataPath=$dataPath;label=$label}
    }
    if($SharedQueuePaths){
        $key=$hive.OpenSubKey($apps[0].dataPath,$true)
        try {$key.SetValue('SharedOwner',$apps[1].install,[Microsoft.Win32.RegistryValueKind]::String)}finally{$key.Dispose()}
    }
    $fixtureApps=@{FixtureUninstallKey=$registrationRoot;AllowFixtureExecution=$true}
    $inventory=(& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') @fixtureApps)|ConvertFrom-Json
    Assert ($inventory.complete -eq $true) 'Production inventory explicitly reports complete ownership-provider reads'
    foreach($app in $apps){$matches=@($inventory.apps|Where-Object {$_.displayName -ceq $app.displayName});Assert ($matches.Count -eq 1) 'Disposable registration has one exact production inventory identity';$app.appId=$matches[0].appId}
    $planPath=Join-Path $root 'removal-review.json'
    $plan=(& (Join-Path $PSScriptRoot 'New-BulkUninstallPlan.ps1') -AppId @($apps|ForEach-Object {$_.appId}) -OutputPath $planPath @fixtureApps)|ConvertFrom-Json
    Assert ($plan.status -eq 'preview') 'Production removal planning accepts the exact disposable registry identities'
    $queue=Join-Path $root 'removal-journal.json'
    $claims=@{AllowFixtureExecution=$true;FixtureClaimRoot=$dataFolder}
    $removal=(& (Join-Path $PSScriptRoot 'Invoke-BulkUninstall.ps1') -Action Apply -InputPath $planPath -ReviewSha256 (Get-FileHash -LiteralPath $planPath -Algorithm SHA256).Hash -JournalPath $queue -ConfirmApply -ManualReviewApproved @claims)|ConvertFrom-Json
    Assert ($removal.status -eq 'cleanup-review-required' -and @($removal.data.entries|Where-Object {$_.attemptCount -ne 1 -or $_.state -ne 'removed'}).Count -eq 0) 'Both disposable vendor removers finish once through the production queue'
    if($SharedQueuePaths){
        $fresh=(& (Join-Path $PSScriptRoot 'Get-InstalledAppInventory.ps1') @fixtureApps)|ConvertFrom-Json
        Assert ($fresh.complete -eq $true -and @($fresh.apps|Where-Object {$_.appId -in @($apps.appId)}).Count -eq 0) 'Both shared-resource owners are absent from fresh installed inventory'
        $scan=Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$apps[0].appId}
        $folder=@($scan.candidates|Where-Object {$_.target -eq $apps[0].install})
        $key=@($scan.candidates|Where-Object {$_.registry.kind -eq 'key' -and $_.registry.keyPath -eq $apps[0].dataPath})
        Assert ($folder.Count -eq 1 -and $folder[0].sharedOwners -contains $apps[1].displayName) 'A removed, unselected queue peer still protects its nested installation files'
        Assert ($key.Count -eq 1 -and $key[0].sharedOwners -contains $apps[1].displayName) 'A removed queue peer still protects whole-key data that references its installation'
        foreach($candidate in @($folder[0],$key[0])){
            $reviewPath=Join-Path $root ([Guid]::NewGuid().ToString('N')+'-rejected-review.json')
            $rejected=$false
            try {Core 'cleanup-preview' @{queueJournalPath=$queue;appId=$apps[0].appId;itemIds=@($candidate.itemId);outputPath=$reviewPath;ownershipReviewed=$true;acceptKeyRecreation=$true}|Out-Null}
            catch {if($_.Exception.Message -notlike '*This leftover is protected, shared or has incomplete ownership evidence*'){throw};$rejected=$true}
            Assert ($rejected -and -not(Test-Path -LiteralPath $reviewPath)) 'Ownership confirmation cannot authorize another removed app''s shared resource'
        }
        $queueBytes=[IO.File]::ReadAllBytes($queue)
        try {
            foreach($invalid in @('missing','mismatched')){
                $changed=[Text.Encoding]::UTF8.GetString($queueBytes).TrimStart([char]0xfeff)|ConvertFrom-Json
                $peer=@($changed.plan.entries|Where-Object {$_.appId -eq $apps[1].appId})[0]
                if($invalid -eq 'missing'){$peer.PSObject.Properties.Remove('appSnapshot');$expected='Removal queue ownership metadata is incomplete.'}
                else {$peer.appSnapshot.appId=$apps[0].appId;$expected='Saved ownership metadata belongs to another queue entry.'}
                Write-RooIndustriesOperationJson $changed $queue
                $rejected=$false
                try {Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$apps[0].appId}|Out-Null}
                catch {if(-not $_.Exception.Message.EndsWith($expected)){throw};$rejected=$true}
                Assert $rejected ('Cleanup rejects '+$invalid+' ownership evidence for an unselected queue peer')
            }
        } finally {[IO.File]::WriteAllBytes($queue,$queueBytes)}
        $key=$hive.OpenSubKey($apps[0].dataPath)
        try {Assert ([IO.File]::ReadAllText((Join-Path $apps[1].install 'preferences.txt')) -eq 'Two original preferences' -and $key.GetValue('SharedOwner') -eq $apps[1].install) 'Rejected cleanup preserves the unselected app''s file and registry evidence'}finally{$key.Dispose()}
    } else {
        foreach($app in $apps){
            $authority=Core 'cleanup-authority' @{queueJournalPath=$queue;appId=$app.appId}
            Assert ($authority.providerQueryComplete -and -not $authority.registrationPresent -and -not $authority.removerRunning -and $authority.removalResolved) 'Native cleanup receives fresh authority from an actual completed remover journal'
            $clock=[Diagnostics.Stopwatch]::StartNew()
            $scan=Core 'cleanup-scan' @{queueJournalPath=$queue;appId=$app.appId}
            Write-Output ('Scan '+$app.label+': '+[Math]::Round($clock.Elapsed.TotalSeconds,2)+' s; '+$scan.registryKeysVisited+' registry keys; '+@($scan.candidates).Count+' candidates; complete='+$scan.complete)
            foreach($scanError in @($scan.errors)){Write-Output ('SCAN_ERROR '+$app.label+': '+$scanError)}
            $selected=@($scan.candidates|Where-Object {($_.target -eq $app.install) -or ($_.registry.keyPath -eq $app.dataPath -and $_.registry.kind -eq 'key') -or ($_.registry.keyPath -eq ($dataRoot+'\SharedReferences') -and $_.registry.valueName -eq $app.label)})
            Assert ($selected.Count -eq 3 -and @($selected|Where-Object {$_.protected -or -not $_.ownershipComplete -or @($_.sharedOwners).Count -gt 0}).Count -eq 0) 'Broad discovery finds the owned folder, whole key and shared-container value'
            $app.itemIds=@($selected|ForEach-Object {$_.itemId})
        }
        New-Batch
        $originalExclusions=Core 'cleanup-exclusions-status' @{}
        $protectedExclusions=@{paths=@($originalExclusions.exclusions.paths)+@((Join-Path $apps[0].install 'preferences.txt'));registry=@($originalExclusions.exclusions.registry)}
        $savedExclusions=Core 'cleanup-exclusions-save' @{exclusions=$protectedExclusions;expectedRevision=$originalExclusions.revision;confirm=$true}
        $markerRoot=Join-Path $root 'poisoned-environment'
        foreach($folder in 'profile','local','roaming','temp'){
            [IO.Directory]::CreateDirectory((Join-Path $markerRoot $folder))|Out-Null
        }
        $poison=[ordered]@{USERPROFILE=(Join-Path $markerRoot 'profile');LOCALAPPDATA=(Join-Path $markerRoot 'local');APPDATA=(Join-Path $markerRoot 'roaming');TEMP=(Join-Path $markerRoot 'temp');TMP=(Join-Path $markerRoot 'temp');ComSpec=(Join-Path $markerRoot 'cmd.exe')}
        $kept=@{};foreach($name in $poison.Keys){$kept[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
        $plainHelpers=Get-HelperEnvironment
        try {
            foreach($name in $poison.Keys){[Environment]::SetEnvironmentVariable($name,$poison[$name],'Process')}
            $poisonedHelpers=Get-HelperEnvironment
        } finally {foreach($name in $poison.Keys){[Environment]::SetEnvironmentVariable($name,$kept[$name],'Process')}}
        $seen=@(($poisonedHelpers|ConvertFrom-Json).PSObject.Properties.Value)
        $leaked=@($seen|Where-Object {$_ -like ($markerRoot+'*')})
        $message='A Host started with USERPROFILE, LOCALAPPDATA, APPDATA, TEMP, TMP and ComSpec pointing at marker values'
        $message+=' gives its helpers the same user folders as without them'
        Assert ($poisonedHelpers -ceq $plainHelpers -and $leaked.Count -eq 0) $message
        $excluded=Core 'cleanup-batch-apply' @{previewPath=$batchPath;reviewHash=(Get-FileHash -LiteralPath $batchPath).Hash;journalPath=$batchJournal;confirm=$true}
        Assert ($excluded.status -eq 'needsReconciliation' -and $excluded.entries[0].error -like '*Excluded path:*') 'The public batch endpoint enforces exclusions added after review'
        foreach($app in $apps){$key=$hive.OpenSubKey($app.dataPath);try{Assert ((Test-Path (Join-Path $app.install 'preferences.txt')) -and $null -ne $key) 'Late exclusions preserve both applications before deletion'}finally{if($key){$key.Dispose()}}}
        $null=Core 'cleanup-exclusions-save' @{exclusions=$originalExclusions.exclusions;expectedRevision=$savedExclusions.revision;confirm=$true}
        $late=$hive.CreateSubKey($fixturePrefix+'Late')
        try {
            $late.SetValue('DisplayName','Disposable inventory change '+$caseId)
            $late.SetValue('InstallLocation',(Join-Path $root 'late'))
        } finally {$late.Dispose()}
        $forced=Invoke-BatchApply
        $ownership=$forced.entries[0].error -like '*Installed app ownership changed after review*'
        $stopped=$forced.status -eq 'needsReconciliation' -and $ownership -and (Test-FixturesIntact)
        Assert $stopped 'An app installed between review and apply stops the batch before any deletion'
        do {
            New-Batch
            $first=$current[0]
            $later=@{journal=$first.operation.journalPath;key=($fixturePrefix+'Later');install=(Join-Path $root 'later')}
            $later.name='Disposable inventory change after the registry part '+$caseId
            Write-RooIndustriesOperationJson $later $forcePath
            try {$forced=Invoke-BatchApply} finally {Remove-Item -LiteralPath $forcePath}
            $fired=Test-Path -LiteralPath ('HKCU:\'+$later.key)
            if($fired){continue}
            if($forced.status -eq 'applied'){throw 'The forced install never ran before the file part.'}
            Write-Host 'BRANCH changed: installed apps changed before the registry part; forcing the case again'
            Restore-RefusedBatch
        } until($fired)
        $partial=Get-Content -LiteralPath $first.operation.journalPath -Raw|ConvertFrom-Json
        $ownership=$forced.entries[0].error -like '*Installed app ownership changed after review*'
        $split=$forced.status -eq 'needsReconciliation' -and $ownership -and $partial.registryStatus -eq 'applied'
        $split=$split -and -not(Test-Path -LiteralPath $first.preview.files.journalPath)
        $message='An app installed after the registry part commits stops the batch before its file part'
        Assert $split $message
        Restore-RefusedBatch
        New-Batch
        $applied=Invoke-ReviewedApply
        foreach($label in 'Late','Later'){$hive.DeleteSubKeyTree($fixturePrefix+$label,$false)}
        Assert ($applied.status -eq 'applied') 'The public batch endpoint completes both reviewed cleanup operations'
        foreach($review in $current){
            $registry=Get-Content -LiteralPath $review.preview.registry.previewPath -Raw|ConvertFrom-Json
            $key=$hive.OpenSubKey($registry.receipt.keyPath)
            $owned=$registry.receipt.keyPath -like ($dataRoot+'\*') -and $null -ne $key
            if($key){$key.Dispose()}
            Assert $owned 'Registry cleanup receipts stay in this run''s registry key'
        }
        foreach($app in $apps){$key=$hive.OpenSubKey($app.dataPath);try{Assert (-not(Test-Path -LiteralPath $app.install) -and $null -eq $key) 'Independent Windows reads confirm the selected file and registry resources are absent'}finally{if($key){$key.Dispose()}}}
        [IO.File]::WriteAllText($exclusionPath,'{"schemaVersion":1}')
        $partial=Core 'cleanup-batch-restore' @{journalPath=$batchJournal;restoreAppIds=@($apps[0].appId);confirm=$true}
        Assert ($partial.status -eq 'partiallyRestored' -and (Test-Path $apps[0].install) -and -not(Test-Path $apps[1].install)) 'Public selective recovery works despite an unreadable exclusion policy and leaves the other app deleted'
        $restored=Core 'cleanup-batch-restore' @{journalPath=$batchJournal;confirm=$true}
        Assert ($restored.status -eq 'restored') 'The public batch endpoint restores the captured data'
        foreach($app in $apps){
            $key=$hive.OpenSubKey($app.dataPath)
            try {Assert ($key.GetValue('Original') -eq ($app.label+' original registry') -and $key.GetValue('VendorCreated') -eq 17 -and [IO.File]::ReadAllText((Join-Path $app.install 'vendor-created.txt')) -eq 'created by fixture vendor' -and [IO.File]::ReadAllText((Join-Path $app.install 'preferences.txt')) -eq ($app.label+' original preferences')) 'Recovery includes both original and vendor-created leftovers'}finally{$key.Dispose()}
        }
    }
} finally {
    Remove-Item Env:\ROO_INDUSTRIES_TEST_DATA_ROOT,Env:\ROO_INDUSTRIES_TEST_REGISTRY_ROOT -ErrorAction SilentlyContinue
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($dataRoot,$false)
    $hive.DeleteSubKeyTree($registrationRoot,$false)
    $hive.DeleteSubKeyTree($dataRoot,$false);$hive.Dispose()
    if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}
}
$left=@(Test-Path -LiteralPath $root,('HKCU:\'+$dataRoot),('HKLM:\'+$dataRoot),('HKCU:\'+$registrationRoot))
Assert ($left -notcontains $true) 'Host validation removes its registrations, receipts, markers, journals and leftovers'
if(-not $SharedQueuePaths){& $PSCommandPath -DotNetPath $DotNetPath -SharedQueuePaths}
if(-not $SharedQueuePaths){& $PSCommandPath -DotNetPath $DotNetPath -Scenario RequestFiles}
