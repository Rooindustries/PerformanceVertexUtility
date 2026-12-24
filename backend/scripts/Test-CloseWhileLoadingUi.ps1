param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[int]$Tries=12)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $root 'tools\validation\LoadTimes\CleanupOwnership.Common.ps1')
. (Join-Path $root 'tools\validation\Shared\UiClick.Common.ps1')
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
function Wait-Until([scriptblock]$Probe,[string]$What,[int]$Seconds=120,[DateTime]$Deadline=[DateTime]::UtcNow.AddSeconds($Seconds)){
    while([DateTime]::UtcNow -lt $Deadline){
        try{$value=& $Probe}catch [IO.InvalidDataException]{throw}catch{$value=$null}
        if($value){return $value}
        Start-Sleep -Milliseconds 100
    }
    throw ('Timed out waiting for '+$What)
}
function Get-AppWindow{
    $A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
}
function Get-RequiredWindow([string]$Target){
    $window=Get-AppWindow
    if($window){return $window}
    $message="Lost the app window looking for $Target (pid=$($app.Id) HasExited=$($app.HasExited) exitCode=$(if($app.HasExited){$app.ExitCode}else{'running'}))"
    $failures.Add($message)
    Write-Host "FAIL $message"
    if(-not ('LoadingWindows' -as [type])){Add-Type -Path (Join-Path $root 'tools\validation\Shared\LoadingWindows.cs')}
    Write-Host ('Native windows: '+([LoadingWindows]::Describe($app.Id) -join '; '))
    Write-Host ("app.log tail:`n"+((Get-LogLine '*'|Select-Object -Last 15) -join "`n"))
    Write-Host ("Crashes:`n"+((Get-Crashes) -join "`n"))
    throw [IO.InvalidDataException]::new($message)
}
function Find-Id([string]$Id){
    $window=Get-RequiredWindow $Id
    $window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))
}
function Toggle-State([string]$Id){
    [string](Find-Id $Id).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Current.ToggleState
}
function Wait-SavedPreferences{
    try{
        Wait-Until {
            (Find-Id 'AutomaticUpdatesToggle').Current.IsEnabled -and (Toggle-State 'AutomaticUpdatesToggle') -eq 'Off' -and
                (Toggle-State 'EffectsToggle') -eq 'On' -and (Toggle-State 'SimpleModeToggle') -eq 'On' -and
                (Find-Id 'ThemePicker').Current.IsEnabled -and
                (Find-Id 'ThemePicker').GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()[0].Current.Name -ceq 'Blue'
        } 'saved update and appearance settings' 30
    }catch{Write-Host $_.Exception.Message;return $false}
}
function Get-Helper{
    $filter="ParentProcessId=$($app.Id) AND CommandLine LIKE '%tweak-status%'"
    Get-CimInstance Win32_Process -Filter $filter|Select-Object -First 1
}
function Test-Settled{(Find-Id 'WindowsTweaksRefresh').Current.IsEnabled -and (Find-Id 'WindowsTweaksStatus').Current.Name -match '^(No changes|\d+ changes?) picked$'}
function Wait-Settled([DateTime]$Deadline=[DateTime]::UtcNow.AddSeconds(300)){
    Wait-Until {Test-Settled} 'the Windows page to finish reading' -Deadline $Deadline|Out-Null
}
function Start-Read{
    Wait-Until {
        if(Test-Settled){(Find-Id 'WindowsTweaksRefresh').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
        if($found=Get-Helper){
            $process=Get-Process -Id $found.ProcessId
            $null=$process.Handle
            $script:helpers.Add($found)
            $process
        }
    } 'the Windows tweaks read to start' 60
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
    $owner=New-OwnedProcess $script:app
    $deadline=[DateTime]::UtcNow.AddSeconds(300)
    try{Wait-Until {(Get-AppWindow) -or $app.HasExited} 'the app window' -Deadline $deadline|Out-Null}
    catch{$null=Get-RequiredWindow 'startup';throw}
    Wait-Settled $deadline
    $owner
}
function Find-Nav([string]$Name){
    $window=Get-RequiredWindow $Name
    @($window.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name))|Where-Object {$_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem})[0]
}
function Select-Nav([string]$Name){
    $Name,$tab=$Name -split '/'
    $item=Find-Nav $Name
    if(-not $item){return $false}
    try{$item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}catch{$item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    if($tab){
        $item=try{Wait-Until {Find-Id $tab} ('the '+$tab) 5}catch{$null}
        if(-not $item){return $false}
        $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    }
    $true
}
function Find-Name([string]$Name){
    $window=Get-RequiredWindow $Name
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
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE','ROO_INDUSTRIES_TEST_UPDATE_READY')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_TEST_TWEAK_FIXTURE','ROO_INDUSTRIES_INITIAL_NAV','ROO_INDUSTRIES_DOTNET_EXE','ROO_INDUSTRIES_TEST_HOLD_CHANGE','DOTNET_ROOT')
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
    $publication=Join-Path $PSScriptRoot '..\native\Storage\RooIndustriesPublication.cs'
    Copy-Item -LiteralPath $publication -Destination (Join-Path $appRoot 'backend\scripts')
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'modules')|Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'modules\tool-launchers.json') -Destination (Join-Path $appRoot 'modules')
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
    $env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
    $offsets=@(50,150,250,350)
    $counted=0
    for($attempt=0;$counted -lt $Tries -and $attempt -lt 2*$Tries;$attempt++){
        $offset=$offsets[$attempt%$offsets.Count]
        $receipt=Start-App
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
    $failedBefore=@(Get-LogLine '* Page load failed: *').Count
    $receipt=Start-App
    for($attempt=1;$attempt -le 5;$attempt++){
        $read=Start-Read
        $opened=Select-Nav 'Home'
        $left=$opened -and -not $read.HasExited
        if(-not $read.WaitForExit(60000)){throw 'The Windows tweaks read did not end within 60 s'}
        Start-Sleep -Seconds 2
        $back=Select-Nav 'Windows'
        $settled=try{Wait-Settled;$true}catch{$false}
        if($left -or -not ($opened -and $back -and $settled)){break}
        Write-Output ('Attempt '+$attempt+' of 5: Home opened only after the Windows tweaks read had ended')
    }
    Check ($left -and $back -and $settled -and -not $app.HasExited) 'Home opens while the Windows tweaks read runs, the read ends with the page away, and Windows tweaks shows its settings again when opened'
    $pages=@('Games','Clean up/RemovalTab','Clean up/StartupTab','Hardware/GraphicsTab','Hardware/MemoryTab','Hardware/TimerTab','Tools','Undo','Report a bug','Settings','Home','Windows')
    foreach($name in $pages){$null=Select-Nav $name;Start-Sleep -Milliseconds 150}
    $stuck=@(foreach($name in $pages){
        $null=Select-Nav $name
        $loaded=try{Wait-Until {$window=Get-RequiredWindow $name;-not @($window.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ClassNameProperty,'Microsoft.UI.Xaml.Controls.ProgressRing'))|Where-Object {$_.Current.Name -like 'Busy*' -and -not $_.Current.IsOffscreen}).Count} ($name+' to finish loading') 120;$true}catch{$false}
        if(-not $loaded){$name}
    })
    $null=Select-Nav 'Hardware/GraphicsTab'
    Start-Sleep -Seconds 2
    $shim="ParentProcessId=$($app.Id) AND CommandLine LIKE '%Invoke-RooIndustriesScript%'"
    $earlier=@(Get-CimInstance Win32_Process -Filter $shim|ForEach-Object ProcessId)
    $null=Select-Nav 'Hardware/BiosTab'
    $found=Wait-Until {Get-CimInstance Win32_Process -Filter $shim|Where-Object {$_.ProcessId -notin $earlier}|Select-Object -First 1} 'the BIOS settings read to start' 60
    $helpers.Add($found)
    $facts=Get-Process -Id $found.ProcessId
    $null=$facts.Handle
    $shown=try{Wait-Until {($busy=Find-Id 'FirmwareBusy') -and -not $busy.Current.IsOffscreen} 'the BIOS tab to show its read' 30}catch{$false}
    $firmwareLeft=$shown -and (Select-Nav 'Home') -and -not $facts.HasExited
    if(-not $facts.WaitForExit(60000)){throw 'The BIOS settings read did not end within 60 s'}
    Start-Sleep -Seconds 2
    $null=Select-Nav 'Hardware/BiosTab'
    $firmwareLoaded=try{Wait-Until {$busy=Find-Id 'FirmwareBusy';(Find-Id 'LoadFirmwareSettings') -and (-not $busy -or $busy.Current.IsOffscreen) -and -not (Find-Name ('Reading motherboard details'+[char]0x2026))} 'BIOS settings to finish loading' 120;$true}catch{$false}
    $failed=@(Get-LogLine '* Page load failed: *'|Select-Object -Skip $failedBefore|ForEach-Object {[regex]::Match($_,'\[(\w+)\] Page load failed').Groups[1].Value}|Select-Object -Unique)
    Check (-not $stuck.Count -and -not $failed.Count -and $firmwareLeft -and $firmwareLoaded -and -not $app.HasExited) ('Every page left while its first load ran finishes loading when opened again, the BIOS tab included (left while its read ran: '+$firmwareLeft+', loaded when opened again: '+$firmwareLoaded+')'+$(if($stuck.Count){': still loading on '+($stuck -join ', ')})+$(if($failed.Count){': load ended in its error state on '+($failed -join ', ')}))
    @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($app.Id)")|ForEach-Object {$helpers.Add($_)}
    try{Stop-OwnedValidationApp $app $receipt;$closed=''}catch{$closed=': '+$_.Exception.Message}
    Stop-Helpers
    Check (-not $closed) ('Stop-OwnedValidationApp closes the window after every page was left while loading and the app ends with exit code 0'+$closed)
    $flag=Join-Path $work 'hold-change.flag'
    $env:ROO_INDUSTRIES_TEST_HOLD_CHANGE=$flag
    $receipt=Start-App
    $heldBefore=@(Get-LogLine '*change held*').Count
    New-Item -ItemType File -Path $flag|Out-Null
    $null=Wait-Until {@(Get-LogLine '*change held*').Count -gt $heldBefore} 'the change to be held'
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
    $settings=Join-Path $data 'settings.json'
    Write-Json $settings @{downloadUpdatesAutomatically='0';themeId='roo-industries-blue';reducedEffects='1';simpleMode='0'}
    $original=(Get-FileHash -LiteralPath $settings).Hash
    $env:ROO_INDUSTRIES_TEST_UPDATE_READY='99.0.0'
    $hold=[IO.File]::Open($settings,'Open','Read','None')
    try{
        $receipt=Start-App
        $handle=(Get-RequiredWindow 'saved preferences').Current.NativeWindowHandle
        foreach($name in 'Clean up/StartupTab','Hardware/TimerTab'){
            $shown=try{Wait-Until {(Select-Nav $name) -and ($tab=Find-Id ($name -split '/')[1]) -and -not $tab.Current.IsOffscreen} "$name on screen" 30}catch{$false}
            Check $shown "$name stays visible while startup preferences are locked"
        }
        $null=Wait-Until {Select-Nav 'Settings'} 'Settings while saved preferences are locked'
        $locked=try{Wait-Until {($toggle=Find-Id 'AutomaticUpdatesToggle') -and -not $toggle.Current.IsEnabled} 'the automatic download switch to lock' 30}catch{$false}
        Check ($locked -and (Toggle-State 'AutomaticUpdatesToggle') -eq 'Off') 'Automatic downloads stay off while startup preferences are locked'
    }finally{
        $hold.Dispose()
        $env:ROO_INDUSTRIES_TEST_UPDATE_READY=$null
    }
    Check ((Wait-SavedPreferences) -and (Get-RequiredWindow 'loaded preferences').Current.NativeWindowHandle -eq $handle) 'Releasing settings restores Blue, reduced effects, simple mode off and automatic downloads off in the same window'
    Check ((Get-FileHash -LiteralPath $settings).Hash -eq $original) 'Loading the saved preferences leaves the file unchanged'
    Stop-OwnedValidationApp $app $receipt
    $saved=New-RooIndustriesTemporaryPath $settings
    [IO.File]::Move($settings,$saved)
    $operations=Join-Path $data 'operations'
    $folder=Join-Path $operations ('cpu-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory -Path $folder -Force
    $journal=Join-Path $folder 'journal.json'
    $process=Get-Process -Id $PID
    Write-Json $journal @{status='applied';preview=@{identity=@{processId=$PID;creationTimeFileTimeUtc=$process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString();executablePath=$process.Path}}}
    $pointer=Join-Path $operations 'cpu-active.txt'
    $ticket=New-RooIndustriesTemporaryPath $pointer
    [IO.File]::WriteAllText($ticket,$journal,[Text.UTF8Encoding]::new($false))
    foreach($file in $saved,$ticket){[IO.File]::SetLastWriteTimeUtc($file,[DateTime]::UtcNow.AddMinutes(-1))}
    $env:ROO_INDUSTRIES_TEST_UPDATE_READY='99.0.0'
    $receipt=Start-App
    $env:ROO_INDUSTRIES_TEST_UPDATE_READY=$null
    $null=Wait-Until {Select-Nav 'Settings'} 'Settings after an interrupted first save'
    Check ((Wait-SavedPreferences) -and (Get-FileHash -LiteralPath $settings).Hash -eq $original) 'An interrupted first save restores the saved preferences and enables the theme picker'
    $null=Wait-Until {Select-Nav 'Games'} 'Games after an interrupted CPU save'
    $tab=Wait-Until {Find-Id 'ProcessesTab'} 'the Processes tab'
    Invoke-Element $tab -SelectFirst -Page 'Games'
    $offered=try{
        $section=Wait-Until {
            $window=Get-RequiredWindow 'CPU recovery'
            $window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::NameProperty,'Undo earlier CPU settings'))
        } 'the earlier CPU settings' 60
        $section.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
        Wait-Until {
            $restore=Find-Id 'CpuRestore'
            $restore.Current.IsEnabled -and $restore.Current.Name -eq ('Undo '+$process.MainModule.ModuleName)
        } 'Restore for the saved CPU selection' 60
    }catch{Write-Host $_.Exception.Message;$false}
    Check ($offered -and [IO.File]::ReadAllText($pointer) -ceq $journal) 'An interrupted CPU pointer save offers Restore for the original process'
    Stop-OwnedValidationApp $app $receipt
    New-SavedSettings
    foreach($offset in @(150,350)){
        $landed=$false
        for($attempt=1;-not $landed -and $attempt -le 3;$attempt++){
            $receipt=Start-App
            $read=Start-Read
            if(-not $read.WaitForExit(60000)){throw 'The timed Windows tweaks read did not end within 60 s'}
            $length=[int]($read.ExitTime-$read.StartTime).TotalMilliseconds
            Wait-Settled
            $read=Start-Read
            Start-Sleep -Milliseconds ([Math]::Max(0,[int]($read.StartTime.AddMilliseconds($length-$offset)-(Get-Date)).TotalMilliseconds))
            $crashes=(Get-Crashes).Count
            $stays=@(Get-LogLine '*saved launch settings stay on in the background*').Count
            $landed=-not $read.HasExited
            $app.CloseMainWindow()|Out-Null
            $null=$read.WaitForExit(60000)
            Start-Sleep -Seconds 5
            Stop-Helpers
            $alive=-not $app.HasExited
            $kept=@(Get-LogLine '*saved launch settings stay on in the background*').Count -gt $stays
            $crashed=(Get-Crashes).Count -gt $crashes
            $when=if($landed){'while the Windows tweaks read runs'}else{'after the Windows tweaks read had ended'}
            Check ($alive -and $kept -and -not $crashed) ('Attempt '+$attempt+': with saved launch settings on, the window closes '+$when+' (aimed '+$offset+' ms before a '+$length+' ms read ends), the app stays on in the background 5 s past the read (alive: '+$alive+', logged: '+$kept+') and logs no crash (crash logged: '+$crashed+')')
            @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($app.Id)")|ForEach-Object {$helpers.Add($_)}
            Stop-OwnedProcess $receipt
            $null=$app.WaitForExit(10000)
            Stop-Helpers
        }
        Check $landed ('With saved launch settings on, the window closed while the Windows tweaks read ran, aimed '+$offset+' ms before it ended, within 3 tries')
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
