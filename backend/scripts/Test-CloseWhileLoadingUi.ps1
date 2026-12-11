param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[int]$Tries=12,[int]$Repeat=1,[switch]$OnDemand)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $root 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-close-while-loading-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$markerKey='Software\RooIndustriesCloseWhileLoadingFixture-'+[guid]::NewGuid().ToString('N')
$fixture=Join-Path $work 'windows.json'
$data=Join-Path $work 'data'
$app=$null
$failures=[Collections.Generic.List[string]]::new()
$dumps=0
$helpers=[Collections.Generic.List[object]]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
function Check([bool]$Condition,[string]$Name){
    if($Condition){
        Write-Output ('PASS '+$Name)
        return
    }
    Write-Output ('FAIL '+$Name)
    $failures.Add($Name)
}
function Wait-Until([scriptblock]$Probe,[string]$What,[int]$Seconds=120){
    $deadline=[DateTime]::UtcNow.AddSeconds($Seconds)
    while([DateTime]::UtcNow -lt $deadline){
        try{$value=& $Probe}catch{$value=$null}
        if($value){return $value}
        Start-Sleep -Milliseconds 100
    }
    throw ('Timed out waiting for '+$What)
}
function Find-Id([string]$Id){
    $window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
    $window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))
}
function Get-Helper{
    $filter="ParentProcessId=$($app.Id) AND CommandLine LIKE '%tweak-status%'"
    Get-CimInstance Win32_Process -Filter $filter|Select-Object -First 1
}
function Wait-Settled{
    Wait-Until {$refresh=Find-Id 'WindowsTweaksRefresh';$status=(Find-Id 'WindowsTweaksStatus').Current.Name;$refresh.Current.IsEnabled -and $status -match '^\d+ settings' -and $status -notmatch 'checking'} 'the Windows tweaks page to finish reading' 300|Out-Null
}
function Start-Read{
    (Find-Id 'WindowsTweaksRefresh').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $found=Wait-Until {Get-Helper} 'the Windows tweaks read to start' 60
    $script:helpers.Add($found)
    $process=Get-Process -Id $found.ProcessId
    $null=$process.Handle
    $process
}
function Stop-Helpers{
    foreach($helper in $script:helpers){
        $deadline=[DateTime]::UtcNow.AddSeconds(60)
        while([DateTime]::UtcNow -lt $deadline -and (Get-CimInstance Win32_Process -Filter ('ProcessId='+$helper.ProcessId))){Start-Sleep -Milliseconds 200}
        if(Get-CimInstance Win32_Process -Filter ('ProcessId='+$helper.ProcessId)){Stop-OwnedRow $helper}
    }
    $script:helpers.Clear()
}
function Start-App{
    $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    New-OwnedProcess $script:app
}
function Select-Nav([string]$Name){
    $window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
    $item=@($window.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name))|Where-Object {$_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem})[0]
    if(-not $item){return $false}
    try{$item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}catch{$item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    $true
}
function Find-Name([string]$Name){
    $window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
    $window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,[Windows.Automation.ControlType]::Button)))
}
function Get-LogLine([string]$Like){@(Get-ChildItem -LiteralPath $data -Recurse -Filter 'app.log' -ErrorAction SilentlyContinue|ForEach-Object {Get-Content -LiteralPath $_.FullName}|Where-Object {$_ -like $Like})}
function Get-Crashes{Get-LogLine '*`[crash`]*'}
function Get-SignInStart{@(Get-ScheduledTask -ErrorAction SilentlyContinue|Where-Object {$_.TaskName -like 'Performance Vertex Utility Saved Launch Settings *' -and $_.Description -like ('Performance Vertex Utility saved launch settings | *'+(Split-Path $work -Leaf)+'*')})}
function Write-Json([string]$Path,$Value){[IO.File]::WriteAllText($Path,(ConvertTo-Json $Value -Depth 8),[Text.UTF8Encoding]::new($false))}
function New-SavedSettings{
    $id=[guid]::NewGuid().ToString('N')
    $owner=[ordered]@{machine=$env:COMPUTERNAME;userSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
    $folder=Join-Path $data ('operations\launch-profile-'+$id)
    New-Item -ItemType Directory -Force -Path $folder|Out-Null
    $preview=Join-Path $folder 'reviewed-preview.json'
    Write-Json $preview ([ordered]@{
        schemaVersion=1;operationId=$id;owner=$owner
        launcher=[ordered]@{processId=4;creationTimeFileTimeUtc='1';executablePath=(Join-Path $work 'launcher.exe')}
        launcherHash='A'*64;gamePath=(Join-Path $work 'game.exe');gameHash='B'*64;gameLength=1
        gameModifiedAtUtc='2026-01-01T00:00:00Z';topologyHash='C'*64
        originalAffinity=[ordered]@{group=0;mask='0x1'};controls=[ordered]@{cpuPriority='High'}
        originalLaunchSettings=[ordered]@{imageKeyExisted=$false;optionsKeyExisted=$false;values=@{}}
        launcherChanges=$null;acceptLauncherScope=$true
    })
    $hash=(Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash
    Write-Json (Join-Path $folder 'profile.json') ([ordered]@{schemaVersion=1;profileId=$id;owner=$owner;enabled=$true;reviewHash=$hash})
}
function Stop-App{
    if(-not $script:app -or $script:app.HasExited){return}
    $script:app.CloseMainWindow()|Out-Null
    if($script:app.WaitForExit(20000)){return}
    $problem=Stop-RooIndustriesTestProcess $script:app
    if($problem){throw $problem}
}
Add-Type -TypeDefinition @'
using System;using System.IO;using System.Text;using System.Diagnostics;using System.Runtime.InteropServices;using System.Collections.Generic;
public static class HangProbe{
 [DllImport("dbghelp.dll",SetLastError=true)] static extern bool MiniDumpWriteDump(IntPtr h,int pid,Microsoft.Win32.SafeHandles.SafeFileHandle f,int type,IntPtr e,IntPtr u,IntPtr c);
 delegate bool EnumProc(IntPtr h,IntPtr l);
 [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p,IntPtr l);
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h,out uint pid);
 [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
 [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h,uint cmd);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h,StringBuilder b,int n);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h,StringBuilder b,int n);
 public static string Describe(IntPtr h){var c=new StringBuilder(256);var t=new StringBuilder(256);GetClassName(h,c,256);GetWindowText(h,t,256);return "0x"+h.ToString("X")+" class="+c+" title="+t+" visible="+IsWindowVisible(h)+" owner=0x"+GetWindow(h,4).ToString("X");}
 public static List<string> Windows(int pid){var list=new List<string>();EnumWindows((h,l)=>{uint p;GetWindowThreadProcessId(h,out p);if(p==pid)list.Add(Describe(h));return true;},IntPtr.Zero);return list;}
 public static void Dump(int pid,string path){using(var p=Process.GetProcessById(pid)) using(var f=new FileStream(path,FileMode.Create)){if(!MiniDumpWriteDump(p.Handle,pid,f.SafeFileHandle,0x1806,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero))throw new System.ComponentModel.Win32Exception();}}
}
'@
function Close-WithEvidence($Process,$Receipt,[int]$Round){
    $Process.Refresh()
    $handle=$Process.MainWindowHandle
    Write-Output ('PROBE round '+$Round+' main window before close: '+[HangProbe]::Describe($handle))
    foreach($line in [HangProbe]::Windows($Process.Id)){Write-Output ('PROBE round '+$Round+' window before close: '+$line)}
    $sent=$Process.CloseMainWindow()
    $watch=[Diagnostics.Stopwatch]::StartNew()
    Write-Output ('PROBE round '+$Round+' CloseMainWindow returned '+$sent)
    if(-not $Process.WaitForExit(1500) -and $script:dumps -lt 3){
        $script:dumps++
        foreach($line in [HangProbe]::Windows($Process.Id)){Write-Output ('SLOW window: '+$line)}
        Get-CimInstance Win32_Process -Filter "ParentProcessId=$($Process.Id)"|ForEach-Object {Write-Output ('SLOW child: '+$_.ProcessId+' '+$_.ExecutablePath+' '+$_.CommandLine)}
        $dump=Join-Path $env:RUNNER_TEMP ('slow-'+$Round+'.dmp')
        [HangProbe]::Dump($Process.Id,$dump)
        Write-Output ('SLOW dump taken at '+$watch.ElapsedMilliseconds+' ms')
        $tool=Join-Path $env:USERPROFILE '.dotnet\tools\dotnet-dump.exe'
        $window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$Process.Id))
        if($window){@($window.FindAll($TS::Descendants,[Windows.Automation.Condition]::TrueCondition)|Where-Object {$_.Current.Name -and -not $_.Current.IsOffscreen}|ForEach-Object {$_.Current.ControlType.ProgrammaticName+' '+$_.Current.Name})|Select-Object -First 150|ForEach-Object {Write-Output ('SLOW ui: '+$_)}}
        Get-LogLine '*'|Select-Object -Last 60|ForEach-Object {Write-Output ('SLOW log: '+$_)}
        $running=@(& $tool analyze $dump -c 'dumpheap -short -type RooIndustries.OptimizationSuite.Services.RunningChanges+Running' -c 'exit' 2>&1|Where-Object {$_ -match '^[0-9a-f]{12,16}$'})
        $commands=@('dumpasync -stacks')+@($running|ForEach-Object {'dumpobj '+$_;'gcroot '+$_})
        $arguments=@('analyze',$dump)+@($commands|ForEach-Object {'-c';$_})+@('-c','exit')
        & $tool @arguments 2>&1|ForEach-Object {Write-Output ('SLOW clr: '+$_)}
        $cdb='C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\cdb.exe'
        if(Test-Path $cdb){& $cdb -z $dump -c '~0kn 30;q' 2>&1|ForEach-Object {Write-Output ('SLOW native: '+$_)}}else{Write-Output 'SLOW native: no cdb'}
        Remove-Item -LiteralPath $dump -Force
    }
    $exited=$Process.WaitForExit(20000)
    Write-Output ('PROBE round '+$Round+' exited: '+$exited+' after '+$watch.ElapsedMilliseconds+' ms')
    if($exited){
        if($Process.ExitCode -ne 0){throw ('The app ended with exit code 0x'+$Process.ExitCode.ToString('X8')+' instead of 0')}
        return
    }
    Stop-OwnedProcess $Receipt
    throw 'The app was still running 20 s after its window was closed and was stopped by force'
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_TEST_TWEAK_FIXTURE','ROO_INDUSTRIES_INITIAL_NAV','ROO_INDUSTRIES_DOTNET_EXE','ROO_INDUSTRIES_TEST_HOLD_CHANGE')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend')|Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory
    $backend|Where-Object Name -notin 'native','bin','state'|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject -c Release --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    & $DotNetPath build $appProject -c Release -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $request=@{schemaVersion=1;repoRoot=$appRoot;fixturePath=$fixture;confirm=$true}|ConvertTo-Json
    $output=$request|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') 'tweak-fixture-create' '-'
    if($LASTEXITCODE -ne 0){throw ('The tweak fixture could not be made: '+($output -join ' '))}
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows'
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $offsets=@(50,150,250,350)
    $counted=0
    for($attempt=0;$counted -lt $Tries -and $attempt -lt 2*$Tries;$attempt++){
        $offset=$offsets[$attempt%$offsets.Count]
        $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
        $receipt=New-OwnedProcess $app
        Wait-Settled
        $read=Start-Read
        if(-not $read.WaitForExit(60000)){throw 'The timed Windows tweaks read did not end within 60 s'}
        $length=[int]($read.ExitTime-$read.StartTime).TotalMilliseconds
        Wait-Settled
        $read=Start-Read
        Start-Sleep -Milliseconds ([Math]::Max(0,[int]($read.StartTime.AddMilliseconds($length-$offset)-(Get-Date)).TotalMilliseconds))
        $reading=-not $read.HasExited
        $watch=[Diagnostics.Stopwatch]::StartNew()
        try{
            Stop-OwnedValidationApp $app $receipt
            $closed=''
        }catch{$closed=': '+$_.Exception.Message}
        $ended=$watch.ElapsedMilliseconds
        Stop-Helpers
        if($reading){$counted++}
        $when=if($reading){'while the Windows tweaks read ran'}else{'after the Windows tweaks read had ended'}
        Check (-not $closed) ('Attempt '+($attempt+1)+': Stop-OwnedValidationApp closes the window '+$when+' (aimed '+$offset+' ms before a '+$length+' ms read ends, the app ended '+$ended+' ms after its window closed) and the app ends with exit code 0'+$closed)
    }
    Check ($counted -eq $Tries) ('The window closed while the Windows tweaks read ran in '+$counted+' of '+$Tries+' tries')
    if($OnDemand){
        $receipt=Start-App
        Wait-Settled
        $null=Select-Nav 'Remove apps'
        $securing=try{Wait-Until {Get-LogLine '*`[proof`] securing*'} 'the operations folder to be secured' 120;$true}catch{$false}
        try{Close-WithEvidence $app $receipt 0;$closed=''}catch{$closed=': '+$_.Exception.Message}
        @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($app.Id)")|ForEach-Object {$helpers.Add($_)}
        Stop-Helpers
        Check ($securing -and -not $closed) ('On demand: the window closes while the app secures its operations folder (securing: '+$securing+') and the app ends with exit code 0'+$closed)
    }
    for($round=1;$round -le $Repeat;$round++){
        $receipt=Start-App
        Wait-Settled
        $read=Start-Read
        $left=(Select-Nav 'Home') -and -not $read.HasExited
        if(-not $read.WaitForExit(60000)){throw 'The Windows tweaks read did not end within 60 s'}
        Start-Sleep -Seconds 2
        $back=Select-Nav 'Windows tweaks'
        $settled=try{Wait-Settled;$true}catch{$false}
        Check ($left -and $back -and $settled -and -not $app.HasExited) 'Home opens while the Windows tweaks read runs, the read ends with the page away, and Windows tweaks shows its settings again when opened'
        $pages=@('Games','Remove apps','Startup & services','Graphics drivers','Memory','Timer & cache','Tools','Undo changes','Report a bug','Settings','Home','Windows tweaks')
        foreach($name in $pages){$null=Select-Nav $name;Start-Sleep -Milliseconds 150}
        $stuck=@(foreach($name in $pages){
            $null=Select-Nav $name
            $loaded=try{Wait-Until {$window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id));-not @($window.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ClassNameProperty,'ProgressRing'))|Where-Object {-not $_.Current.IsOffscreen}).Count} ($name+' to finish loading') 120;$true}catch{$false}
            if(-not $loaded){$name}
        })
        $null=Select-Nav 'Tools'
        $open=Wait-Until {Find-Id 'OpenFirmware'} 'the Open BIOS settings button' 60
        $shim="ParentProcessId=$($app.Id) AND CommandLine LIKE '%Invoke-RooIndustriesScript%'"
        $earlier=@(Get-CimInstance Win32_Process -Filter $shim|ForEach-Object ProcessId)
        $open.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        $found=Wait-Until {Get-CimInstance Win32_Process -Filter $shim|Where-Object {$_.ProcessId -notin $earlier}|Select-Object -First 1} 'the BIOS settings read to start' 60
        $helpers.Add($found)
        $facts=Get-Process -Id $found.ProcessId
        $null=$facts.Handle
        $firmwareLeft=-not (Find-Id 'FirmwareBusy').Current.IsOffscreen -and (Select-Nav 'Home') -and -not $facts.HasExited
        if(-not $facts.WaitForExit(60000)){throw 'The BIOS settings read did not end within 60 s'}
        Start-Sleep -Seconds 2
        $null=Select-Nav 'Tools'
        (Wait-Until {Find-Id 'OpenFirmware'} 'the Open BIOS settings button' 60).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        $firmwareLoaded=try{Wait-Until {(Find-Id 'LoadFirmwareSettings').Current.IsEnabled} 'BIOS settings to finish loading' 120;$true}catch{$false}
        Check (-not $stuck.Count -and $firmwareLeft -and $firmwareLoaded -and -not $app.HasExited) ('Every page left while its first load ran finishes loading when opened again, BIOS settings opened through Tools included (left while its read ran: '+$firmwareLeft+', loaded when opened again: '+$firmwareLoaded+')'+$(if($stuck.Count){': still loading on '+($stuck -join ', ')}))
        @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($app.Id)")|ForEach-Object {$helpers.Add($_)}
        try{Close-WithEvidence $app $receipt $round;$closed=''}catch{$closed=': '+$_.Exception.Message}
        Stop-Helpers
        Check (-not $closed) ('Round '+$round+': Stop-OwnedValidationApp closes the window after every page was left while loading and the app ends with exit code 0'+$closed)
    }
    if($Repeat -gt 1){return}
    $flag=Join-Path $work 'hold-change.flag'
    $env:ROO_INDUSTRIES_TEST_HOLD_CHANGE=$flag
    $receipt=Start-App
    Wait-Settled
    New-Item -ItemType File -Path $flag|Out-Null
    Start-Sleep -Seconds 1
    $app.CloseMainWindow()|Out-Null
    $button=try{Wait-Until {Find-Name 'Close when done'} 'the running change question' 30}catch{$null}
    if($button){$button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    Start-Sleep -Seconds 3
    $waited=-not $app.HasExited
    Remove-Item -LiteralPath $flag
    $ended=$app.WaitForExit(20000) -and $app.ExitCode -eq 0
    if(-not $ended){Stop-OwnedProcess $receipt}
    $env:ROO_INDUSTRIES_TEST_HOLD_CHANGE=$null
    Check ([bool]$button -and $waited -and $ended) ('Closing the window while a change runs asks first (asked: '+[bool]$button+'), after Close when done the app stays open while the change runs (stayed: '+$waited+') and ends with exit code 0 once it finishes (ended: '+$ended+')')
    New-SavedSettings
    foreach($offset in @(150,350)){
        $receipt=Start-App
        Wait-Settled
        $read=Start-Read
        if(-not $read.WaitForExit(60000)){throw 'The timed Windows tweaks read did not end within 60 s'}
        $length=[int]($read.ExitTime-$read.StartTime).TotalMilliseconds
        Wait-Settled
        $read=Start-Read
        Start-Sleep -Milliseconds ([Math]::Max(0,[int]($read.StartTime.AddMilliseconds($length-$offset)-(Get-Date)).TotalMilliseconds))
        $crashes=(Get-Crashes).Count
        $stays=@(Get-LogLine '*saved launch settings stay on in the background*').Count
        $reading=-not $read.HasExited
        $app.CloseMainWindow()|Out-Null
        $null=$read.WaitForExit(60000)
        Start-Sleep -Seconds 5
        Stop-Helpers
        $alive=-not $app.HasExited
        $kept=@(Get-LogLine '*saved launch settings stay on in the background*').Count -gt $stays
        $crashed=(Get-Crashes).Count -gt $crashes
        Check ($reading -and $alive -and $kept -and -not $crashed) ('With saved launch settings on, the window closes while the Windows tweaks read runs (aimed '+$offset+' ms before a '+$length+' ms read ends, read running: '+$reading+'), the app stays on in the background 5 s past the read (alive: '+$alive+', logged: '+$kept+') and logs no crash (crash logged: '+$crashed+')')
        @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($app.Id)")|ForEach-Object {$helpers.Add($_)}
        Stop-OwnedProcess $receipt
        $null=$app.WaitForExit(10000)
        Stop-Helpers
    }
    Check (-not (Get-SignInStart).Count) 'No sign-in start is left for the test saved launch settings'
} finally {
    try {
        try{Stop-App}finally{try{Stop-Helpers}finally{Get-SignInStart|Unregister-ScheduledTask -Confirm:$false}}
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force
        }
    }
}
if($failures.Count){throw ('Close while loading checks failed: '+($failures -join '; '))}
