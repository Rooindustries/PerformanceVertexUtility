param([Parameter(Mandatory)][string]$App)
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesPagesUi {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr process);
}
'@
[void][RooIndustriesPagesUi]::SetProcessDPIAware()
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
. (Join-Path $PSScriptRoot '..\..\..\backend\scripts\BrandCompatibility.Common.ps1')
$script:failures=[Collections.Generic.List[string]]::new()
$script:checked=0
function Wait-For([scriptblock]$Probe,[string]$What,[int]$Seconds=60){
    $deadline=[DateTime]::UtcNow.AddSeconds($Seconds)
    while([DateTime]::UtcNow -lt $deadline){$found=& $Probe;if($found){return $found};Start-Sleep -Milliseconds 200}
    throw "Timed out waiting for $What."
}
function Find([string]$Id){$script:window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))}
function Find-Name([string]$Name,$Kind=$CT::Text){@($script:window.FindAll($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$Kind)))|Where-Object {-not $_.Current.IsOffscreen})|Select-Object -First 1}
function Find-Kind($Root,$Kind){@($Root.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$Kind))|Where-Object {-not $_.Current.IsOffscreen})}
function Get-Box($Element){
    if(-not $Element){return}
    $box=$Element.Current.BoundingRectangle
    if($box.IsEmpty){return}
    [pscustomobject]@{Left=($box.Left-$script:origin)/$script:scale;Right=($box.Right-$script:origin)/$script:scale;Name=$Element.Current.Name}
}
function Assert-Edge([string]$What,[double[]]$Edges,[int]$Least=1){
    if(@($Edges).Count -lt $Least){$script:failures.Add("$What was not on screen.");return}
    $script:checked+=$Edges.Count
    $range=$Edges|Measure-Object -Minimum -Maximum
    $seen=($Edges|ForEach-Object {[Math]::Round($_,1)}|Sort-Object -Unique) -join ', '
    if($range.Maximum-$range.Minimum -gt 1){$script:failures.Add("$What does not line up: $seen")}else{Write-Output "PASS $What lines up at $seen ($($Edges.Count))"}
}
function Assert-True([string]$What,[bool]$Condition){if($Condition){$script:checked++;Write-Output "PASS $What"}else{$script:failures.Add("$What failed.")}}
function Set-Size([int]$Width,[int]$Height){
    [void][RooIndustriesPagesUi]::ShowWindow($script:handle,9)
    [void][RooIndustriesPagesUi]::SetWindowPos($script:handle,[IntPtr]::Zero,0,0,[int]($Width*$script:scale),[int]($Height*$script:scale),4)
    Start-Sleep -Seconds 1
    $script:origin=$script:window.Current.BoundingRectangle.Left
}
function Select-Element($Element){$Element.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}
function Open-Page([string]$Page){
    $Name,$tab=$Page -split '/'
    Select-Element (Wait-For {$script:window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem)))} "the $Name menu item")
    if($tab){Select-Element (Wait-For {Find $tab} "the $tab tab")}
}
function Start-App([string]$Page){
    $env:ROO_INDUSTRIES_INITIAL_NAV=$Page
    $script:process=Start-Process -FilePath $App -PassThru
    $script:window=Wait-For {$A::RootElement.FindFirst($TS::Children,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$script:process.Id),[Windows.Automation.PropertyCondition]::new($A::ClassNameProperty,'WinUIDesktopWin32WindowClass')))} 'the app window'
    $script:handle=[IntPtr]$script:window.Current.NativeWindowHandle
    $script:scale=[RooIndustriesPagesUi]::GetDpiForWindow($script:handle)/96
    $script:origin=$script:window.Current.BoundingRectangle.Left
}
function Stop-App{
    if($script:process -and -not $script:process.HasExited){[void]$script:process.CloseMainWindow();if(-not $script:process.WaitForExit(15000)){$script:process.Kill();$script:process.WaitForExit()}}
}
function Get-Saved{if(Test-Path -LiteralPath $settings){([IO.File]::ReadAllText($settings)|ConvertFrom-Json).simpleMode}}
function Get-Switch{(Wait-For {Find 'SimpleModeToggle'} 'the Advanced options switch').GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)}
function Test-Advanced([string]$When,[bool]$On){
    Assert-True "$When, Advanced options is $(if($On){'on'}else{'off'})" (([string](Get-Switch).Current.ToggleState -eq 'On') -eq $On)
    Open-Page 'Clean up'
    Wait-For {Find 'RemovalSearch'} 'the Apps tab'|Out-Null
    Start-Sleep -Milliseconds 500
    $tab=Find 'LeftoversTab'
    Assert-True "$When, the advanced Leftovers tab is $(if($On){'shown'}else{'hidden'})" (([bool]($tab -and -not $tab.Current.IsOffscreen)) -eq $On)
}
function Open-Settings{Select-Element (Wait-For {$script:window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty,'Settings'),[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem)))} 'Settings');Wait-For {Find 'SimpleModeToggle'} 'the Settings page'|Out-Null}
function Test-Settings{
    foreach($case in @{When='With no saved choice';Saved=$null;On=$false},@{When='With simple mode saved on';Saved='1';On=$false},@{When='With simple mode saved off';Saved='0';On=$true}){
        [IO.File]::WriteAllText($settings,$(if($null -ne $case.Saved){@{simpleMode=$case.Saved}|ConvertTo-Json}else{'{}'}),[Text.UTF8Encoding]::new($false))
        Start-App 'dashboard';Open-Settings
        Test-Advanced $case.When $case.On
        Assert-True "$($case.When), opening the app leaves the choice alone" ((Get-Saved) -eq $case.Saved)
        if($null -ne $case.Saved){
            Open-Settings;(Get-Switch).Toggle()
            $next=if($case.On){'1'}else{'0'}
            Wait-For {(Get-Saved) -eq $next} "simple mode $next to be saved" 10|Out-Null
            Test-Advanced "$($case.When), after using the switch" (-not $case.On)
        }
        Stop-App
    }
}
function Get-Boxes($Elements){@($Elements|ForEach-Object {Get-Box $_}|Where-Object {$_})}
function Test-Columns([string]$What,$List,[switch]$LastRight){
    $end=$List.Current.BoundingRectangle.Bottom
    $rows=@(Find-Kind $List $CT::ListItem|Where-Object {-not $LastRight -or $_.Current.BoundingRectangle.Bottom -lt $end-1}|ForEach-Object {,@(Get-Boxes (Find-Kind $_ $CT::Text))}|Where-Object {$_.Count})
    $most=($rows|ForEach-Object Count|Measure-Object -Maximum).Maximum;$full=@($rows|Where-Object {$_.Count -eq $most})
    $first=@($rows|ForEach-Object {$_[0]})
    Assert-Edge "$What titles" @($first|ForEach-Object Left) 2
    Assert-True "$What rows have titles of different length" (@($first|ForEach-Object {$_.Name.Length}|Sort-Object -Unique).Count -gt 1)
    for($index=1;$index -lt $most -and $full.Count -gt 1;$index++){
        Assert-Edge "$What column $($index+1) left" @($full|ForEach-Object {$_[$index].Left}) 2
        Assert-Edge "$What column $($index+1) right" @($full|ForEach-Object {$_[$index].Right}) 2
    }
    if($LastRight){Assert-Edge "$What last column right" @($rows|ForEach-Object {$_[-1].Right}) 2}
}
function Invoke-Element($Element){$Element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
function Get-AppScripts{@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($script:process.Id) AND Name='powershell.exe'"|ForEach-Object ProcessId)}
function Start-HeldReview([string]$Id){
    Open-Page 'Hardware/TimerTab';Wait-For {(Find $Id) -and (Find $Id).Current.IsEnabled} $Id 120|Out-Null
    $before=Get-AppScripts
    Invoke-Element (Find $Id)
    $started=Wait-For {Get-AppScripts|Where-Object {$_ -notin $before}} "the $Id script" 20
    foreach($number in $started){
        $held=Get-Process -Id $number
        if([RooIndustriesPagesUi]::NtSuspendProcess($held.Handle) -ne 0){throw "The $Id script could not be held."}
        $held
    }
}
function Complete-HeldReview($Held){
    foreach($review in $Held){if([RooIndustriesPagesUi]::NtResumeProcess($review.Handle) -ne 0){throw 'The held review could not be resumed.'}}
    foreach($review in $Held){if(-not $review.WaitForExit(40000)){throw 'The held review did not finish.'}}
    Start-Sleep -Seconds 3
}
function Test-LeaveReview{
    foreach($case in @{Id='TimerReview';Title='Run the timer test?'},@{Id='ShaderReview';Title='Check the shader cache?'}){
        foreach($back in $false,$true){
            $held=Start-HeldReview $case.Id
            try{
                Open-Page 'Tools';Wait-For {Find 'RefreshTools'} 'the Tools page'|Out-Null
                if($back){Open-Page 'Hardware/TimerTab';Wait-For {Find $case.Id} 'the timer page'|Out-Null}
            }finally{Complete-HeldReview $held}
            $asked=@(Find-Name $case.Title).Count
            Assert-True "Leaving during $($case.Id) asks nothing $(if($back){'after coming back'}else{'over another page'})" (-not $asked)
            if($asked){Invoke-Element @(Find-Name 'Cancel' $CT::Button)[0];Wait-For {-not @(Find-Name 'Cancel' $CT::Button).Count} 'the approval to close'|Out-Null}
            if($back){Assert-True "Nothing is left on the page after leaving $($case.Id) and coming back" (-not (Find 'StutterStatus'))}
        }
        Open-Page 'Clean up/RemovalTab';Wait-For {(Find 'RemovalRefresh').Current.IsEnabled} 'the app list' 120|Out-Null
        if(-not (Find 'RemovalApply')){
            Wait-For {$list=Find 'RemovalApps';$list -and (Find-Kind $list $CT::ListItem).Count} 'the apps'|Out-Null
            (Find-Kind (Find 'RemovalApps') $CT::ListItem)[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
            Invoke-Element (Wait-For {$found=Find 'RemovalPreview';if($found -and $found.Current.IsEnabled){$found}} 'the removal review button')
        }
        Wait-For {(Find 'RemovalApply') -and (Find 'RemovalApply').Current.IsEnabled} 'the reviewed removal' 120|Out-Null
        $held=Start-HeldReview $case.Id
        try{
            Open-Page 'Clean up/RemovalTab'
            Invoke-Element (Wait-For {$found=Find 'RemovalApply';if($found -and $found.Current.IsEnabled){$found}} 'the reviewed removal')
            Wait-For {@(Find-Name 'Cancel' $CT::Button).Count} 'the removal question'|Out-Null
        }finally{Complete-HeldReview $held}
        Assert-True "The app stays open when $($case.Id) ends behind the removal question" (-not $script:process.HasExited)
        if($script:process.HasExited){return}
        Assert-True "$($case.Id) asks nothing over the removal question" (-not @(Find-Name $case.Title).Count)
        Invoke-Element @(Find-Name 'Cancel' $CT::Button)[0];Wait-For {-not @(Find-Name 'Cancel' $CT::Button).Count} 'the removal question to close'|Out-Null
        Open-Page 'Hardware/TimerTab';Wait-For {(Find $case.Id) -and (Find $case.Id).Current.IsEnabled} $case.Id|Out-Null
        Assert-True "Nothing ran after leaving during $($case.Id)" (-not (Find 'StutterStatus'))
    }
}
function Test-Pages([int]$Width){
    $left=@();$right=@()
    Open-Page 'Clean up/RemovalTab';Wait-For {(Find 'RemovalRefresh').Current.IsEnabled} 'the app list' 120|Out-Null
    $left+=(Get-Box (Find 'RemovalSearch')).Left;$left+=(Get-Box (Find 'RemovalApps')).Left;$right+=(Get-Box (Find 'RemovalRefresh')).Right
    $list=Find 'RemovalApps';Test-Columns "Apps at $Width" $list
    if(-not (Find 'RemovalReviewScroller')){Assert-True "Apps at $Width use the full width until one is picked" ([Math]::Abs((Get-Box (Find-Kind $list $CT::ListItem)[0]).Right-(Get-Box (Find 'RemovalRefresh')).Right) -le 8)}
    Assert-True "Apps at $Width offer Review before Remove" ((Find 'RemovalPreview') -and -not (Find 'RemovalApply'))
    $row=(Find-Kind $list $CT::ListItem)[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
    $row.AddToSelection();Wait-For {(Find 'RemovalSelection') -and (Find 'RemovalSelection').Current.Name -eq '1 selected'} 'the picked app'|Out-Null
    $apart=try{Wait-For {$review=Get-Box (Find 'RemovalReviewScroller');$rights=@(Get-Boxes (Find-Kind (Find 'RemovalApps') $CT::ListItem)|ForEach-Object Right);$review -and $rights.Count -and ($rights|Measure-Object -Maximum).Maximum -lt $review.Left} 'the review beside the apps' 10}catch{$false}
    Assert-True "Apps at $Width make room for the review once one is picked" $apart
    $row.RemoveFromSelection()
    Select-Element (Find 'LeftoversTab');Wait-For {(Find 'AppsCleanupSearchBox') -and -not (Find 'AppsCleanupSearchBox').Current.IsOffscreen} 'the Leftovers tab'|Out-Null
    $search=Get-Box (Find 'AppsCleanupSearchBox');$left+=$search.Left;$right+=$search.Right
    Test-Columns "Leftovers at $Width" (Find 'AppsCleanupInstalledAppsList') -LastRight
    Assert-True "Leftovers at $Width use the full width until one is picked" ([Math]::Abs((Get-Box (Find-Kind (Find 'AppsCleanupInstalledAppsList') $CT::ListItem)[0]).Right-$search.Right) -le 8)
    Assert-True "Leftovers at $Width shows at least four apps" ((Find 'AppsCleanupInstalledAppsList').Current.BoundingRectangle.Height/$script:scale -ge 200)
    Select-Element (Find 'RemovalTab')
    Open-Page 'Clean up/StartupTab';$left+=(Get-Box (Wait-For {Find-Name 'Background apps using the most RAM'} 'the background apps' 120)).Left
    $rows=Wait-For {$found=Find 'StartupApps';if($found -and @(Find-Kind $found $CT::ListItem).Count -gt 1){$found}} 'the background app rows'
    $left+=(Get-Box $rows).Left;Test-Columns "Startup at $Width" $rows -LastRight
    Open-Page 'Hardware/GraphicsTab';Wait-For {(Find 'DriversRefresh') -and (Find 'DriversRefresh').Current.IsEnabled} 'the hardware details' 120|Out-Null
    $left+=(Get-Box (Find-Name 'This PC')).Left;$left+=(Get-Box (Find-Name 'Network')).Left;$right+=(Get-Box (Find 'DriversRefresh')).Right
    Assert-Edge "Hardware labels at $Width" @(Get-Boxes @((Find-Name 'System'),(Find-Name 'Processor'),(Find-Name 'Graphics'))|ForEach-Object Left) 3
    Open-Page 'Hardware/MemoryTab';$memory=Get-Box (Wait-For {Find-Name 'Memory usage'} 'the memory details' 120);$left+=$memory.Left;$right+=$memory.Right
    $scroll=@(Find-Kind $script:window $CT::Pane|ForEach-Object {$pattern=$null;if($_.TryGetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern,[ref]$pattern) -and $pattern.Current.VerticallyScrollable){$pattern}})[0]
    if($scroll){$scroll.SetScrollPercent(-1,100);Start-Sleep -Seconds 1}
    $tools=@(Get-Boxes @((Find-Name 'LatencyMon'),(Find-Name 'HWiNFO'),(Find-Name 'UnparkCPU'))|ForEach-Object Left)
    Assert-True "Memory at $Width names all three tools" ($tools.Count -eq 3)
    Assert-Edge "Memory tool names at $Width" $tools 3
    if($scroll){$scroll.SetScrollPercent(-1,0)}
    Open-Page 'Hardware/TimerTab';$left+=(Get-Box (Wait-For {Find-Name 'Timer test'} 'the timer page' 120)).Left
    $buttons=Get-Boxes @((Find 'TimerReview'),(Find 'ShaderReview'));Assert-Edge "Timer buttons at $Width left" @($buttons|ForEach-Object Left) 2;$right+=@($buttons|ForEach-Object Right)
    Assert-True "Undo at $Width is hidden with nothing to undo" (-not (Find 'ShaderUndo'))
    foreach($id in 'TimerReview','ShaderReview'){
        Wait-For {(Find $id).Current.IsEnabled} $id|Out-Null
        (Find $id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        $cancel=Wait-For {@(Find-Name 'Cancel' $CT::Button)|Select-Object -First 1} "the $id approval" 60
        Assert-True "$id at $Width asks before it runs" $true
        $cancel.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        Wait-For {-not @(Find-Name 'Cancel' $CT::Button).Count} 'the approval to close'|Out-Null
        $idle=try{Wait-For {-not (Find 'StutterStatus')} 'the timer page to settle' 5}catch{$false}
        Assert-True "$id at $Width does nothing after Cancel" $idle
        $focused=try{Wait-For {$A::FocusedElement.Current.AutomationId -eq $id} "the focus on $id" 5}catch{$false}
        Assert-True "$id at $Width has the focus again after Cancel" $focused
    }
    Open-Page 'Tools';Wait-For {(Find 'RefreshTools') -and (Find 'RefreshTools').Current.IsEnabled} 'the tool list' 120|Out-Null
    $left+=(Get-Box (Find-Name 'Tools')).Left;$left+=(Get-Box (Find 'ToolSearch')).Left;$right+=(Get-Box (Find 'RefreshTools')).Right
    $grid=Wait-For {$found=Find 'ToolGrid';if($found -and (Find-Kind $found $CT::ListItem).Count -gt 2){$found}} 'the tools'
    $buttons=Get-Boxes (Find-Kind $grid $CT::Button)
    Assert-Edge "Tool buttons at $Width left" @($buttons|ForEach-Object Left) 3;$right+=@($buttons|ForEach-Object Right)
    $names=@(Find-Kind $grid $CT::ListItem|ForEach-Object {(Find-Kind $_ $CT::Text)[0]})
    Assert-Edge "Tool names at $Width" @(Get-Boxes $names|ForEach-Object Left) 3
    Assert-True "Tool rows at $Width are read out by name" (-not @(Find-Kind $grid $CT::ListItem|Where-Object {$_.Current.Name -like '*ViewModels*'}).Count)
    Open-Page 'Hardware/BiosTab';Wait-For {Find 'FirmwareExperimental'} 'the BIOS page'|Out-Null
    Wait-For {-not @(Find-Name ('Reading motherboard details'+[char]0x2026)).Count} 'the motherboard details' 60|Out-Null
    Assert-True "BIOS at $Width shows no script error" (-not @(Find-Kind $script:window $CT::Text|Where-Object {$_.Current.Name -match 'inspection exited|null-valued'}).Count)
    $load=Wait-For {$found=Find 'LoadFirmwareSettings';if($found -and $found.Current.Name -eq 'Download tool (560 MB) and load BIOS'){$found}} 'the BIOS download button'
    $unread=@(Find-Name "Couldn't read your motherboard details").Count -gt 0
    Assert-True "BIOS at $Width offers the download only when the motherboard was read" ($load.Current.IsEnabled -ne $unread)
    Open-Page 'Report a bug';$left+=(Get-Box (Wait-For {Find-Name 'Your PC'} 'the bug report')).Left
    Open-Settings;$left+=(Get-Box (Find-Name 'Settings')).Left;$left+=(Get-Box (Find-Name 'Theme')).Left
    $switches=Get-Boxes @((Find 'SimpleModeToggle'),(Find 'EffectsToggle'),(Find 'AutomaticUpdatesToggle'),(Find 'ThemePicker'))
    if(-not (Find 'UpdateNotesText')){
        $toggle=Find 'AutomaticUpdatesToggle';$status=Find 'UpdateStatusText'
        Assert-True "Settings at $Width has the update switch and the update status" ([bool]($toggle -and $status))
        $gap=($toggle.Current.BoundingRectangle.Top-$status.Current.BoundingRectangle.Bottom)/$script:scale
        Assert-True "Settings at $Width has no empty line under the update status ($([Math]::Round($gap)) px)" ($gap -le 24)
    }
    Assert-Edge "Settings controls at $Width" @($switches|ForEach-Object Right) 3
    Assert-Edge "Page left edge at $Width" $left 14
    Assert-Edge "Page right edge at $Width" $right 8
}
$running=@(Get-Process RooIndustries.OptimizationSuite.App -ErrorAction SilentlyContinue)
if($running.Count){throw 'Close the app before running this check.'}
$nav=$env:ROO_INDUSTRIES_INITIAL_NAV
$settings=$null
try{
    Start-App 'dashboard';Stop-App
    $dataRoot=Get-RooIndustriesLocalDataRoot
    [void][IO.Directory]::CreateDirectory($dataRoot)
    $path=Join-Path $dataRoot 'settings.json'
    $existed=Test-Path -LiteralPath $path
    if($existed){$before=[IO.File]::ReadAllBytes($path)}
    $settings=$path
    Test-Settings
    [IO.File]::WriteAllText($settings,'{"simpleMode":"0"}',[Text.UTF8Encoding]::new($false))
    Start-App 'uninstall'
    foreach($size in @(1366,768),@(760,768)){Set-Size $size[0] $size[1];Test-Pages $size[0]}
    Test-LeaveReview
}finally{
    Stop-App
    $env:ROO_INDUSTRIES_INITIAL_NAV=$nav
    if($settings){if($existed){[IO.File]::WriteAllBytes($settings,$before)}else{Remove-Item -LiteralPath $settings -Force -ErrorAction SilentlyContinue}}
}
if($failures.Count){throw ($failures -join [Environment]::NewLine)}
"Page checks passed: $checked."
