param([Parameter(Mandatory)][string]$App)
. (Join-Path $PSScriptRoot '..\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class RowAlignmentWindow {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
}
'@
[void][RowAlignmentWindow]::SetProcessDPIAware()
$A=[Windows.Automation.AutomationElement];$TS=[Windows.Automation.TreeScope];$CT=[Windows.Automation.ControlType]
$states='Restart needed','Not available here',"Couldn't check",'Needs repair'
$script:failures=[Collections.Generic.List[string]]::new()
$script:checked=0
function Wait-For([scriptblock]$Probe,[string]$What){
    $deadline=[DateTime]::UtcNow.AddSeconds(120)
    while([DateTime]::UtcNow -lt $deadline){$found=& $Probe;if($found){return $found};Start-Sleep -Milliseconds 200}
    throw "Timed out waiting for $What."
}
function Find([string]$Id){$script:window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))}
function Find-Kind($Root,$Kind){@($Root.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$Kind)))}
function Get-Box($Element){
    $box=$Element.Current.BoundingRectangle
    if($box.IsEmpty){return}
    [pscustomobject]@{Left=($box.Left-$script:origin)/$script:scale;Right=($box.Right-$script:origin)/$script:scale;Top=$box.Top/$script:scale;Bottom=$box.Bottom/$script:scale}
}
function Get-Middle($Element){$box=Get-Box $Element;($box.Top+$box.Bottom)/2}
function Assert-Edge([string]$What,[double[]]$Edges){
    if(-not $Edges){$script:failures.Add("$What was not on screen.");return}
    $script:checked+=$Edges.Count
    $range=$Edges|Measure-Object -Minimum -Maximum
    $seen=($Edges|ForEach-Object {[Math]::Round($_,1)}|Sort-Object -Unique) -join ', '
    if($range.Maximum-$range.Minimum -gt 1){$script:failures.Add("$What does not line up: $seen")}else{Write-Output "$What lines up at $seen ($($Edges.Count))"}
}
function Assert-Room([string]$What,$List,[double[]]$Edges){
    if(-not $Edges){$script:failures.Add("$What showed no buttons to measure the scroll bar room from.");return}
    $script:checked++
    $room=[Math]::Round((Get-Box $List).Right-($Edges|Measure-Object -Maximum).Maximum,1)
    if($room -lt 12){$script:failures.Add("$What leaves $room px for the scroll bar, which covers its buttons.")}else{Write-Output "$What leaves $room px for the scroll bar"}
}
function Set-Size([int]$Width,[int]$Height){
    [void][RowAlignmentWindow]::ShowWindow($script:handle,9)
    [void][RowAlignmentWindow]::SetWindowPos($script:handle,[IntPtr]::Zero,0,0,[int]($Width*$script:scale),[int]($Height*$script:scale),4)
    Start-Sleep -Seconds 1
    $script:origin=$script:window.Current.BoundingRectangle.Left
}
function Wait-Page{Wait-For {$refresh=Find 'WindowsTweaksRefresh';$refresh -and $refresh.Current.IsEnabled} 'the Windows page'|Out-Null}
function Test-Rows([string]$Size,[bool]$StateBelow){
    $titles=@();$details=@();$switches=@();$beside=@();$below=@();$middles=@()
    foreach($row in Find-Kind (Find 'WindowsTweaksList') $CT::ListItem){
        if($row.Current.IsOffscreen){continue}
        $texts=@(Find-Kind $row $CT::Text)
        if(-not $texts){continue}
        $title=Get-Box $texts[0]
        if(-not $title){continue}
        $titles+=$title.Left
        foreach($state in $texts|Where-Object {$_.Current.Name -in $states}){
            $box=Get-Box $state
            if($box.Top -ge $title.Bottom-1){$below+=$box.Left}else{$beside+=$box.Left}
        }
        $controls=@(Find-Kind $row $CT::Button|Where-Object {$_.Current.HelpText -in 'Setting details','Select this change for review'}|ForEach-Object {Get-Middle $_})
        if($texts.Count -eq 1){$controls+=Get-Middle $texts[0]}
        Assert-Edge "$Size row $($middles.Count+1) middle" $controls
        $middles+=$controls[0]
        $details+=@(Find-Kind $row $CT::Button|Where-Object {$_.Current.HelpText -eq 'Setting details'}|ForEach-Object {(Get-Box $_).Left})
        $switches+=@(Find-Kind $row $CT::Button|Where-Object {$_.Current.HelpText -eq 'Select this change for review'}|ForEach-Object {(Get-Box $_).Right})
    }
    Assert-Edge "$Size setting titles" $titles
    Assert-Edge "$Size details buttons" $details
    Assert-Edge "$Size switches" $switches
    if($StateBelow){
        if($beside){$script:failures.Add("$Size shows state text beside the title.")}
        if($below){Assert-Edge "$Size state text under the titles" ($below+$titles)}
    }else{
        if($below){$script:failures.Add("$Size shows state text under the title.")}
        if($beside){Assert-Edge "$Size state text" $beside}
    }
    [pscustomobject]@{Switches=$switches;Middle=$middles[0];Titles=$titles}
}
$names='ROO_INDUSTRIES_INITIAL_NAV','ROO_INDUSTRIES_TEST_TWEAK_RECOVERY'
$before=@{};foreach($name in $names){$before[$name]=[Environment]::GetEnvironmentVariable($name)}
$fixture='Software\RooIndustriesTweakTests\'+[Guid]::NewGuid().ToString('N')
try{
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows';$env:ROO_INDUSTRIES_TEST_TWEAK_RECOVERY="$fixture\Recovery"
    $process=Start-Process -FilePath $App -PassThru
    $script:window=Wait-For {$A::RootElement.FindFirst($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$process.Id))} 'the app window'
    $script:handle=[IntPtr]$window.Current.NativeWindowHandle
    $script:scale=[RowAlignmentWindow]::GetDpiForWindow($handle)/96
    Wait-Page
    foreach($width in 1366,760){
        Set-Size $width 768
        $rows=(Test-Rows $width ($width -lt 900))
        $rows|Where-Object {$_ -is [string]}
        $rows=$rows|Where-Object {$_ -isnot [string]}
        $refresh=(Get-Box (Find 'WindowsTweaksRefresh')).Right;$review=(Get-Box (Find 'WindowsTweaksPreview')).Right
        Assert-Edge "$width right edge" (@($refresh,$review)+$rows.Switches)
        Assert-Room $width (Find 'WindowsTweaksList') $rows.Switches
        $status=(Get-Box (Find 'WindowsTweaksStatus')).Left
        $heading=(Get-Box (Find-Kind $window $CT::Text|Where-Object {$_.Current.Name -eq 'Windows'}|Select-Object -First 1)).Left
        if($width -ge 900){
            $first=Get-Box (Find-Kind (Find 'WindowsTweakSections') $CT::ListItem|Select-Object -First 1)
            $advanced=Find-Kind $window $CT::CheckBox|Where-Object {$_.Current.Name -eq 'Show advanced' -and -not $_.Current.IsOffscreen}|Select-Object -First 1
            Assert-Edge "$width left edge" $heading,$status,$first.Left,(Get-Box $advanced).Left
            Assert-Edge "$width first category and first setting" (($first.Top+$first.Bottom)/2),$rows.Middle
        }else{Assert-Edge "$width left edge" (@($heading,$status)+$rows.Titles)}
    }
    Set-Size 1366 768
    $advanced=Find-Kind $window $CT::CheckBox|Where-Object {$_.Current.Name -eq 'Show advanced' -and -not $_.Current.IsOffscreen}|Select-Object -First 1
    $toggle=$advanced.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    $toggle.Toggle();Start-Sleep -Seconds 1
    try{
        Test-Rows 'Advanced' $false|Where-Object {$_ -is [string]}
        foreach($width in 1366,760){
            Set-Size $width 768
            $list=Find 'WindowsTweaksList'
            $switches=@(Find-Kind $list $CT::Button|Where-Object {$_.Current.HelpText -eq 'Select this change for review' -and -not $_.Current.IsOffscreen}|ForEach-Object {(Get-Box $_).Right})
            Assert-Edge "Advanced $width right edge" (@((Get-Box (Find 'WindowsTweaksRefresh')).Right,(Get-Box (Find 'WindowsTweaksPreview')).Right)+$switches)
            Assert-Room "Advanced $width" $list $switches
        }
    }finally{Set-Size 1366 768;$toggle.Toggle()}
    $tools=Find-Kind $window $CT::ListItem|Where-Object {$_.Current.Name -eq 'Tools'}|Select-Object -First 1
    $tools.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $list=Wait-For {$found=Find 'ToolGrid';if($found -and @(Find-Kind $found $CT::Button).Count -gt 2){$found}} 'the tools'
    foreach($width in 1366,760){
        Set-Size $width 768
        $buttons=@(Find-Kind $list $CT::Button|Where-Object {-not $_.Current.IsOffscreen}|ForEach-Object {(Get-Box $_).Right})
        Assert-Edge "Tools $width right edge" (@((Get-Box (Find 'RefreshTools')).Right)+$buttons)
        Assert-Room "Tools $width" $list $buttons
    }
}finally{
    if($process -and -not $process.HasExited){[void]$process.CloseMainWindow();if(-not $process.WaitForExit(15000)){$process.Kill()}}
    foreach($name in $names){[Environment]::SetEnvironmentVariable($name,$before[$name])}
}
if($failures.Count){throw ($failures -join [Environment]::NewLine)}
"Row alignment checks passed: $checked positions."
