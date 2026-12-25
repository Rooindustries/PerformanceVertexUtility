$applySeconds=600
function Get-Value([string]$Path,[string]$Name){$key=Microsoft.PowerShell.Management\Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue;if($key){$key.GetValue($Name,$null,'DoNotExpandEnvironmentNames')}}
function Set-Value([string]$Path,[string]$Name,$Value,[string]$Type){
    if($null -eq $Value){Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue;return}
    if(-not (Test-Path -LiteralPath $Path)){[void](New-Item -Path $Path -Force)}
    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type
}
function Invoke-Id([string]$Id){(Find $Id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
function Get-FocusId{$A::FocusedElement.Current.AutomationId}
function Test-Ready{$found=Find 'WindowsTweaksRefresh';$found -and $found.Current.IsEnabled}
function Set-Search([string]$Text){(Find 'WindowsTweaksSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($Text)}
function Get-Switch([string]$Id){[void](Test-Soon {Find "$Id.select"});Find "$Id.select"}
function Get-StatusReads{
    foreach($line in Get-Content -LiteralPath (Join-Path $dataRoot 'logs\app.log') -ErrorAction SilentlyContinue){
        if($line -match '^(\S+ \S+) \[timing\] tweak-status (\d+) ms'){
            $ended=[datetime]::ParseExact($Matches[1],'yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
            [pscustomobject]@{Started=$ended.AddMilliseconds(-[int]$Matches[2]);Ended=$ended}
        }
    }
}
function Get-ReviewNames{
    $list=@($script:window.FindAll($TS::Descendants,(New-Is $A::ControlTypeProperty $CT::ListItem))|Where-Object {-not $_.Current.IsOffscreen})
    @($list|ForEach-Object {$_.Current.Name}|Where-Object {$_ -match '→|WindowsChangeRow'})
}
function Get-ScrollBars{@($script:window.FindAll($TS::Descendants,(New-Is $A::ControlTypeProperty $CT::ScrollBar))|Where-Object {-not $_.Current.IsOffscreen -and -not $_.Current.BoundingRectangle.IsEmpty}).Count}
function Get-Writer{Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%Optimizer.Host%tweak-apply%' OR CommandLine LIKE '%Optimizer.Host%tweak-restore%'"}
function Confirm-Review{
    (Find 'WindowsTweaksApproval').GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    [void](Test-Soon {(Find 'WindowsTweaksApply').Current.IsEnabled});Invoke-Id 'WindowsTweaksApply'
    if(-not (Test-Soon {-not (Find-Back) -and (Test-Ready) -and (Get-Status) -match '^(Windows settings|Profile saved|Saved choices|Choices saved|Changes applied|Couldn)'} ($applySeconds+60))){throw "Apply did not finish: $(Get-Status)"}
    Get-Status
}
function Test-ProfileTyping{
    function Find-Advanced{$script:window.FindAll($TS::Descendants,(New-Is $A::NameProperty 'Show advanced'))|Where-Object {-not $_.Current.IsOffscreen}|Select-Object -First 1}
    [void](Test-Soon {Find-Advanced} 10);$toggle=(Find-Advanced).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    $on=$toggle.Current.ToggleState -eq 'On';if(-not $on){$toggle.Toggle()}
    [void](Test-Soon {Find 'WindowsTweaksProfileTools'} 10);$tools=(Find 'WindowsTweaksProfileTools').GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $tools.Expand();[void](Test-Soon {Find 'WindowsTweaksProfileName'} 10)
    $box=Find 'WindowsTweaksProfileName';$value=$box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    [void][NavigationWindow]::SetForegroundWindow($script:handle);$box.SetFocus();$before=$value.Current.Value
    foreach($name in 'my-settings-2','Windows settings-2'){
        [Windows.Forms.SendKeys]::SendWait('^a');foreach($key in $name.ToCharArray()){[Windows.Forms.SendKeys]::SendWait([string]$key);Start-Sleep -Milliseconds 80}
        Start-Sleep -Milliseconds 400
        Check "Typing a profile name key by key leaves it as typed ($name, shows $($value.Current.Value))" ($value.Current.Value -ceq $name)
        [Windows.Forms.SendKeys]::SendWait('^a{DEL}');[Windows.Forms.Clipboard]::SetText($name);[Windows.Forms.SendKeys]::SendWait('^v');Start-Sleep -Milliseconds 400
        Check "Pasting a profile name leaves it as pasted ($name, shows $($value.Current.Value))" ($value.Current.Value -ceq $name)
    }
    $value.SetValue($before);$tools.Collapse();(Find 'WindowsTweaksSearch').SetFocus()
    if(-not $on){$toggle.Toggle()}
}
function Test-DetailsWithoutText{
    $plain='windows.ff9ff1f1dc8c714b';Set-Search 'Notification Center';[void](Get-Switch $plain);Invoke-Id "$plain.details"
    $popup=New-Is $A::ClassNameProperty 'Flyout';[void](Test-Soon {$script:window.FindFirst($TS::Descendants,$popup)} 10);Start-Sleep -Milliseconds 600
    $lines=@(Find-Kind $script:window.FindFirst($TS::Descendants,$popup) $CT::Text|Where-Object {$_.Current.Name -and -not $_.Current.IsOffscreen}|ForEach-Object {Get-Box $_}|Sort-Object Top)
    $gaps=@(for($index=1;$index -lt $lines.Count;$index++){[int]($lines[$index].Top-$lines[$index-1].Bottom)})
    Check "The details of a setting without a text have no empty line (gaps $($gaps -join ', '))" ($gaps.Count -ge 2 -and ($gaps|Measure-Object -Maximum).Maximum -lt 16)
    [Windows.Forms.SendKeys]::SendWait('{ESC}');[void](Test-Soon {-not $script:window.FindFirst($TS::Descendants,$popup)} 5)
}
function Test-RegistrySearch{
    $id='windows.677967b3c07b235d';$key='SOFTWARE\Policies\Microsoft\Windows\DataCollection'
    foreach($start in 'HKLM','HKEY_LOCAL_MACHINE'){
        Set-Search 'no such setting';[void](Test-Soon {-not (Find "$id.select")} 10);Set-Search "$start\$key"
        Check "The Windows search finds a setting by a path that starts with $start" ([bool](Get-Switch $id))
    }
}
function Test-WindowsReview{
    $rate='windows.670228df8894e32e';$windowed='windows.2d6f1c41f1387e03'
    $graphics='HKCU:\Software\Microsoft\DirectX\UserGpuPreferences';$field='DirectXUserGlobalSettings'
    $guard='HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity'
    $access='HKCU:\Control Panel\Accessibility';$keptBars=Get-Value $access 'DynamicScrollbars'
    $kept=Get-Value $graphics $field;$keptGuard=Get-Value $guard 'WasEnabledBy';$hadGuard=Test-Path -LiteralPath $guard
    $off='VRROptimizeEnable=0;SwapEffectUpgradeEnable=0;'
    try{
        Set-Value $graphics $field $off 'String';Set-Value $guard 'WasEnabledBy' 1 'DWord';Set-Value $access 'DynamicScrollbars' 0 'DWord'
        Start-Window 'dashboard'
        [void](Wait-Preset);[void](Test-Soon {(Find 'HomePreset').Current.Name -match '\d'} 120)
        $shown=(Find 'HomePreset').Current.Name;$count=[int]($shown -replace '\D')
        Set-Value $guard 'WasEnabledBy' 0 'DWord'
        Start-Sleep -Seconds 12
        Open-Page 'Windows';[void](Test-Soon {Test-Ready} 60);Open-Page 'Home'
        $new=Test-Soon {[int]((Find 'HomePreset').Current.Name -replace '\D') -eq $count-1} 90
        Check "Home counts again on the next visit after a change outside the app ($shown, then $((Find 'HomePreset').Current.Name))" $new
        $reads=@(Get-StatusReads)
        foreach($visit in 1..3){Open-Page 'Settings';[void](Test-Soon {Find 'UpdateCheckButton'} 5);Open-Page 'Home';[void](Test-Soon {Test-Shown 'HomePreset'} 5)}
        Start-Sleep -Seconds 20;$later=@(Get-StatusReads|Select-Object -Skip $reads.Count)
        $gap=if($later){[int]($later[0].Started-$reads[-1].Ended).TotalSeconds}
        Check "Quick returns to Home start no new read of the settings within 10 seconds of the last ($($reads.Count) before, $($later.Count) new$(if($later){", the first $gap s after"}))" ($reads -and (-not $later -or $gap -ge 9))
        Open-Page 'Windows';[void](Test-Soon {Test-Ready} 60)
        Test-ProfileTyping
        Test-DetailsWithoutText
        Test-RegistrySearch
        Set-Search 'variable refresh rate';$first=Get-Switch $rate
        $row=[Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($first)
        while($row -and $row.Current.ControlType -ne $CT::ListItem){$row=[Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($row)}
        Check "A screen reader reads a setting's row by its name ($($row.Current.Name))" ($row.Current.Name -and $row.Current.Name -notlike '*WindowsTweakRow*')
        [void][NavigationWindow]::SetForegroundWindow($script:handle);(Find 'WindowsTweaksSearch').SetFocus()
        $reached=Test-Soon {[Windows.Forms.SendKeys]::SendWait('{TAB}');Start-Sleep -Milliseconds 150;(Get-FocusId) -eq "$rate.select"} 15
        $note=Test-Soon {$script:window.FindFirst($TS::Descendants,(New-Is $A::ControlTypeProperty $CT::ToolTip))} 4
        Check "A setting's switch shows no developer note when the keyboard reaches it" ($reached -and -not $note)
        $toggle=[Windows.Automation.TogglePattern]::Pattern
        $first.GetCurrentPattern($toggle).Toggle();[void](Test-Soon {(Find 'WindowsTweaksClear').Current.IsEnabled})
        (Find 'WindowsTweaksClear').SetFocus();[void](Test-Soon {(Get-FocusId) -eq 'WindowsTweaksClear'} 5)
        [Windows.Forms.SendKeys]::SendWait(' ');[void](Test-Soon {-not (Find 'WindowsTweaksClear').Current.IsEnabled});Start-Sleep -Milliseconds 600
        $focus=$A::FocusedElement;$at=$focus;$walker=[Windows.Automation.TreeWalker]::ControlViewWalker
        while($at -and $at.Current.AutomationId -notlike 'WindowsTweaks*'){$at=$walker.GetParent($at)}
        Check "After Clear the focus stays on the Windows page ($($focus.Current.Name))" ([bool]$at)
        if(Test-Shown 'WindowsTweaksRestore'){Check 'The apply and undo steps did not run, because this PC already has saved choices in the Windows settings profile' $false;return}
        foreach($pick in @($rate,'variable refresh rate'),@($windowed,'windowed game')){Set-Search $pick[1];(Get-Switch $pick[0]).GetCurrentPattern($toggle).Toggle();Start-Sleep -Milliseconds 300}
        Set-Search '';Invoke-Id 'WindowsTweaksPreview';[void](Test-Soon {Find-Back} 60)
        $lines=Get-ReviewNames;$status=Get-Status
        Check "The review lists both settings of one registry value ($status; $($lines -join ' | '))" ($status -eq '2 changes ready to review' -and $lines.Count -eq 2 -and @($lines -match ': Off → On$').Count -eq 2)
        $bars=Get-ScrollBars
        Check "A review that fits shows no scroll bar ($bars)" ($bars -eq 0)
        $done=Confirm-Review;$applied=Get-Value $graphics $field
        $detail=Find 'WindowsTweaksDetail';$parent=if($detail){[Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($detail)}
        $bars=if($parent){@(Find-Kind $parent $CT::ScrollBar|Where-Object {-not $_.Current.IsOffscreen}).Count}
        Check "A short text under the status shows no scroll bar ($($detail.Current.Name), $bars)" ($bars -eq 0)
        Check "Apply turns both on ($done; $off then $applied)" ($done -eq 'Windows settings saved' -and $applied -eq $off.Replace('=0','=1'))
        Invoke-Id 'WindowsTweaksRestore';[void](Test-Soon {Find-Back} 60);$lines=Get-ReviewNames;$status=Get-Status
        Check "The undo review lists both ($status; $($lines -join ' | '))" ($status -eq '2 changes ready to review' -and @($lines -match ': On → Off$').Count -eq 2)
        $done=Confirm-Review;$undone=Get-Value $graphics $field
        Check "Undo puts the value back and says so ($done; $undone)" ($done -eq 'Windows settings undone' -and $undone -eq $off)
    }finally{
        Stop-Window;Set-Value $access 'DynamicScrollbars' $keptBars 'DWord'
        if(-not (Test-Soon {-not (Get-Writer)} $applySeconds)){throw 'The helper that writes the settings is still running, so the old values were not put back.'}
        Set-Value $graphics $field $kept 'String';Set-Value $guard 'WasEnabledBy' $keptGuard 'DWord'
        if(-not $hadGuard -and (Test-Path -LiteralPath $guard)){Remove-Item -LiteralPath $guard}
    }
}
