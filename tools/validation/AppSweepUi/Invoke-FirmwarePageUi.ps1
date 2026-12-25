param(
    [ValidateSet('before', 'after')][string]$Label = 'after',
    [string]$OutRoot,
    [string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE,
    [int]$PauseMs = 1200
)
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
if ([string]::IsNullOrWhiteSpace($DotNetPath)) { $candidate = Join-Path $env:USERPROFILE '.dotnet\dotnet.exe'; $DotNetPath = if (Test-Path $candidate) { $candidate } else { (Get-Command dotnet.exe -ErrorAction Stop).Source } }
if ([string]::IsNullOrWhiteSpace($OutRoot)) { $OutRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-firmware-page-ui-' + $Label) }
if (Test-Path -LiteralPath $OutRoot) { throw "Evidence folder already exists: $OutRoot" }
[IO.Directory]::CreateDirectory($OutRoot) | Out-Null

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RooIndustriesFirmwarePageUi
{
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr context);
}
'@
[void][RooIndustriesFirmwarePageUi]::SetProcessDpiAwarenessContext([IntPtr]-4)

$element = [Windows.Automation.AutomationElement]
$scope = [Windows.Automation.TreeScope]
$controls = [Windows.Automation.ControlType]
$writing = "Writing the reviewed changes to the BIOS. Keep the app open until it's done. You can use other pages while it runs."
$checkpoints = [Collections.Generic.List[object]]::new()
$checks = [Collections.Generic.List[object]]::new()
$textScale = (Get-ItemProperty 'HKCU:\Software\Microsoft\Accessibility' -ErrorAction SilentlyContinue).TextScaleFactor
if (-not $textScale) { $textScale = 100 }
$app = $null
$frameShell = $null
$frameRun = $null
$frameState = [hashtable]::Synchronized(@{ stop = $false; count = 0 })
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-firmware-ui-cli-' + [guid]::NewGuid().ToString('N'))
$firmwareRoot = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-firmware-ui-root-' + [guid]::NewGuid().ToString('N'))
$hold = $null
$failure = $null

function Get-AppWindow {
    $condition = New-Object Windows.Automation.PropertyCondition($element::ProcessIdProperty, $app.Id)
    $element::RootElement.FindFirst($scope::Children, $condition)
}
function Find-Id([string]$Id) {
    $window = Get-AppWindow
    if ($null -eq $window) { return $null }
    $window.FindFirst($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::AutomationIdProperty, $Id)))
}
function Find-Named([string]$Name, $Type) {
    $window = Get-AppWindow
    if ($null -eq $window) { return $null }
    $condition = New-Object Windows.Automation.AndCondition((New-Object Windows.Automation.PropertyCondition($element::NameProperty, $Name)), (New-Object Windows.Automation.PropertyCondition($element::ControlTypeProperty, $Type)))
    $window.FindFirst($scope::Descendants, $condition)
}
function Find-DialogButton([string]$Name) {
    $window = Get-AppWindow
    if ($null -eq $window) { return $null }
    $condition = New-Object Windows.Automation.AndCondition((New-Object Windows.Automation.PropertyCondition($element::NameProperty, $Name)), (New-Object Windows.Automation.PropertyCondition($element::AutomationIdProperty, 'PrimaryButton')))
    $window.FindFirst($scope::Descendants, $condition)
}
function Wait-For([scriptblock]$Probe, [string]$What, [int]$Seconds = 30) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $value = & $Probe
        if ($value) { return $value }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Timed out waiting for $What"
}
function Invoke-Control($Control) { $Control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Get-Text([string]$Id) { $found = Find-Id $Id; if ($found) { $found.Current.Name } else { '' } }
function Test-Shown([string]$Id) { $found = Find-Id $Id; [bool]($found -and -not $found.Current.IsOffscreen) }
function Open-Nav([string]$Name) {
    $item = Wait-For { Find-Named $Name $controls::ListItem } "the $Name navigation item"
    $pattern = $null
    if ($item.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
    else { $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select() }
}
function Open-Firmware {
    Open-Nav 'Hardware'
    (Wait-For { Find-Id 'BiosTab' } 'the BIOS tab').GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    [void](Wait-For { Find-Id 'FirmwareStep' } 'the BIOS page')
    [void](Wait-For { Test-Shown 'FirmwareExperimental' } 'the experimental warning')
}
function Set-Choice([string]$Setting, [string]$Choice) {
    $combo = Wait-For { Find-Named $Setting $controls::ComboBox } "the $Setting picker"
    $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $item = Wait-For {
        $items = @($combo.FindAll($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::ControlTypeProperty, $controls::ListItem))))
        if ($items.Count -eq 0) { $items = @((Get-AppWindow).FindAll($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::ControlTypeProperty, $controls::ListItem)))) }
        $items | Where-Object { $_.Current.Name -eq $Choice -or $_.Current.Name -like "*Label = $Choice *" } | Select-Object -First 1
    } "the $Choice option"
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Collapse() } catch { Write-Verbose 'The picker closed itself.' }
}
function Get-Choice([string]$Setting) {
    $combo = Find-Named $Setting $controls::ComboBox
    if (-not $combo) { return '' }
    $selected = @($combo.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
    if (-not $selected.Count) { return '' }
    $name = $selected[0].Current.Name
    if ($name -match 'Label = (.+) }$') { $Matches[1] } else { $name }
}
function Set-Number([string]$Setting, [string]$Value) {
    $box = Wait-For { Find-Named $Setting $controls::Edit } "the $Setting box"
    $box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($Value)
}
function Get-Number([string]$Setting) {
    $box = Find-Named $Setting $controls::Edit
    if ($box) { $box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value } else { '' }
}
function Save-Shot([string]$Name) {
    $window = Get-AppWindow
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    $rect = New-Object RooIndustriesFirmwarePageUi+Rect
    [void][RooIndustriesFirmwarePageUi]::GetWindowRect($handle, [ref]$rect)
    $bitmap = New-Object Drawing.Bitmap ($rect.Right - $rect.Left), ($rect.Bottom - $rect.Top)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $dc = $graphics.GetHdc()
    try { [void][RooIndustriesFirmwarePageUi]::PrintWindow($handle, $dc, 2) } finally { $graphics.ReleaseHdc($dc); $graphics.Dispose() }
    $bitmap.Save((Join-Path $OutRoot ($Name + '.png')), [Drawing.Imaging.ImageFormat]::Png)
    $bitmap.Dispose()
}
function Start-Frames {
    $folder = Join-Path $OutRoot 'frames'
    [IO.Directory]::CreateDirectory($folder) | Out-Null
    $script:frameShell = [powershell]::Create()
    [void]$script:frameShell.AddScript({
        param([IntPtr]$Handle, [string]$Folder, $State)
        Add-Type -AssemblyName System.Drawing
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $State.stop) {
            $rect = New-Object RooIndustriesFirmwarePageUi+Rect
            [void][RooIndustriesFirmwarePageUi]::GetWindowRect($Handle, [ref]$rect)
            $width = $rect.Right - $rect.Left; $height = $rect.Bottom - $rect.Top
            $full = New-Object Drawing.Bitmap $width, $height
            $graphics = [Drawing.Graphics]::FromImage($full); $dc = $graphics.GetHdc()
            try { [void][RooIndustriesFirmwarePageUi]::PrintWindow($Handle, $dc, 2) } finally { $graphics.ReleaseHdc($dc); $graphics.Dispose() }
            $scale = [Math]::Min(1.0, 1600.0 / $width)
            $small = New-Object Drawing.Bitmap ([int]($width * $scale)), ([int]($height * $scale))
            $draw = [Drawing.Graphics]::FromImage($small); $draw.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $draw.DrawImage($full, 0, 0, $small.Width, $small.Height); $draw.Dispose(); $full.Dispose()
            $small.Save((Join-Path $Folder ('{0:D5}-{1:D7}.jpg' -f $State.count, $clock.ElapsedMilliseconds)), [Drawing.Imaging.ImageFormat]::Jpeg); $small.Dispose()
            $State.count++
            Start-Sleep -Milliseconds 40
        }
    }).AddArgument([IntPtr](Get-AppWindow).Current.NativeWindowHandle).AddArgument($folder).AddArgument($frameState)
    $script:frameRun = $script:frameShell.BeginInvoke()
}
function Stop-Frames {
    if (-not $script:frameShell) { return }
    $frameState.stop = $true
    [void]$script:frameShell.EndInvoke($script:frameRun)
    $script:frameShell.Dispose()
    $script:frameShell = $null
}
function Add-Checkpoint([string]$Name) {
    Start-Sleep -Milliseconds $PauseMs
    $checkpoints.Add([ordered]@{
        name = $Name; step = Get-Text 'FirmwareStep'; message = Get-Text 'FirmwareMessage'; result = Get-Text 'FirmwareResultMessage'
        loadShown = Test-Shown 'LoadFirmwareSettings'; startOverShown = Test-Shown 'FirmwareStartOver'; startOverEnabled = [bool]((Test-Shown 'FirmwareStartOver') -and (Find-Id 'FirmwareStartOver').Current.IsEnabled); restartShown = Test-Shown 'RestartAfterFirmware'
        option = Get-Choice 'Fixture option'; delay = Get-Number 'Fixture delay'
    }) | Out-Null
    Save-Shot $Name
    $checkpoints[$checkpoints.Count - 1]
}
function Add-Check([string]$Name, [bool]$Passed) {
    $checks.Add([ordered]@{ name = $Name; passed = $Passed }) | Out-Null
    Write-Output (($(if ($Passed) { 'PASS ' } else { 'FAIL ' })) + $Name)
}
function Set-Size([int]$Width, [int]$Height) {
    $handle = [IntPtr](Get-AppWindow).Current.NativeWindowHandle
    $scale = [RooIndustriesFirmwarePageUi]::GetDpiForWindow($handle) / 96
    [void][RooIndustriesFirmwarePageUi]::SetWindowPos($handle, [IntPtr]::Zero, 0, 0, [int]($Width * $scale), [int]($Height * $scale), 4)
    Wait-Still
}
function Wait-Still([int]$Reads = 2) {
    $script:places = ''
    $script:calm = 0
    [void](Wait-For {
        $scroll = Get-Scroller
        $now = @('FirmwareStep', 'FirmwareExperimental', 'FirmwareSearch', 'ReviewFirmwareChanges', 'ApplyFirmwareChanges' | ForEach-Object { $found = Find-Id $_; if ($found) { [string]$found.Current.BoundingRectangle } }) + @(if ($scroll) { [string]$scroll.Current.BoundingRectangle; $scroll.GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern).Current.VerticalScrollPercent }) -join '|'
        if ($now -eq $script:places) { $script:calm++ } else { $script:places = $now; $script:calm = 0 }
        $script:calm -ge $Reads
    } 'the page to stop moving')
}
function Get-Scroller {
    (Get-AppWindow).FindAll($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::IsScrollPatternAvailableProperty, $true))) |
        Where-Object { -not $_.Current.IsOffscreen -and -not $_.Current.BoundingRectangle.IsEmpty -and $_.Current.AutomationId -notin 'MenuItemsScrollViewer', 'FooterItemsScrollViewer' -and $_.Current.ControlType -ne $controls::ComboBox } |
        Sort-Object { $_.Current.BoundingRectangle.Height } -Descending | Select-Object -First 1
}
function Get-ScrollPercent { (Get-Scroller).GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern).Current.VerticalScrollPercent }
function Set-Scroll([double]$Percent) {
    $scroll = (Get-Scroller).GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern)
    if ($scroll.Current.VerticallyScrollable) { $scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll, $Percent); Wait-Still }
}
function Test-Reached([scriptblock]$Find) {
    $tallest = 0
    foreach ($percent in 0..10) {
        Set-Scroll (10 * $percent)
        $found = & $Find
        if ($found -and -not $found.Current.IsOffscreen) { $tallest = [Math]::Max($tallest, $found.Current.BoundingRectangle.Height) }
    }
    $tallest -ge 14
}
function Get-TabStops {
    (Find-Id 'HardwareTabs').FindFirst($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::IsKeyboardFocusableProperty, $true))).SetFocus()
    foreach ($step in 1..14) {
        $script:from = $element::FocusedElement.GetRuntimeId() -join '.'
        [Windows.Forms.SendKeys]::SendWait('{TAB}')
        [void](Wait-For { ($now = $element::FocusedElement) -and ($now.GetRuntimeId() -join '.') -ne $script:from } 'Tab to move the focus' 10)
        Get-Focus
    }
}
function Get-Focus {
    $focused = $element::FocusedElement.Current
    if ($focused.AutomationId) { $focused.AutomationId } else { $focused.Name }
}
function Get-Value($Control) { $Control.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
function Get-Caret {
    $text = (Find-Id 'FirmwareSearch').GetCurrentPattern([Windows.Automation.TextPattern]::Pattern)
    $before = $text.DocumentRange.Clone()
    $before.MoveEndpointByRange([Windows.Automation.Text.TextPatternRangeEndpoint]::End, $text.GetSelection()[0], [Windows.Automation.Text.TextPatternRangeEndpoint]::Start)
    $before.GetText(-1).Length
}
function Test-Soon([scriptblock]$Test) {
    try { [bool](Wait-For { try { & $Test } catch [Windows.Automation.ElementNotAvailableException] { $false } } 'the page to follow the key' 5) } catch { $false }
}
function Test-Pinned { (Test-Shown 'FirmwareExperimental') -and (Find-Id 'FirmwareExperimental').Current.BoundingRectangle.Top -lt (Find-Id 'FirmwareStep').Current.BoundingRectangle.Top }
function Open-Edit {
    if ((Get-Text 'FirmwareStep') -ne '2  Edit settings') { Wait-Load }
    [void](Wait-For { Find-Id 'FirmwareSearch' } 'the search box' 60)
    [void](Wait-For { Test-Shown 'FirmwareSearch' } 'the search box to show')
}
function Set-Focus($Control, [string]$Name) {
    [void][RooIndustriesFirmwarePageUi]::SetForegroundWindow([IntPtr](Get-AppWindow).Current.NativeWindowHandle)
    $script:target = $Control
    [void](Wait-For { $script:target.SetFocus(); (Get-Focus) -eq $Name } "$Name to take the focus" 10)
}
function Send-Text([string]$Text, [scriptblock]$Read) {
    $script:typed = ''
    foreach ($letter in $Text.ToCharArray()) {
        $script:typed += $letter
        [Windows.Forms.SendKeys]::SendWait([string]$letter)
        if (-not (Test-Soon { (& $Read) -eq $script:typed })) { return $false }
    }
    $true
}
function Add-KeyCheck {
    foreach ($size in @(1366, 768), @(520, 900)) {
        Open-Edit
        Set-Size $size[0] $size[1]
        Set-Focus (Find-Id 'FirmwareSearch') 'FirmwareSearch'
        $whole = Send-Text 'extra set' { $box = Find-Id 'FirmwareSearch'; if ($box) { Get-Value $box } }
        $caret = if ((Get-Focus) -eq 'FirmwareSearch') { Get-Caret }
        Add-Check "$($size[0]) wide: 'extra set' can be typed in the BIOS search box (focus $(Get-Focus), caret $caret)" ($whole -and $caret -eq 9 -and (Test-Soon { (Find-Named 'Extra setting 001' $controls::ComboBox) -and -not (Find-Named 'Fixture delay' $controls::Edit) }))
        Open-Edit
        (Find-Id 'FirmwareSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('')
        Set-Focus (Find-Named 'Changed only' $controls::CheckBox) 'Changed only'
        foreach ($state in 'On', 'Off') {
            [Windows.Forms.SendKeys]::SendWait(' ')
            $toggled = Test-Soon { ($box = Find-Named 'Changed only' $controls::CheckBox) -and [string]$box.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq $state }
            Add-Check "$($size[0]) wide: Space turns Changed only $($state.ToLowerInvariant()) and keeps the focus ($(Get-Focus))" ($toggled -and (Get-Focus) -eq 'Changed only')
        }
        foreach ($number in '15', '51') {
            Open-Edit
            Set-Scroll 0
            foreach ($percent in 0..10) { if (Find-Named 'Fixture delay' $controls::Edit) { break }; Set-Scroll (10 * $percent) }
            Set-Focus (Wait-For { Find-Named 'Fixture delay' $controls::Edit } 'the number box') 'Fixture delay'
            [Windows.Forms.SendKeys]::SendWait('^a')
            $whole = Send-Text $number { Get-Number 'Fixture delay' }
            Add-Check "$($size[0]) wide: $number can be typed as a BIOS value$(if ($number -eq '51') { ' with Changed only on' }) (focus $(Get-Focus))" ($whole -and (Get-Focus) -eq 'Fixture delay')
            if ($number -eq '15') { (Find-Named 'Changed only' $controls::CheckBox).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle() }
        }
        (Find-Named 'Changed only' $controls::CheckBox).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
        Set-Number 'Fixture delay' '5'
    }
}
function Add-ResizeCheck {
    Open-Edit
    (Find-Id 'FirmwareSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('extra')
    foreach ($control in 'FirmwareSearch', 'FirmwareStartOver', 'Changed only', 'FirmwareExperimentalSettings') {
        Set-Size 1366 1000
        $tall = Test-Pinned
        $found = if ($control -eq 'Changed only') { Find-Named $control $controls::CheckBox } else { Find-Id $control }
        if ($control -eq 'FirmwareExperimentalSettings') { $found = $found.FindFirst($scope::Subtree, (New-Object Windows.Automation.PropertyCondition($element::IsKeyboardFocusableProperty, $true))) }
        $name = if ($found.Current.AutomationId) { $found.Current.AutomationId } else { $found.Current.Name }
        Set-Focus $found $name
        if ($control -eq 'FirmwareSearch') { [Windows.Forms.SendKeys]::SendWait('{HOME}{RIGHT 3}'); [void](Wait-For { (Get-Caret) -eq 3 } 'the caret') }
        Set-Size 1366 560
        $low = Test-Pinned
        $kept = (Get-Focus) -eq $name -and ($control -ne 'FirmwareSearch' -or (Get-Caret) -eq 3)
        Set-Size 1366 1000
        Add-Check "$control keeps the focus when the window gets lower and taller again ($(Get-Focus))" ($kept -and (Get-Focus) -eq $name -and ($control -ne 'FirmwareSearch' -or (Get-Caret) -eq 3))
        if ($textScale -eq 100) { Add-Check "The warning moves into the list only in the low window (above the steps: $tall, then $low)" ($tall -and -not $low) }
    }
    (Find-Id 'FirmwareSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('')
}
function Get-Room([string]$Action) {
    $tabs = (Find-Id 'HardwareTabs').Current.BoundingRectangle
    $above = @((Find-Id 'FirmwareStep'), (Find-Id 'FirmwareStartOver'), (Find-Named 'New value' $controls::Text), (Find-Named 'Confirm these changes' $controls::Text)) + @(if (Test-Pinned) { Find-Id 'FirmwareExperimental' })
    $below = @('FirmwareExperimentalSettings', $Action, $(if (Test-Pinned) { 'FirmwareMessage' }) | Where-Object { $_ -and (Test-Shown $_) } | ForEach-Object { (Find-Id $_).Current.BoundingRectangle.Top } | Where-Object { $_ -gt $tabs.Bottom + 200 })
    $top = ($above | Where-Object { $_ -and -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.BoundingRectangle.Bottom } | Measure-Object -Maximum).Maximum
    $bottom = (@($below) + (Get-AppWindow).Current.BoundingRectangle.Bottom | Measure-Object -Minimum).Minimum
    @{ top = $top; bottom = $bottom; height = [Math]::Round($bottom - $top) }
}
function Add-ScrollCheck([string]$Step, [scriptblock]$Last, [string]$Action) {
    foreach ($size in @(520, 900), @(1366, 768)) {
        Set-Size $size[0] $size[1]
        Set-Scroll 0
        $window = (Get-AppWindow).Current.BoundingRectangle
        $tabs = (Find-Id 'HardwareTabs').Current.BoundingRectangle
        $list = Get-Room $Action
        $share = [Math]::Round(100 * $list.height / ($window.Bottom - $tabs.Bottom))
        Save-Shot "scroll-$Step-$($size[0])"
        Add-Check "$($size[0]) wide: enough of the BIOS page scrolls in $Step ($($list.height) px, $share%)" ($list.height -ge 100 -and ($textScale -eq 100 -or $share -ge 30))
        Add-Check "$($size[0]) wide: the end of $Step can be reached" (Test-Reached $Last)
        Save-Shot "scroll-$Step-$($size[0])-end"
        if ($Action -and $size[0] -eq 1366 -and $textScale -eq 100) {
            $order = @('FirmwareExperimental', 'FirmwareStep') + @(if ($Step -eq 'Edit') { 'FirmwareSearch', 'FirmwareExperimentalSettings' }) + $Action
            $tops = @($order | ForEach-Object { if (Test-Shown $_) { (Find-Id $_).Current.BoundingRectangle.Top } else { -1 } })
            Add-Check "1366 wide: in $Step only the list scrolls ($($tops -join ', '))" ($tops[0] -gt 0 -and -not (Compare-Object $tops @($tops | Sort-Object) -SyncWindow 0))
        }
        Set-Scroll 0
        Add-Check "$($size[0]) wide: $Step shows the warning" (Test-Shown 'FirmwareExperimental')
        if ($Action) {
            Add-Check "$($size[0]) wide: $Step keeps its button in view" (Test-Shown $Action)
            $stops = Get-TabStops
            Add-Check "$($size[0]) wide: Tab reaches the tools above the list in $Step ($($stops -join ', '))" ($stops -contains 'FirmwareStartOver' -and ($Step -ne 'Edit' -or $stops -contains 'FirmwareSearch'))
        }
    }
}
function Find-Edge([int]$Low, [int]$High, [scriptblock]$IsLow) {
    while ($High - $Low -gt 1) {
        $middle = [int][Math]::Floor(($Low + $High) / 2)
        if (& $IsLow $middle) { $Low = $middle } else { $High = $middle }
    }
    $High
}
function Get-MessageHeight([int]$Width) { Set-Size $Width $tallWindow; (Find-Id 'FirmwareMessage').Current.BoundingRectangle.Height }
function Add-LimitCheck([string]$Step) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $tallWindow = 400 + 6 * $textScale
    $width = 200 + 8 * $textScale
    $limit = 0
    $problem = ''
    try {
        $tall = Get-MessageHeight $width
        do { $width -= 40; $last = $tall; $tall = Get-MessageHeight $width } until ($tall -gt $last)
        $width = (Find-Edge $width ($width + 40) { (Get-MessageHeight $args[0]) -gt $last }) - 7
        Set-Size $width $tallWindow
        if (-not (Test-Pinned)) { throw 'the message is not below the list in a tall window' }
        $limit = Find-Edge 500 $tallWindow { Set-Size $width $args[0]; -not (Test-Pinned) }
        if ($limit -eq 501) { throw 'the message is still below the list in a low window' }
        foreach ($offset in 8, 4, 0, -4, -8, 0) { Set-Size $width ($limit + $offset) }
    } catch { $problem = ', ' + $(if ($app.WaitForExit(10000)) { 'the app ended with 0x{0:X8}' -f $app.ExitCode } else { $_.Exception.Message }) }
    Add-Check "$($width) wide: the app keeps running when the message moves in $Step (at $limit high, $([Math]::Round($clock.Elapsed.TotalSeconds)) s$problem)" (-not $problem -and -not $app.HasExited)
}
function Add-SetupErrorCheck {
    $complaint = Join-Path $package 'fixture-export-error.txt'
    [IO.File]::WriteAllText($complaint, 'ERROR: 45 - Unable to read a value from this BIOS. ' * 9)
    try {
        Invoke-Control (Find-Id 'LoadFirmwareSettings')
        [void](Wait-For { (Get-Text 'FirmwareMessage') -like 'SCEWIN export exited 1.*' -and (Find-Id 'LoadFirmwareSettings').Current.IsEnabled } 'the export error')
    } finally { Remove-Item -LiteralPath $complaint }
    Add-LimitCheck 'Set up'
    foreach ($size in @(1366, 768), @(520, 600), @(1366, 1000)) {
        Set-Size $size[0] $size[1]
        Save-Shot "message-Setup-$($size[0])x$($size[1])"
        $height = [Math]::Round((Get-Scroller).Current.BoundingRectangle.Height)
        Add-Check "$($size[0])x$($size[1]): a long error leaves room to reach Load in Set up ($height px)" ((Test-Reached { Find-Id 'LoadFirmwareSettings' }) -and $height -ge 100)
    }
    foreach ($percent in 0..10) { if (Test-Shown 'LoadFirmwareSettings') { break }; Set-Scroll (10 * $percent) }
}
function Add-RevisitCheck {
    $manifest = Join-Path $package 'package.json'
    [void](Wait-For { (Get-Text 'FirmwareMessage') -like '*package.json*' -and (Find-Id 'LoadFirmwareSettings').Current.IsEnabled } 'the missing package error' 150)
    Set-Size 760 450
    Set-Scroll 100
    $away = -not (Test-Shown 'FirmwareMessage')
    $before = Get-ScrollPercent
    Open-Nav 'Home'
    [void](Wait-For { -not (Find-Id 'FirmwareStep') } 'leaving the BIOS page')
    Open-Nav 'Hardware'
    [void](Wait-For { Find-Id 'FirmwareStep' } 'the BIOS page')
    Start-Sleep -Milliseconds $PauseMs
    [void](Wait-For { (Find-Id 'LoadFirmwareSettings').Current.IsEnabled } 'the package to be read again' 150)
    Wait-Still
    $after = Get-ScrollPercent
    Add-Check "Coming back to the BIOS page with the same error keeps the scroll position (message out of view: $away, $before% then $after%)" ($away -and $before -gt 0 -and [Math]::Abs($after - $before) -lt 1 -and (Get-Text 'FirmwareMessage') -like '*package.json*')
    Set-Scroll 0
    Open-Nav 'Home'
    [void](Wait-For { -not (Find-Id 'FirmwareStep') } 'leaving the BIOS page')
    Move-Item -LiteralPath "$manifest.away" $manifest
    Open-Firmware
}
function Add-RepeatCheck {
    $backups = (Get-ChildItem -Path (Join-Path $firmwareRoot 'sessions\*\original.txt')).FullName
    $backups | ForEach-Object { Move-Item -LiteralPath $_ "$_.away" }
    try {
        foreach ($size in @(520, 600), @(1366, 500)) {
            Set-Size $size[0] $size[1]
            foreach ($press in 1, 2) {
                Set-Scroll 100
                $away = -not (Test-Shown 'FirmwareMessage')
                Invoke-Control (Wait-For { Find-Session } 'a saved BIOS session')
                Wait-Still
                $shown = (Get-Text 'FirmwareMessage') -like '*original.txt*' -and (Test-Shown 'FirmwareMessage')
            }
            Add-Check "$($size[0])x$($size[1]): the same error comes into view again in Set up (out of view before: $away)" ($away -and $shown)
        }
    } finally { $backups | ForEach-Object { Move-Item -LiteralPath "$_.away" $_ } }
}
function Find-Session {
    (Get-AppWindow).FindAll($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::ControlTypeProperty, $controls::ListItem))) |
        Where-Object { $_.Current.Name -like '*Restart pending' -and -not $_.Current.IsOffscreen } | Select-Object -First 1
}
function Add-MessageCheck {
    $backup = (Get-ChildItem -Path (Join-Path $firmwareRoot 'sessions\*\original.txt')).FullName
    foreach ($size in @(600, 810), @(520, 810), @(1366, 768)) {
        Set-Size $size[0] $size[1]
        Add-RoomCheck $size 'Review' 'ApplyFirmwareChanges'
        Invoke-Control (Find-Named 'Back to settings' $controls::Button)
        Open-Edit
        Set-Scroll 50
        Move-Item -LiteralPath $backup "$backup.away"
        try {
            Invoke-Control (Find-Id 'ReviewFirmwareChanges')
            [void](Wait-For { (Get-Text 'FirmwareMessage') -like '*original.txt*' -and (Find-Id 'ReviewFirmwareChanges').Current.IsEnabled } 'the missing file error')
            Add-RoomCheck $size 'Edit' 'ReviewFirmwareChanges'
            Set-Scroll 50
            Invoke-Control (Find-Id 'ReviewFirmwareChanges')
            Add-Check "$($size[0])x$($size[1]): the same error comes into view again in Edit" (Test-Soon { Test-Shown 'FirmwareMessage' })
            Set-Scroll 0
        } finally { Move-Item -LiteralPath "$backup.away" $backup }
        $script:experimental = Find-Id 'FirmwareExperimentalSettings'
        $open = $script:experimental.Current.IsEnabled
        Invoke-Control (Find-Id 'ReviewFirmwareChanges')
        Add-Check "$($size[0])x$($size[1]): the Experimental section is locked while Review is prepared" ($open -and (Test-Soon { -not $script:experimental.Current.IsEnabled }))
        [void](Wait-For { $apply = Find-Id 'ApplyFirmwareChanges'; $apply -and $apply.Current.IsEnabled } 'Apply')
    }
}
function Add-RoomCheck($Size, [string]$Step, [string]$Action) {
    $at = "$($Size[0])x$($Size[1]):"
    Wait-Still 10
    Save-Shot "message-$Step-$($Size[0])"
    $list = Get-Room $Action
    Add-Check "$at the message leaves room for the list in $Step ($($list.height) px)" ($list.height -ge 0.9 * $textScale)
    if ($Step -ne 'Edit') { return }
    Add-Check "$at the error is in view in Edit" (Test-Shown 'FirmwareMessage')
    $box = Test-ValueBox $list
    if ($textScale -ne 100) { foreach ($percent in 0..10) { if ($box) { break }; Set-Scroll (10 * $percent); $box = Test-ValueBox $list } }
    Add-Check "$at a whole value box is in view in Edit" $box
}
function Test-ValueBox($List) {
    $boxes = @($controls::ComboBox, $controls::Edit | ForEach-Object { (Get-AppWindow).FindAll($scope::Descendants, (New-Object Windows.Automation.PropertyCondition($element::ControlTypeProperty, $_))) } | ForEach-Object { $_.Current } | Where-Object { $_.Name -match '^(Fixture|Extra) ' -and -not $_.IsOffscreen })
    [bool]($boxes | Where-Object { $_.BoundingRectangle.Height -ge 30 -and $_.BoundingRectangle.Top -ge $List.top -and $_.BoundingRectangle.Bottom -le $List.bottom })
}
function Wait-Load {
    Invoke-Control (Wait-For { $load = Find-Id 'LoadFirmwareSettings'; if ($load -and $load.Current.IsEnabled -and -not $load.Current.IsOffscreen) { $load } } 'Load BIOS settings' 60)
}
function Wait-Written {
    [void](Wait-For { @(Get-ChildItem -Path (Join-Path $firmwareRoot 'sessions\*\journal.json') -ErrorAction SilentlyContinue | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json).status -ne 'importing' }).Count } 'the fixture write to finish')
}
function Get-Calls([string]$Kind) {
    $log = Join-Path $package 'calls.log'
    if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log | Where-Object { $_.StartsWith($Kind + '|') }).Count } else { 0 }
}

try {
    $exe = Get-ChildItem -LiteralPath (Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\bin') -Recurse -Filter 'RooIndustries.OptimizationSuite.App.exe' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if (-not $exe) { throw 'Build the app with -p:RooIndustriesTestHooks=true first.' }
    $assembly = [IO.File]::ReadAllBytes((Join-Path $exe.DirectoryName 'RooIndustries.OptimizationSuite.App.dll'))
    $hook = 'ROO_INDUSTRIES_TEST_FIRMWARE_ROOT'
    if (-not ([Text.Encoding]::Unicode.GetString($assembly).Contains($hook) -or [Text.Encoding]::Unicode.GetString($assembly, 1, $assembly.Length - 1).Contains($hook))) { throw 'This app build has no fixture firmware root, so it could reach a real BIOS. Rebuild it with test hooks.' }

    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    [IO.Directory]::CreateDirectory($fixture) | Out-Null
    & $compiler /nologo /target:exe /platform:x64 ('/out:' + (Join-Path $fixture 'SCEWIN64.exe')) (Join-Path $root 'tools\validation\fixtures\FirmwareHelperFixture.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile the file-only firmware fixture' }
    [IO.File]::WriteAllText((Join-Path $fixture 'fixture-authority.txt'), 'roo-industries-firmware-cli-fixture/v1')
    $package = (& $DotNetPath run --no-build --project (Join-Path $root 'tools\validation\AppSweepUi\AppSweepUi.csproj') --configuration Release -- firmware-fixture $fixture $firmwareRoot | Select-Object -Last 1).Trim()
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $package 'package.json'))) { throw 'Could not prepare the fixture SCEWIN package.' }
    $hold = Join-Path $package 'fixture-import-hold.txt'
    [IO.File]::WriteAllText((Join-Path $package 'fixture-extra-settings.txt'), '300')
    $version = (Get-Content -Raw -LiteralPath (Join-Path $package 'package.json') | ConvertFrom-Json).version
    $expectedPackage = $(if ($version -eq 'Not specified') { 'SCEWIN' } else { 'SCEWIN ' + $version }) + ' ' + [char]0x00B7 + ' Ready'

    [void](Wait-For { -not (Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue) } 'another app window to close' 600)
    $env:ROO_INDUSTRIES_TEST_FIRMWARE_ROOT = $firmwareRoot
    $env:ROO_INDUSTRIES_INITIAL_NAV = 'bios'
    Move-Item -LiteralPath (Join-Path $package 'package.json') (Join-Path $package 'package.json.away')
    $app = Start-Process -FilePath $exe.FullName -WorkingDirectory $exe.DirectoryName -PassThru
    Remove-Item Env:ROO_INDUSTRIES_TEST_FIRMWARE_ROOT, Env:ROO_INDUSTRIES_INITIAL_NAV
    $window = Wait-For { Get-AppWindow } 'the app window' 90
    [void][RooIndustriesFirmwarePageUi]::SetForegroundWindow([IntPtr]$window.Current.NativeWindowHandle)
    $size = (Get-AppWindow).Current.BoundingRectangle
    Add-RevisitCheck
    [void](Wait-For { (Get-Text 'FirmwarePackageStatus') -ne '' } 'the SCEWIN package status' 150)
    $shownPackage = Get-Text 'FirmwarePackageStatus'
    if ($shownPackage -ne $expectedPackage) { throw "The BIOS page is not using the fixture package (shows '$shownPackage'). Nothing was loaded." }

    Add-ScrollCheck 'Set up' { Find-Named 'Saved BIOS sessions' $controls::Text }
    Add-SetupErrorCheck
    Wait-Load
    [void](Wait-For { Find-Named 'Fixture option' $controls::ComboBox } 'the loaded settings' 60)
    Add-Check 'Edit shows no line that only explains or repeats' (-not (Get-Text 'FirmwareMessage') -and (Find-Named 'Not tested' $controls::Text) -and -not (Find-Named 'This setting has not been tested.' $controls::Text))
    Add-ScrollCheck 'Edit' { Find-Named 'Extra setting 300' $controls::ComboBox } 'ReviewFirmwareChanges'
    Add-KeyCheck
    Add-ResizeCheck
    [void][RooIndustriesFirmwarePageUi]::SetWindowPos([IntPtr](Get-AppWindow).Current.NativeWindowHandle, [IntPtr]::Zero, [int]$size.Left, [int]$size.Top, [int]$size.Width, [int]$size.Height, 4)
    Wait-Still
    Set-Choice 'Fixture option' 'On'
    Set-Number 'Fixture delay' '9'
    Start-Frames
    [void](Add-Checkpoint '01-picked')
    Open-Nav 'Home'
    [void](Wait-For { -not (Find-Id 'FirmwareStep') } 'leaving the BIOS page')
    Start-Sleep -Milliseconds $PauseMs
    Open-Firmware
    $back = Add-Checkpoint '02-back-after-editing'
    Add-Check 'Coming back after leaving mid-edit keeps the picked values' ($back.step -eq '2  Edit settings' -and $back.option -eq 'On' -and $back.delay -eq '9')

    if ($back.step -ne '2  Edit settings') {
        Wait-Load
        [void](Wait-For { Find-Named 'Fixture option' $controls::ComboBox } 'the loaded settings' 60)
        Set-Choice 'Fixture option' 'On'
        Set-Number 'Fixture delay' '9'
    }
    Invoke-Control (Wait-For { $review = Find-Id 'ReviewFirmwareChanges'; if ($review -and $review.Current.IsEnabled) { $review } } 'Review changes')
    [void](Wait-For { $apply = Find-Id 'ApplyFirmwareChanges'; $apply -and $apply.Current.IsEnabled } 'Apply')
    Add-ScrollCheck 'Review' { Find-Named 'Fixture delay' $controls::Text } 'ApplyFirmwareChanges'
    Add-MessageCheck
    [void][RooIndustriesFirmwarePageUi]::SetWindowPos([IntPtr](Get-AppWindow).Current.NativeWindowHandle, [IntPtr]::Zero, [int]$size.Left, [int]$size.Top, [int]$size.Width, [int]$size.Height, 4)
    Wait-Still
    Invoke-Control (Find-Id 'ApplyFirmwareChanges')
    [IO.File]::WriteAllText($hold, 'held by the BIOS page UI run')
    Invoke-Control (Wait-For { Find-DialogButton 'Apply 2 changes' } 'the write confirmation')
    [void](Wait-For { (Get-Calls '/i') -eq 1 } 'the fixture write to start')
    [void](Add-Checkpoint '03-writing')
    Add-LimitCheck 'Review during a write'
    Set-Size 1366 1000
    Open-Nav 'Home'
    [void](Wait-For { -not (Find-Id 'FirmwareStep') } 'leaving the BIOS page')
    Start-Sleep -Milliseconds $PauseMs
    Open-Firmware
    $during = Add-Checkpoint '04-back-during-write'
    Add-Check 'Coming back during a write shows it still running' ($during.step -eq '3  Review changes' -and $during.message -eq $writing -and -not $during.loadShown -and -not $during.startOverEnabled)
    if ($during.loadShown) {
        Wait-Load
        [void](Wait-For { (Get-Text 'FirmwareMessage') -ne '' -and (Find-Id 'LoadFirmwareSettings').Current.IsEnabled } 'the Load attempt to end')
    }
    $load = Add-Checkpoint '05-load-during-write'
    Add-Check 'Load during a write starts nothing and shows no file-lock error' ($load.message -notlike '*another process*' -and (Get-Calls '/i') -eq 1)

    Remove-Item -LiteralPath $hold
    Wait-Written
    $result = Add-Checkpoint '06-result'
    Add-Check 'The write result and restart prompt appear once on the page' ($result.step -eq '4  Restart and check' -and $result.restartShown -and [bool](Find-Named 'Changes saved. Restart when ready.' $controls::Text) -and (Get-Calls '/i') -eq 1)
    Stop-Frames

    Open-Nav 'Tools'
    $tools = $true
    try { [void](Wait-For { (Find-Id 'ToolSearch') -and -not (Find-Id 'BiosTab') } 'the Tools page' 5) } catch { $tools = $false }
    Add-Check 'The Tools item opens the tools list from the BIOS page, without the Hardware tabs' $tools
    Save-Shot '07-tools-item'

    if ($Label -eq 'after') {
        Open-Firmware
        Invoke-Control (Wait-For { $over = Find-Id 'FirmwareStartOver'; if ($over -and $over.Current.IsEnabled) { $over } } 'Start over')
        Wait-Load
        [void](Wait-For { Find-Named 'Fixture delay' $controls::Edit } 'the loaded settings' 60)
        Set-Number 'Fixture delay' '7'
        Invoke-Control (Wait-For { $over = Find-Id 'FirmwareStartOver'; if ($over -and $over.Current.IsEnabled) { $over } } 'Start over')
        [void](Wait-For { Find-Named 'Keep editing' $controls::Button } 'the discard question')
        Start-Sleep -Milliseconds $PauseMs
        Save-Shot '08-discard-question'
        Invoke-Control (Find-DialogButton 'Discard changes')
        [void](Wait-For { Test-Shown 'LoadFirmwareSettings' } 'the first step')
        $discarded = Add-Checkpoint '09-discarded'
        Add-Check 'Start over discards picks on purpose' (($discarded.step -replace '\u00a0', ' ') -like '1  Set up*' -and $discarded.loadShown -and (Get-Calls '/i') -eq 1)
        Add-RepeatCheck
    }
}
catch {
    $failure = $_
    Add-Check ('UI run finished: ' + $_.Exception.Message) $false
}
$late = @()
foreach ($cleanup in @(
        { if ($hold -and (Test-Path -LiteralPath $hold)) { Remove-Item -LiteralPath $hold; [void](Wait-For { -not (Get-Process | Where-Object { $_.Path -like "$firmwareRoot*" }) } 'the fixture tool to stop') } },
        { try { Stop-Frames } catch { Write-Verbose ('Frame capture stopped: ' + $_.Exception.Message) } },
        { if ($app -and -not $app.HasExited) { [void]$app.CloseMainWindow(); if (-not $app.WaitForExit(20000)) { Stop-Process -Id $app.Id -Force } } },
        { if (Test-Path -LiteralPath $firmwareRoot) { Remove-Item -LiteralPath $firmwareRoot -Recurse -Force } },
        { if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force } },
        { [ordered]@{ label = $Label; checkpoints = $checkpoints; checks = $checks } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $OutRoot 'ui-result.json') -Encoding UTF8 })) {
    try { & $cleanup }
    catch {
        Add-Check ('Cleanup finished: ' + $_.Exception.Message) $false
        if ($failure) { $late += $_.Exception.Message } else { $failure = $_ }
    }
}
Write-Output ('Evidence: ' + $OutRoot)
if ($late.Count) { throw ($failure.Exception.Message + ' Later errors: ' + ($late -join '; ')) }
if ($failure) { throw $failure }
if (@($checks | Where-Object { -not $_.passed }).Count) { exit 1 }
