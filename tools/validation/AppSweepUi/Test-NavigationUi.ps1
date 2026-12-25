param([Parameter(Mandatory)][string]$App,[ValidateSet('all','moves','edges','layout','review')][string]$Part='all')
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
. (Join-Path $PSScriptRoot '..\..\..\backend\scripts\BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'WindowsReviewSteps.ps1')
$ErrorActionPreference='Stop'
$dataRoot=Get-RooIndustriesLocalDataRoot
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms,System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class NavigationWindow {
    public struct Point { public int X, Y; }
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int x, int y, uint data, UIntPtr extra);
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr process);
    public static void Click(int x, int y) { SetCursorPos(x, y); mouse_event(2, 0, 0, 0, UIntPtr.Zero); mouse_event(4, 0, 0, 0, UIntPtr.Zero); }
    static int Gap(int one, int two) { int sum = 0; for (int shift = 0; shift < 24; shift += 8) sum += Math.Abs((one >> shift & 255) - (two >> shift & 255)); return sum; }
    public static string[] IdleLines(Bitmap bitmap, bool toEnd) {
        int width = bitmap.Width, height = bitmap.Height; var pixels = new int[width * height];
        var data = bitmap.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try { Marshal.Copy(data.Scan0, pixels, 0, pixels.Length); } finally { bitmap.UnlockBits(data); }
        Func<int, int, bool> thin = (x, y) => Gap(pixels[y * width + x], pixels[(y - 2) * width + x]) > 12 && Gap(pixels[y * width + x], pixels[(y + 2) * width + x]) > 12;
        var lines = new List<Rectangle>();
        for (int y = 8; y < height - 8; y++) for (int x = 0, start = 0; x <= width; x++) {
            if (x < width && thin(x, y)) continue;
            int from = start, length = x - start; start = x + 1;
            if (length < 150) continue;
            bool box = false;
            foreach (int row in new[] { y - 7, y + 7 }) for (int side = Math.Max(1, from - 12); side <= from + 1; side++) if (Gap(pixels[row * width + side], pixels[row * width + side - 1]) > 12) box = true;
            if (!box && (lines.Count == 0 || y - lines[lines.Count - 1].Y > 2)) lines.Add(new Rectangle(from, y, length, 1));
        }
        var idle = new List<string>();
        foreach (var line in lines) {
            int below = line.Y + 3; bool ink = false;
            for (; below < height - 2 && !ink; below++) for (int x = line.X; x < line.Right && !ink; x++) ink = Gap(pixels[below * width + x], pixels[(below - 2) * width + x]) > 12;
            if (!ink ? toEnd : lines.Exists(next => next.Y > line.Y && next.Y - below <= 2 && next.Y >= below - 3 && next.X < line.Right && next.Right > line.X)) idle.Add(line.Y + " px down");
        }
        return idle.ToArray();
    }
    public static int ClientWidth(IntPtr window) { Rect rect; GetClientRect(window, out rect); return rect.Right; }
    public static int ClientRight(IntPtr window) { Rect rect; GetClientRect(window, out rect); var point = new Point { X = rect.Right }; ClientToScreen(window, ref point); return point.X; }
}
'@
[void][NavigationWindow]::SetProcessDPIAware()
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
$selection=[Windows.Automation.SelectionItemPattern]::Pattern
$plain='Home','Windows','Games','Tools','Undo','Report a bug','Settings'
$markers=@{Home='DashboardRefresh';Windows='WindowsTweaksRefresh';Games='GamesTab';Tools='ToolSearch';Settings='SimpleModeToggle'}
$groups=[ordered]@{'Clean up'=@('RemovalTab','LeftoversTab','StartupTab');'Hardware'=@('GraphicsTab','MemoryTab','BiosTab','TimerTab')}
$hidden='LeftoversTab','StartupTab','TimerTab'
$bars=@{'Clean up'='CleanupTabs';'Hardware'='HardwareTabs'}
$script:failures=[Collections.Generic.List[string]]::new();$script:checked=0;$clock=[Diagnostics.Stopwatch]::StartNew()
function Check([string]$What,[bool]$Passed){$script:checked++;if($Passed){Write-Output (("ok   {0,4:n0}s " -f $clock.Elapsed.TotalSeconds)+$What)}else{$script:failures.Add($What);Write-Output (("FAIL {0,4:n0}s " -f $clock.Elapsed.TotalSeconds)+$What)}}
function Complete-Checks{
    Write-Output "$($script:checked) checks, $($script:failures.Count) failed"
    if($script:failures.Count){$script:failures;exit 1}
}
function Test-Soon([scriptblock]$Probe,[double]$Seconds=20){
    $deadline=[DateTime]::UtcNow.AddSeconds($Seconds)
    do{try{if(& $Probe){return $true}}catch [Windows.Automation.ElementNotAvailableException]{Write-Verbose 'The page changed while it was read.'};Start-Sleep -Milliseconds 100}while([DateTime]::UtcNow -lt $deadline)
    $false
}
function New-Is($Property,$Value){[Windows.Automation.PropertyCondition]::new($Property,$Value)}
function Find([string]$Id){$script:window.FindFirst($TS::Descendants,(New-Is $A::AutomationIdProperty $Id))}
function Find-Kind($Root,$Kind){@($Root.FindAll($TS::Descendants,(New-Is $A::ControlTypeProperty $Kind)))}
function Test-Title([string]$Name){@($script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty $Name))|Where-Object {$_.GetCurrentPropertyValue($A::HeadingLevelProperty) -eq [Windows.Automation.AutomationHeadingLevel]::Level1 -and -not $_.Current.IsOffscreen}).Count -eq 1}
function Test-Shown([string]$Id){$found=Find $Id;[bool]($found -and -not $found.Current.IsOffscreen)}
function Get-Item([string]$Name){if($nav=Find 'Nav'){$nav.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new((New-Is $A::NameProperty $Name),(New-Is $A::ControlTypeProperty $CT::ListItem)))}}
function Select-Element($Element){$Element.GetCurrentPattern($selection).Select()}
function Test-Selected($Element){[bool]($Element -and $Element.GetCurrentPattern($selection).Current.IsSelected)}
function Open-Page([string]$Name){Select-Element (Get-Item $Name)}
function Test-Loaded{-not (@($script:window.FindAll($TS::Descendants,(New-Is $A::ClassNameProperty 'Microsoft.UI.Xaml.Controls.ProgressRing')))|Where-Object {$_.Current.Name -like 'Busy*' -and -not $_.Current.IsOffscreen})}
function Test-NoTabs{-not (Find 'TabsTitle') -and -not (Find 'CleanupTabs') -and -not (Find 'HardwareTabs') -and -not (Find 'ShowAdvancedTabs')}
function Test-Plain([string]$Name){(Test-Selected (Get-Item $Name)) -and (Test-NoTabs) -and (-not $markers[$Name] -or (Find $markers[$Name]))}
function Test-Advanced{($box=Find 'ShowAdvancedTabs') -and $box.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq [Windows.Automation.ToggleState]::On}
function Test-Strip([string]$Group,[string]$Tab){
    if($Group -eq 'Hardware' -or (Test-Advanced)){return (Test-Shown $bars[$Group]) -and (Test-Selected (Find $Tab))}
    $Tab -eq 'RemovalTab' -and -not (Find $bars[$Group]) -and (Test-Shown 'RemovalSearch')
}
function Test-Tab([string]$Group,[string]$Tab){(Test-Selected (Get-Item $Group)) -and (Find 'TabsTitle').Current.Name -eq $Group -and (Test-Strip $Group $Tab) -and -not (Find $bars[$(if($Group -eq 'Hardware'){'Clean up'}else{'Hardware'})])}
function Set-Advanced([bool]$On){
    if((Test-Advanced) -ne $On){(Find 'ShowAdvancedTabs').GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()}
}
function Get-Box($Element){
    $box=$Element.Current.BoundingRectangle
    if(-not $box.IsEmpty){[pscustomobject]@{Left=$box.Left/$script:scale;Right=$box.Right/$script:scale;Top=$box.Top/$script:scale;Bottom=$box.Bottom/$script:scale}}
}
function Check-Edge([string]$What,[double[]]$Edges){
    $range=$Edges|Measure-Object -Minimum -Maximum
    $seen=($Edges|ForEach-Object {[Math]::Round($_,1)}|Sort-Object -Unique) -join ', '
    Check "$What ($seen)" ($Edges.Count -gt 1 -and $range.Maximum-$range.Minimum -le 1)
}
function Get-PageLeft([double]$Below,[double]$From){
    $lefts=@(foreach($kind in $CT::Text,$CT::Button,$CT::Edit,$CT::ComboBox){foreach($element in Find-Kind $script:window $kind){
        if($element.Current.IsOffscreen){continue}
        $box=Get-Box $element
        if($box -and $box.Top -ge $Below -and $box.Left -ge $From){$box.Left}
    }})
    if($lefts){($lefts|Measure-Object -Minimum).Minimum}
}
function Set-Size([int]$Width,[int]$Height){
    [void][NavigationWindow]::ShowWindow($script:handle,9)
    [void][NavigationWindow]::SetWindowPos($script:handle,[IntPtr]::Zero,0,0,[int]($Width*$script:scale),[int]($Height*$script:scale),4)
    Start-Sleep -Milliseconds 700
    $script:right=[NavigationWindow]::ClientRight($script:handle)/$script:scale
}
function Set-Inside([int]$Width,[int]$Height){
    Set-Size $Width $Height
    Set-Size ([int](2*$Width-[NavigationWindow]::ClientWidth($script:handle)/$script:scale)) $Height
}
function Start-Window([string]$Page){
    $env:ROO_INDUSTRIES_INITIAL_NAV=$Page
    $script:process=Start-Process -FilePath $App -PassThru
    if(-not (Test-Soon {$script:window=$A::RootElement.FindFirst($TS::Children,[Windows.Automation.AndCondition]::new((New-Is $A::ProcessIdProperty $script:process.Id),(New-Is $A::ClassNameProperty 'WinUIDesktopWin32WindowClass')));$script:window -and (Get-Item 'Home')} 60)){throw 'The app window did not open.'}
    $script:handle=[IntPtr]$script:window.Current.NativeWindowHandle
    $script:scale=[NavigationWindow]::GetDpiForWindow($script:handle)/96
}
function Click-Element($Element,[int]$Times=1){
    [void][NavigationWindow]::SetForegroundWindow($script:handle)
    $script:still=[Windows.Rect]::Empty;$script:calm=0
    [void](Test-Soon {$last=$script:still;$script:still=$Element.Current.BoundingRectangle;if($script:still -eq $last){$script:calm++}else{$script:calm=0};$script:calm -ge 5} 10)
    $box=$Element.Current.BoundingRectangle
    foreach($press in 1..$Times){[NavigationWindow]::Click([int]($box.Left+$box.Width/2),[int]($box.Top+$box.Height/2))}
}
function Find-Back{$found=Find 'WindowsTweaksBack';if($found -and -not $found.Current.IsOffscreen){$found}}
function Get-Status{$found=Find 'WindowsTweaksStatus';if($found){$found.Current.Name}}
function Wait-Preset{Test-Soon {$script:preset=Find 'HomePreset';$script:preset -and $script:preset.Current.IsEnabled -and -not $script:preset.Current.IsOffscreen} 60}
function Test-PresetReview{(Test-Selected (Get-Item 'Windows')) -and (Find-Back) -and (Get-Status) -match '^\d+ changes? ready to review$'}
function Close-Review{if($back=Find-Back){$back.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke();[void](Test-Soon {-not (Find-Back)})}}
function Get-ProfileName{
    $box=$script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty 'Show advanced'))|Where-Object {-not $_.Current.IsOffscreen}|Select-Object -First 1
    if(-not $box){return}
    $toggle=$box.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    $on=$toggle.Current.ToggleState -eq 'On'
    if(-not $on){$toggle.Toggle()}
    $name=$null
    if(Test-Soon {Find 'WindowsTweaksProfileTools'} 10){
        $tools=(Find 'WindowsTweaksProfileTools').GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        $tools.Expand()
        if(Test-Soon {Find 'WindowsTweaksProfileName'} 10){$name=(Find 'WindowsTweaksProfileName').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value}
        $tools.Collapse()
    }
    if(-not $on){$toggle.Toggle()}
    $name
}
function Start-HeldHome{
    foreach($attempt in 1..3){
        Start-Window 'dashboard'
        if(Test-Soon {
            $read=Get-CimInstance Win32_Process -Filter "ParentProcessId=$($script:process.Id) AND CommandLine LIKE '%tweak-status%'"|Select-Object -First 1
            if(-not $read){return $false}
            try{$script:held=[Diagnostics.Process]::GetProcessById($read.ProcessId);[NavigationWindow]::NtSuspendProcess($script:held.Handle) -eq 0 -and -not $script:held.HasExited}
            catch [ArgumentException],[InvalidOperationException],[ComponentModel.Win32Exception]{$false}
        } 15){return $true}
        Stop-Window
    }
    $script:held=$null
    Start-Window 'dashboard'
    $false
}
function Resume-Read{
    if($script:held){if(-not $script:held.HasExited){[void][NavigationWindow]::NtResumeProcess($script:held.Handle)};$script:held=$null}
}
function Stop-Window{
    if($script:process -and -not $script:process.HasExited){[void]$script:process.CloseMainWindow();if(-not $script:process.WaitForExit(15000)){$script:process.Kill();$script:process.WaitForExit()}}
    $script:process=$null
}
function Get-Texts($Root=$script:window){@(Find-Kind $Root $CT::Text|Where-Object {-not $_.Current.IsOffscreen})}
function Find-Text([string[]]$Like){@(Get-Texts|ForEach-Object {$_.Current.Name}|Where-Object {$name=$_;@($Like|Where-Object {$name -like $_}).Count})}
function Get-InkMiddle($Bitmap,[int]$From,[int]$To){
    $back=$Bitmap.GetPixel($From,0)
    $rows=@(foreach($y in 0..($Bitmap.Height-1)){foreach($x in $From..($To-1)){$pixel=$Bitmap.GetPixel($x,$y);if([Math]::Abs($pixel.R-$back.R)+[Math]::Abs($pixel.G-$back.G)+[Math]::Abs($pixel.B-$back.B) -gt 90){$y;break}}})
    if($rows.Count){($rows[0]+$rows[-1])/2}
}
function Get-CheckBoxOffset($Element){
    [void][NavigationWindow]::SetForegroundWindow($script:handle);[void][NavigationWindow]::SetCursorPos(0,0);Start-Sleep -Milliseconds 500
    $box=$Element.Current.BoundingRectangle;$bitmap=[Drawing.Bitmap]::new([int]$box.Width,[int]$box.Height);$canvas=[Drawing.Graphics]::FromImage($bitmap)
    try{
        $canvas.CopyFromScreen([int]$box.Left,[int]$box.Top,0,0,$bitmap.Size)
        $mark=Get-InkMiddle $bitmap 0 ([int](21*$script:scale));$label=Get-InkMiddle $bitmap ([int](25*$script:scale)) $bitmap.Width
        if($null -ne $mark -and $null -ne $label){[Math]::Abs($mark-$label)/$script:scale}else{99}
    }finally{$canvas.Dispose();$bitmap.Dispose()}
}
function Find-Menu{'MenuButton','TogglePaneButton'|ForEach-Object {Find $_}|Where-Object {$_ -and -not $_.Current.IsOffscreen}|Select-Object -First 1}
function Find-Heading([string]$Name){$script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty $Name))|Where-Object {$_.GetCurrentPropertyValue($A::HeadingLevelProperty) -eq [Windows.Automation.AutomationHeadingLevel]::Level1 -and -not $_.Current.IsOffscreen}|Select-Object -First 1}
function Check-MenuButton([string]$Name){
    $title=Find-Heading $Name
    $menu=Find-Menu
    $space=$level=99
    if($title -and $menu){$button=Get-Box $menu;$line=Get-Box $title;$space=$line.Left-$button.Right;$level=[Math]::Abs(($line.Top+$line.Bottom-$button.Top-$button.Bottom)/2)}
    Check "700 wide: the menu button is beside the title of $Name ($([Math]::Round($space)) px apart, $([Math]::Round($level)) px off)" ($space -ge 8 -and $space -le 40 -and $level -le 2)
}
function Check-ActionBar([string]$Heading,[string]$Button){foreach($width in 719,720,1366){
    Set-Inside $width 900
    Check "$width inside: the menu button is beside $Heading only under 720" ((Test-Shown 'MenuButton') -eq ($width -lt 720))
    $line=Get-Box (Find-Heading $Heading)
    Check-Edge "$width inside: the bottom bar starts where the page does under $Heading" @($line.Left,(Get-Box (Find 'WindowsTweaksStatus')).Left)
    Check-Edge "$width inside: the bottom bar ends where the page does under $Heading" @(($script:right-32),(Get-Box (Find $Button)).Right)
}}
function Get-EdgeColor($Element,[switch]$Right){
    [void][NavigationWindow]::SetForegroundWindow($script:handle);[void][NavigationWindow]::SetCursorPos(0,0);Start-Sleep -Milliseconds 500
    $box=$Element.Current.BoundingRectangle;$bitmap=[Drawing.Bitmap]::new(1,1);$canvas=[Drawing.Graphics]::FromImage($bitmap)
    try{$canvas.CopyFromScreen([int]$(if($Right){$box.Right-1}else{$box.Left}),[int]($box.Top+20*$script:scale),0,0,$bitmap.Size);$bitmap.GetPixel(0,0)}finally{$canvas.Dispose();$bitmap.Dispose()}
}
function Test-SameColor($First,$Second){[Math]::Abs($First.R-$Second.R)+[Math]::Abs($First.G-$Second.G)+[Math]::Abs($First.B-$Second.B) -le 6}
function Get-IdleLines([string]$Heading,[switch]$ToEnd){
    foreach($look in 1..5){
        [void][NavigationWindow]::SetForegroundWindow($script:handle);[void][NavigationWindow]::SetCursorPos(0,0);Start-Sleep -Milliseconds 500
        $rect=[NavigationWindow+Rect]::new();$corner=[NavigationWindow+Point]::new();[void][NavigationWindow]::GetClientRect($script:handle,[ref]$rect);[void][NavigationWindow]::ClientToScreen($script:handle,[ref]$corner)
        $title=(Find-Heading $Heading).Current.BoundingRectangle;$left=[int]$title.Left-14;$top=[int]$title.Bottom
        $bitmap=[Drawing.Bitmap]::new($corner.X+$rect.Right-$left-14,$corner.Y+$rect.Bottom-$top-2);$canvas=[Drawing.Graphics]::FromImage($bitmap)
        try{$canvas.CopyFromScreen($left,$top,0,0,$bitmap.Size);$lines=@([NavigationWindow]::IdleLines($bitmap,[bool]$ToEnd))}finally{$canvas.Dispose();$bitmap.Dispose()}
        if(-not $lines.Count){return}
    }
    $lines
}
function Set-Scroll($Element,[double]$Percent){
    $walker=[Windows.Automation.TreeWalker]::ControlViewWalker;$scroll=$null
    while(($Element=$walker.GetParent($Element)) -and -not ($Element.TryGetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern,[ref]$scroll) -and $scroll.Current.VerticallyScrollable)){}
    if($Element){$scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll,$Percent);Start-Sleep -Milliseconds 200}
}
function Get-Focused{$A::FocusedElement.Current.AutomationId}
function Get-CoreChoice([string]$Read){
    $script=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\backend\scripts\BackgroundPlacement.Common.ps1'));$original=[IO.File]::ReadAllBytes($script)
    try{
        [IO.File]::AppendAllText($script,"`r`nfunction Read-RooIndustriesBackgroundPlacement { $Read }`r`n")
        Start-Window 'profiles';Set-Size 1366 768
        [void](Test-Soon {Find 'BackgroundTab'} 60);Select-Element (Find 'BackgroundTab');[void](Test-Soon {($found=Find 'BackgroundPriorityPreset') -and $found.Current.IsEnabled} 90)
        $preset=Find 'BackgroundPriorityPreset';$open=$preset.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern);$open.Expand();Start-Sleep -Milliseconds 700
        $choice=@(Find-Kind $preset $CT::ListItem)[-1].Current;$name=$choice.Name;$usable=$choice.IsEnabled;$open.Collapse();Start-Sleep -Milliseconds 700
        [pscustomobject]@{Lacks=$name -like '*Not available here';Usable=$usable;Reason=(Find-Text "Couldn't read*",'*CPU topology*','This CPU has*') -join ' | '}
    }finally{Stop-Window;[IO.File]::WriteAllBytes($script,$original)}
}
function Test-CoreReads{
    $seen=Get-CoreChoice "throw 'Access is denied (test).'"
    Check "A failed CPU read shows its reason ($($seen.Reason))" ($seen.Reason -like '*Access is denied (test).' -and -not $seen.Lacks -and -not $seen.Usable)
    $seen=Get-CoreChoice 'Get-RooIndustriesBackgroundPlacement -Topology @()'
    Check "An incomplete CPU read shows its reason ($($seen.Reason))" ($seen.Reason -and -not $seen.Lacks -and -not $seen.Usable)
    $seen=Get-CoreChoice 'Get-RooIndustriesBackgroundPlacement -Topology @([pscustomobject]@{group=0;logicalProcessorIndex=0;efficiencyClass=0;lastLevelCacheIndex=0})'
    Check "A CPU without the feature says so at the choice only ($($seen.Reason))" ($seen.Lacks -and -not $seen.Reason -and -not $seen.Usable)
}
function Test-TabKeys([string]$Name,[string[]]$Tabs){
    Set-Size 520 900
    [void](Test-Soon {[void][NavigationWindow]::SetForegroundWindow($script:handle);Click-Element (Find $Tabs[0]);(Get-Focused) -eq $Tabs[0]} 10)
    foreach($step in @('{END}',$Tabs[-1]),@('{RIGHT}',$Tabs[-1]),@('{LEFT}',$Tabs[-2]),@('{HOME}',$Tabs[0]),@('{LEFT}',$Tabs[0])+@($Tabs[1..9]|ForEach-Object {,@('{RIGHT}',$_)})){
        [Windows.Forms.SendKeys]::SendWait($step[0]);$want=$step[1]
        $there=Test-Soon {(Get-Focused) -eq $want} 5
        Check "520 wide: $($step[0]) goes to $want on $Name ($(Get-Focused))" ($there -and -not $script:process.HasExited)
    }
}
function Test-TabNames{
    Set-Size 1366 900;Open-Page 'Clean up';[void](Test-Soon {Find 'ShowAdvancedTabs'} 60);Set-Advanced $true
    foreach($page in @(@('Games','GamesTab','ProcessesTab','BackgroundTab'),@(@('Clean up')+$groups['Clean up']),@(@('Hardware')+$groups['Hardware']))){
        $name,$tabs=$page
        Set-Size 1900 900;Open-Page $name;[void](Test-Soon {Test-Shown $tabs[-1]} 60)
        $whole=@{};foreach($tab in $tabs){$box=Get-Box (Find $tab);$whole[$tab]=$box.Right-$box.Left}
        foreach($width in 1366,520){
            Set-Size $width 900
            $cut=@(foreach($tab in $tabs){$found=Find $tab;$box=Get-Box $found;if($found.Current.IsOffscreen -or -not $box -or $box.Right-$box.Left -lt $whole[$tab]-1 -or $box.Right -gt $script:right-31){"$($found.Current.Name) $([Math]::Round($box.Right-$box.Left)) of $([Math]::Round($whole[$tab]))"}})
            Check "$width wide: every tab name on $name is whole ($($cut -join ', '))" (-not $cut.Count)
        }
        Test-TabKeys $name $tabs
        if($name -eq 'Hardware'){Set-Advanced $false;Test-TabKeys "$name without its advanced tabs" @($tabs|Where-Object {$_ -notin $hidden});Set-Advanced $true}
    }
}
function Test-Layout{
    $text=if($textScale){$textScale/100}else{1}
    Test-TabNames
    Set-Size 1366 768
    Open-Page 'Games';[void](Test-Soon {Find 'ProcessesTab'} 60);Select-Element (Find 'ProcessesTab')
    [void](Test-Soon {($picker=Find 'ProcessPicker') -and $picker.Current.IsEnabled} 60)
    $cores=Find 'ProcessCoresExpander'
    Check 'CPU cores is closed and greyed out until an app is picked' ($cores -and -not $cores.Current.IsEnabled -and $cores.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Current.ExpandCollapseState -eq 'Collapsed')
    $edges=@($cores,(Find 'ProcessSavedRules')|ForEach-Object {Get-EdgeColor $_})
    Check "The greyed-out CPU cores card keeps its outline ($($edges -join ', '))" (Test-SameColor $edges[0] $edges[1])
    $picker=Find 'ProcessPicker';$picker.SetFocus();[Windows.Forms.SendKeys]::SendWait('{DOWN}')
    $picked=Test-Soon {(Find-Text 'Settings for*',"Couldn't read settings*") -and $picker.Current.IsEnabled} 60;Start-Sleep -Milliseconds 500
    Check "Picking a running app keeps the focus on the picker ($(Get-Focused))" ($picked -and (Get-Focused) -eq 'ProcessPicker')
    (Find 'ProcessRefresh').SetFocus();[Windows.Forms.SendKeys]::SendWait(' ')
    [void](Test-Soon {-not $picker.Current.IsEnabled} 5);[void](Test-Soon {$picker.Current.IsEnabled} 60);Start-Sleep -Milliseconds 500
    Check "Refresh with no app picked names no app and keeps the focus ($(Get-Focused))" (-not (Find-Text 'Settings for*') -and (Get-Focused) -eq 'ProcessRefresh')
    Select-Element (Find 'BackgroundTab');[void](Test-Soon {($found=Find 'BackgroundPriorityPreset') -and $found.Current.IsEnabled} 90)
    $preset=Find 'BackgroundPriorityPreset';$open=$preset.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern);$open.Expand();[void](Test-Soon {@(Find-Kind $preset $CT::ListItem)[-1].Current.Name} 10)
    $choice=@(Find-Kind $preset $CT::ListItem)[-1];$usable=$choice.Current.IsEnabled;$name=$choice.Current.Name;$open.Collapse()
    Check "A background choice this CPU lacks says so itself ($name)" ($usable -or $name -like '*Not available here' -and -not (Find-Text 'This CPU has*','*processor group*','Windows did not report*'))
    [void](Test-Soon {Get-Item 'Hardware'});Open-Page 'Hardware';[void](Test-Soon {Find 'BiosTab'} 60);Select-Element (Find 'BiosTab')
    [void](Test-Soon {(Find 'LoadFirmwareSettings') -and (Test-Loaded)} 60)
    $load=(Find 'LoadFirmwareSettings').Current.Name
    Check "The BIOS button names the download size ($load)" ($load -cin 'Download tool (140 MB) and load BIOS','Load BIOS' -and -not (Find-Text 'First time*'))
    $line=Get-Box (Find 'LoadFirmwareSettings');$steps=(Find 'FirmwareStep').Current.BoundingRectangle
    Set-Size 520 900
    $box=(Find 'FirmwareStep').Current.BoundingRectangle
    if($text -ge 2){Check "520 wide: the BIOS steps wrap onto a second line ($($steps.Height) to $($box.Height) px tall)" ($box.Height -ge 1.8*$steps.Height)}
    $load=Find 'LoadFirmwareSettings';$tall=0;$have=0
    foreach($percent in 0..10){Set-Scroll $load (10*$percent);$box=$load.Current.BoundingRectangle;if($box.Height -gt $tall){$tall=$box.Height;$have=[Math]::Round($box.Width)}}
    $need=[Math]::Round($line.Right-$line.Left);$taller=[Math]::Round($tall-$line.Bottom+$line.Top)
    Check "520 wide: the BIOS button shows its whole text ($have of $need px wide, $taller px taller)" ($have -ge $need -or $taller -ge 14*$text)
    Set-Scroll $load 100;$idle=@(Get-IdleLines 'Hardware' -ToEnd)
    Check "520 wide: no line on BIOS separates nothing ($($idle -join ', '))" (-not $idle.Count)
    Set-Size 1366 768
    Open-Page 'Clean up';[void](Test-Soon {Find 'ShowAdvancedTabs'} 60);Set-Advanced $true
    foreach($group in $groups.Keys){
        Open-Page $group
        foreach($tab in $groups[$group]){
            [void](Test-Soon {Find $tab} 60);Select-Element (Find $tab);Start-Sleep -Milliseconds 700;[void](Test-Soon {Test-Loaded} 120)
            foreach($width in 1366,520){Set-Size $width 900;$idle=@(Get-IdleLines $group);Check "$width wide: no two lines on $tab have nothing between them ($($idle -join ', '))" (-not $idle.Count)}
            Set-Size 1366 768
        }
    }
    Open-Page 'Clean up'
    [void](Test-Soon {Test-Shown 'LeftoversTab'} 5);Select-Element (Find 'LeftoversTab')
    [void](Test-Soon {(Find 'AppsCleanupInstalledAppsList') -and @(Find-Kind (Find 'AppsCleanupInstalledAppsList') $CT::ListItem).Count} 120)
    $rows=@(Find-Kind (Find 'AppsCleanupInstalledAppsList') $CT::ListItem)
    Check "None of the $($rows.Count) apps on Leftovers shows a dash for its size" ($rows.Count -and -not @($rows|ForEach-Object {Find-Kind $_ $CT::Text}|Where-Object {$_.Current.Name -eq '-'}).Count)
    Select-Element $rows[0];$picked=Test-Soon {Find 'AppsCleanupCommandDetails'} 30
    Check 'The picked app on Leftovers has no explanation under its heading' ($picked -and -not @(Find-Kind $script:window $CT::Text|Where-Object {$_.Current.Name -like "Runs the app's own uninstaller*" -or $_.Current.Name -like "This app didn't come with*"}).Count)
    $hints=@(Find-Kind $script:window $CT::Text|ForEach-Object {$_.Current.Name}|Where-Object {$_ -match '^(Find leftovers|Ready to check|Make the list|Remove is locked|Check the app, find|This app has no uninstaller\. Find)'})
    Check "The picked app on Leftovers shows no instructions ($($hints -join ' | '))" ($picked -and -not $hints.Count)
    foreach($width in 1366,760){
        Set-Size $width 900
        Select-Element (Find 'RemovalTab');[void](Test-Soon {($found=Find 'RemovalRefresh') -and $found.Current.IsEnabled} 120)
        $search=Get-Box (Find 'RemovalSearch');$other=Find 'RemovalAllUsers'
        Check "$width wide: the app search has room for its hint ($([Math]::Round($search.Right-$search.Left)))" ($search.Right-$search.Left -ge 200*$text)
        foreach($box in $other,(Find 'ShowAdvancedTabs')){$gap=Get-CheckBoxOffset $box;Check "$width wide: $($box.Current.Name) sits level with its box ($([Math]::Round($gap,1)) px apart)" ($gap -le 2)}
        Select-Element (Find 'StartupTab');[void](Test-Soon {(Find 'StartupApps') -and @(Find-Kind (Find 'StartupApps') $CT::ListItem).Count} 120)
        $first=Get-Box (@(Find-Kind $script:window $CT::Text|Where-Object {$_.Current.Name -eq 'Background apps using the most RAM'})[0]);$second=@($script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty 'Startup apps')))[0];$beside=if($second -and -not $second.Current.IsOffscreen){Get-Box $second}
        Check "$width wide: Startup's two lists sit side by side only when both have room" ($second -and (-not $beside -or $beside.Top -ge $first.Bottom -or $beside.Left-$first.Left -ge 380*$text))
        $names=@(Find-Kind (Find 'StartupApps') $CT::ListItem|ForEach-Object {@(Find-Kind $_ $CT::Text)[0]}|Where-Object {$_.Current.Name -notmatch '[\s-]'})
        $broken=@($names|Where-Object {$box=Get-Box $_;$box -and $box.Bottom-$box.Top -gt 26*$text}|ForEach-Object {$_.Current.Name})
        Check "$width wide: no app name on Startup breaks in the middle ($($broken -join ', '))" ($names.Count -and -not $broken.Count)
    }
    foreach($name in $plain[1..6]+@($groups.Keys)){
        Set-Size 1366 768;Open-Page $name
        [void](Test-Soon {Test-Title $name} 60);Set-Size 700 900
        Check-MenuButton $name
        [void](Test-Soon {Test-Loaded} 120);$idle=@(Get-IdleLines $name);Check "700 wide: no two lines on $name have nothing between them ($($idle -join ', '))" (-not $idle.Count)
    }
    Set-Size 1366 768;Open-Page 'Windows';[void](Test-Soon {($found=Find 'WindowsTweaksRefresh') -and $found.Current.IsEnabled} 60)
    Set-Size 1366 768
    foreach($width in 700,520){
        Set-Size $width 900
        $box=Find 'WindowsTweaksSearch';$search=Get-Box $box;$refresh=Get-Box (Find 'WindowsTweaksRefresh');$status=Get-Box (Find 'WindowsTweaksStatus')
        Check "$width wide: the Windows search box is whole ($([Math]::Round($search.Left)) to $([Math]::Round($search.Right)), Refresh from $([Math]::Round($refresh.Left)))" ((Test-SameColor (Get-EdgeColor $box) (Get-EdgeColor $box -Right)) -and ($search.Right -le $refresh.Left-11 -or $search.Top -ge $refresh.Bottom))
        Check "$width wide: the bottom bar has room for whole words ($([Math]::Round($status.Right-$status.Left)))" ($status.Right-$status.Left -ge 60*$text)
    }
    foreach($width in 1366,700,520){
        Set-Size $width 900
        $seen=@('WindowsTweaksSearch','WindowsTweaksRefresh'|Sort-Object {[Math]::Round((Get-Box (Find $_)).Top/20)},{(Get-Box (Find $_)).Left})
        [void][NavigationWindow]::SetForegroundWindow($script:handle);(Find $seen[0]).SetFocus();[void](Test-Soon {(Get-Focused) -eq $seen[0]} 5);[Windows.Forms.SendKeys]::SendWait('{TAB}');[void](Test-Soon {(Get-Focused) -eq $seen[1]} 5)
        Check "$width wide: Tab goes from $($seen[0]) to $($seen[1]), as they are seen ($(Get-Focused))" ((Get-Focused) -eq $seen[1])
    }
    Check-ActionBar 'Windows' 'WindowsTweaksPreview'
    Set-Size 1366 768;Open-Page 'Home'
    if(Wait-Preset){$script:preset.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    [void](Test-Soon {Find-Back} 60);Set-Size 700 900
    Check-MenuButton 'Review changes'
    Check-ActionBar 'Review changes' 'WindowsTweaksApply'
    Set-Size 700 900
    Close-Review
    $menu=Find-Menu
    if($menu){$menu.SetFocus()}
    Set-Size 1000 900;$wide=Get-Focused;Set-Size 700 900
    Check "Widening and narrowing the window brings the focus back to the menu button ($wide, then $(Get-Focused))" (Test-Soon {(Get-Focused) -eq 'MenuButton'} 5)
    if($menu=Find-Menu){$menu.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    Check '700 wide: the menu button opens the menu' (Test-Soon {-not (Get-Item 'Home').Current.IsOffscreen} 5)
    Stop-Window
    Test-CoreReads
}
$before=$env:ROO_INDUSTRIES_INITIAL_NAV
$textScale=(Get-ItemProperty 'HKCU:\Software\Microsoft\Accessibility' -ErrorAction SilentlyContinue).TextScaleFactor
Write-Output "Text size $(if($textScale){$textScale}else{100})%"
try{
    if($Part -in 'all','review'){Test-WindowsReview}
    if($Part -eq 'review'){Complete-Checks;exit 0}
    if($Part -in 'all','moves'){foreach($link in @(@('uninstall','Clean up','RemovalTab'),@('leftovers','Clean up','LeftoversTab'),@('startup','Clean up','StartupTab'),@('drivers','Hardware','GraphicsTab'),@('memory','Hardware','MemoryTab'),@('bios','Hardware','BiosTab'),@('monitoring','Hardware','TimerTab'))){
        Start-Window $link[0]
        Check "Opening the app at $($link[0]) shows $($link[1]) with its $($link[2])" (Test-Soon {Test-Tab $link[1] $link[2]})
        Stop-Window
    }
    foreach($link in @(@('windows','Windows'),@('profiles','Games'),@('tools','Tools'),@('restore','Undo'),@('bug','Report a bug'),@('settings','Settings'))){
        Start-Window $link[0]
        Check "Opening the app at $($link[0]) shows $($link[1])" (Test-Soon {Test-Plain $link[1]})
        Stop-Window
    }}
    Start-Window 'dashboard'
    Set-Size 1366 768
    if($Part -in 'all','moves'){
    Check 'Home opens without tabs' (Test-Soon {Test-Plain 'Home'})
    $menu=@(Find-Kind (Find 'MenuItemsHost') $CT::ListItem|ForEach-Object {$_.Current.Name}) -join ', '
    Check "The menu lists $menu" ($menu -ceq 'Home, Windows, Games, Clean up, Hardware, Tools, Undo')
    foreach($group in $groups.Keys){
        Open-Page $group
        Check "$group opens on its first tab" (Test-Soon {Test-Tab $group $groups[$group][0]})
        Set-Advanced $false
        Check "$group $(if($group -eq 'Clean up'){'shows no tabs'}else{'keeps its advanced tabs hidden'}) until Show advanced is ticked" (Test-Soon {-not @($groups[$group]|Where-Object {(Test-Shown $_) -eq ($_ -in $hidden -or $group -eq 'Clean up')})} 5)
        Set-Advanced $true
        Check "Show advanced shows every $group tab" (Test-Soon {-not @($groups[$group]|Where-Object {-not (Test-Shown $_)})} 5)
        Check "$group has its menu name as the page title" (Test-Soon {Test-Title $group})
        Check "$group is a level 1 heading" ((Find 'TabsTitle').GetCurrentPropertyValue($A::HeadingLevelProperty) -eq [Windows.Automation.AutomationHeadingLevel]::Level1)
        $spoken=@($groups[$group]|ForEach-Object {(Find $_).Current.LocalizedControlType}|Sort-Object -Unique) -join ', '
        Check "Narrator calls each $group tab a tab ($spoken)" ($spoken -ceq 'tab')
        $last=$groups[$group][-1]
        Select-Element (Find $last)
        $opened=Test-Soon {Test-Tab $group $last}
        Open-Page 'Home'
        $left=Test-Soon {Test-Plain 'Home'}
        Open-Page $group
        Check "$group comes back on the tab you left" ($opened -and $left -and (Test-Soon {Test-Tab $group $last}))
        Set-Advanced $false
        Check "$group moves to its first tab when the open tab is hidden" (Test-Soon {Test-Tab $group $groups[$group][0]} 30)
    }
    $sessions=Join-Path $dataRoot 'firmware\sessions'
    $added=@((Split-Path $sessions),$sessions|Where-Object {-not [IO.Directory]::Exists($_)})
    $session=Join-Path $sessions "navigation-$([guid]::NewGuid().ToString('N'))"
    $link=$null
    try{
        [void][IO.Directory]::CreateDirectory($session);[IO.File]::WriteAllText("$session\session.json",'{')
        Open-Page 'Undo'
        if(Test-Soon {$script:link=$script:window.FindAll($TS::Descendants,(New-Is $A::AutomationIdProperty 'UndoRow'))|Where-Object {$_.Current.Name -like '*BIOS*' -and $_.Current.IsEnabled}|Select-Object -First 1;$script:link} 60){$link=$script:link}
        if($link){$link.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
        Check 'The BIOS row on Undo opens Hardware on its BIOS tab' ($link -and (Test-Soon {Test-Tab 'Hardware' 'BiosTab'}))
    }finally{
        [IO.File]::Delete("$session\session.json")
        foreach($folder in @($session)+@($added|Sort-Object Length -Descending)){if([IO.Directory]::Exists($folder) -and -not [IO.Directory]::GetFileSystemEntries($folder)){[IO.Directory]::Delete($folder)}}
    }
    Open-Page 'Home'
    [void](Wait-Preset)
    $early=[bool](Find-Back)
    if($script:preset){$script:preset.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
    Check "Home's preset button opens the preset's review on Windows" ($script:preset -and -not $early -and (Test-Soon {(Test-Selected (Get-Item 'Windows')) -and (Find-Back)} 60))
    Close-Review
    Click-Element (Get-Item 'Home')
    if(Wait-Preset){Click-Element $script:preset 2}
    Check "Two quick presses on Home's preset button open one review" ((Test-Soon {Test-PresetReview} 60) -and -not (Test-Soon {-not (Test-PresetReview)} 5))
    Close-Review
    Check 'Back closes that review' (-not (Find-Back))
    $owned=Join-Path $env:LOCALAPPDATA "Temp\navigation-$([guid]::NewGuid().ToString('N')).txt"
    try{
        [IO.File]::WriteAllText($owned,'x')
        [void](Start-Process -FilePath $App -ArgumentList '--ownership-review',('"'+$owned+'"') -PassThru).WaitForExit(30000)
        if(Test-Soon {Find 'PrimaryButton'}){(Find 'PrimaryButton').GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
        $owns=Test-Soon {(Get-Status) -eq 'Review file ownership' -and (Find-Back)} 60
        Click-Element (Get-Item 'Home')
        if(Wait-Preset){Click-Element $script:preset}
        Check "Home's preset button replaces an open file ownership review" ($owns -and (Test-Soon {Test-PresetReview} 60))
        Close-Review
        $name=Get-ProfileName
        Check "That preset belongs to Windows settings, not to the file's profile ($name)" ($name -ceq 'Windows settings')
    }finally{[IO.File]::Delete($owned)}
    foreach($name in $plain){
        Open-Page $name
        Check "$name has no tabs from another page" (Test-Soon {Test-Plain $name})
        if($name -ne 'Home'){Check "$name has its menu name as the page title" (Test-Soon {Test-Title $name})}
    }
    foreach($group in $groups.Keys){foreach($name in $plain){
        Open-Page $group;Set-Advanced $true;Select-Element (Find $groups[$group][0]);Open-Page $name
        Start-Sleep -Milliseconds 400
        Check "Leaving $group at once for $name leaves no tabs behind" (Test-Plain $name)
    }}
    [void][NavigationWindow]::SetForegroundWindow($script:handle)
    Open-Page 'Hardware'
    [void](Test-Soon {Test-Tab 'Hardware' 'GraphicsTab'})
    [void](Test-Soon {(Test-Loaded)} 60)
    $pane=(Get-Box (Find 'TabsTitle')).Left-32
    $bar=Get-Box (Find 'HardwareTabs')
    (Get-Item 'Hardware').SetFocus()
    $order=@(foreach($step in 1..12){
        $focus=$A::FocusedElement;$box=Get-Box $focus
        if($focus.Current.AutomationId -eq 'ShowAdvancedTabs'){2}elseif($box.Left -lt $pane){0}elseif([Math]::Abs($box.Top-$bar.Top) -lt 20){1}else{3}
        if($step -gt 1 -and $focus.Current.AutomationId -and $box.Left -ge $pane -and $box.Top -gt $bar.Bottom){break}
        [Windows.Forms.SendKeys]::SendWait('{TAB}');Start-Sleep -Milliseconds 120
    })
    Check "Tab moves from the menu to the tabs, Show advanced, then the page ($($order -join ' '))" (((@($order)|Select-Object -Unique) -join ' ') -eq '0 1 2 3')
    Stop-Window
    Check 'The first read of the Windows settings is held' (Start-HeldHome)
    try{
        Set-Size 1366 768
        [void](Wait-Preset)
        $label=$script:preset.Current.Name
        Click-Element $script:preset
        $loading=Test-Soon {(Test-Selected (Get-Item 'Windows')) -and -not (Find-Back)} 5
        Click-Element (Get-Item 'Tools')
        $left=Test-Soon {Test-Plain 'Tools'}
    }finally{Resume-Read}
    Check "Home's button names no number before the first read ends ($label)" ($label -ceq 'See the changes')
    Check 'Leaving while the Windows page loads stays on the page you picked' ($loading -and $left -and -not (Test-Soon {-not (Test-Plain 'Tools')} 15))
    Open-Page 'Windows'
    [void](Test-Soon {(Find 'WindowsTweaksRefresh').Current.IsEnabled -and (Get-Status) -match 'picked$'} 120)
    Check "The preset's review does not open after you left ($(Get-Status))" (-not (Find-Back) -and (Get-Status) -ceq 'No changes picked')
    }
    if($Part -in 'all','edges'){
    foreach($size in @(1366,768),@(1920,1040),@(760,900)){
        Set-Size $size[0] $size[1];$at="$($size[0]) wide:"
        Open-Page 'Home'
        [void](Test-Soon {(Test-Plain 'Home') -and (Find 'HomePreset')})
        $title=Get-Box ($script:window.FindFirst($TS::Descendants,(New-Is $A::NameProperty 'Make Windows faster for games')))
        $next=Get-Box ($script:window.FindFirst($TS::Descendants,(New-Is $A::NameProperty 'Do next')))
        $processor=Get-Box ($script:window.FindFirst($TS::Descendants,(New-Is $A::NameProperty 'Processor')))
        $rows=@('HomeGames','HomeApps','HomeBackground','HomeDriver'|ForEach-Object {Find $_})
        $boxes=@($rows|ForEach-Object {Get-Box $_})
        Check-Edge "$at Home's title, button, facts and rows share the left edge" (@($title.Left,(Get-Box (Find 'HomePreset')).Left,$processor.Left,$next.Left)+$boxes.Left)
        Check-Edge "$at Home's Refresh and rows end 32 px from the window edge" (@((Get-Box (Find 'DashboardRefresh')).Right,($script:right-32))+$boxes.Right)
        [void][NavigationWindow]::SetForegroundWindow($script:handle);$rows[0].SetFocus()
        $texts=[Collections.Generic.List[object]]::new()
        foreach($row in $rows){
            Check "$at Tab shows $($row.Current.Name)" (Test-Soon {$row.Current.HasKeyboardFocus -and @(Find-Kind $row $CT::Text|Where-Object {$_.Current.IsOffscreen}).Count -eq 0} 5)
            $texts.Add(@(Find-Kind $row $CT::Text|ForEach-Object {Get-Box $_}))
            [Windows.Forms.SendKeys]::SendWait('{TAB}')
        }
        Check-Edge "$at row titles line up" @($texts|ForEach-Object {$_[0].Left})
        Check-Edge "$at row states line up" @($texts|ForEach-Object {$_[1].Left})
        Open-Page 'Windows'
        [void](Test-Soon {(Test-Title 'Windows') -and (Find 'WindowsTweaksRefresh')})
        $heading=@($script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty 'Windows'))|Where-Object {$_.GetCurrentPropertyValue($A::HeadingLevelProperty) -eq [Windows.Automation.AutomationHeadingLevel]::Level1})[0]
        Check-Edge "$at Windows and Home share the left edge" @($title.Left,(Get-Box $heading).Left)
        Check-Edge "$at Windows' Refresh ends 32 px from the window edge" @((Get-Box (Find 'WindowsTweaksRefresh')).Right,($script:right-32))
        foreach($group in $groups.Keys){
            Open-Page $group
            [void](Test-Soon {Find 'ShowAdvancedTabs'});Set-Advanced $true
            foreach($tab in $groups[$group]){
                [void](Test-Soon {Test-Shown $tab} 5)
                Select-Element (Find $tab)
                [void](Test-Soon {(Test-Tab $group $tab) -and (Test-Loaded)} 60)
                $title=(Get-Box (Find 'TabsTitle')).Left;$bar=Get-Box (Find $bars[$group])
                $page=$null
                [void](Test-Soon {$script:page=Get-PageLeft ($bar.Bottom-1) ($title-32);$null -ne $script:page -and [Math]::Abs($script:page-$title) -le 1} 25)
                $page=$script:page
                Check-Edge "$at $group title, tabs and $tab page share the left edge" (@($title,$bar.Left,(Get-Box (Find $groups[$group][0])).Left)+$(if($null -ne $page){$page}else{-1}))
            }
            Check-Edge "$at Show advanced ends 32 px from the window edge" @((Get-Box (Find 'ShowAdvancedTabs')).Right,($script:right-32))
        }
    }
    }
    if($Part -in 'all','layout'){Test-Layout}
}finally{
    Stop-Window
    $env:ROO_INDUSTRIES_INITIAL_NAV=$before
}
Complete-Checks
