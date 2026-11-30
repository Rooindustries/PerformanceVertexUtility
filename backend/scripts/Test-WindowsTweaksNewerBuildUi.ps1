param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[int]$Build=0)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$catalog=Get-Content -LiteralPath (Join-Path $root 'backend\catalogs\windows-tweaks.json') -Raw|ConvertFrom-Json
if($Build -eq 0){$Build=[int]$catalog.checkedThroughBuild+100}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-newer-build-ui-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$fixture=Join-Path $work 'windows.json'
$points=Join-Path $work 'restore-points.json'
$switches=Join-Path $work 'newer-build-switch.json'
$settings=Join-Path (Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite') 'settings'
$customFiles=@('custom-windows-settings.json','custom-windows-settings.json.previous.json')
$saved=@{}
$app=$null
$failures=[Collections.Generic.List[string]]::new()
$dot=' '+[char]0x00B7+' '
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class RooIndustriesNewerBuildUi {
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
'@
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
$CT=[Windows.Automation.ControlType]
function Check([bool]$Condition,[string]$Name){
    if($Condition){Write-Output ('PASS '+$Name)}else{Write-Output ('FAIL '+$Name);$failures.Add($Name)}
}
function Wait-Until([scriptblock]$Probe,[string]$What,[int]$Seconds=120){
    $deadline=[DateTime]::UtcNow.AddSeconds($Seconds)
    while([DateTime]::UtcNow -lt $deadline){
        try{$value=& $Probe}catch{$value=$null}
        if($value){return $value}
        Start-Sleep -Milliseconds 250
    }
    throw ('Timed out waiting for '+$What)
}
function Invoke-Host([string]$Command,[hashtable]$Request){
    $hostDll=Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll'
    $output=($Request|ConvertTo-Json -Depth 10)|& $DotNetPath $hostDll $Command '-'
    if($LASTEXITCODE -ne 0){throw ('Host '+$Command+' failed: '+($output -join ' '))}
}
function Get-Window{
    $condition=[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id)
    $A::RootElement.FindFirst($TS::Children,$condition)
}
function Find-Id([string]$Id){
    (Get-Window).FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,$Id))
}
function Find-Named([string]$Name){
    (Get-Window).FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name))
}
function Get-Status{(Find-Id 'WindowsTweaksStatus').Current.Name}
function Wait-Ready{
    Wait-Until {$button=Find-Id 'WindowsTweaksRefresh';$button -and $button.Current.IsEnabled} 'the page to finish loading' 300
}
function Invoke-Element($Element){$Element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()}
function Read-FixtureValue([string]$KeySuffix,[string]$Name){
    $document=Get-Content -LiteralPath $fixture -Raw|ConvertFrom-Json
    foreach($key in $document.keys.PSObject.Properties){
        if(-not $key.Value.nativeKey.EndsWith($KeySuffix,[StringComparison]::OrdinalIgnoreCase)){continue}
        $value=$key.Value.values.PSObject.Properties[$Name.ToUpperInvariant()]
        if($value){return [BitConverter]::ToUInt32([Convert]::FromBase64String($value.Value.bytes),0)}
    }
    $null
}
function Submit-Review([scriptblock]$Open,[string]$What){
    & $Open
    $approval=Wait-Until {
        $box=Find-Named '2. Yes, these changes look right'
        if($box -and $box.Current.IsEnabled){$box}
    } ('the review of '+$What)
    $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Invoke-Element (Wait-Until {$apply=Find-Id 'WindowsTweaksApply';if($apply.Current.IsEnabled){$apply}} 'Apply')
    Wait-Until {
        $text=Get-Status
        if($text -in 'Windows settings saved','Profile saved' -or $text -match 'failed|attention|not confirmed|Couldn'){$text}
    } ('Apply of '+$What) 180
}
function Find-InApp([string]$Name){
    $windows=$A::RootElement.FindAll($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
    foreach($window in @($windows)){
        $found=$window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::NameProperty,$Name))
        if($found){return $found}
    }
    $null
}
function Choose-Preset([string]$Search,[string]$Name){
    $box=Wait-Until {Find-Id 'WindowsTweaksPreset'} 'the preset box'
    $edit=$box.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Edit))
    [RooIndustriesNewerBuildUi]::SetForegroundWindow([IntPtr]::new([long](Get-Window).Current.NativeWindowHandle))|Out-Null
    $edit.SetFocus()
    [Windows.Forms.SendKeys]::SendWait($Search)
    $item=Wait-Until {Find-InApp $Name} ('the '+$Name+' suggestion')
    $walker=[Windows.Automation.TreeWalker]::ControlViewWalker
    while($item -and $item.Current.ControlType -ne $CT::ListItem){$item=$walker.GetParent($item)}
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Until {$text=Get-Status;if($text -like '*preset choice*added'){$text}} ('the '+$Name+' preset to queue')
}
function Get-Sections{
    $condition=[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::ListItem)
    @((Find-Id 'WindowsTweakSections').FindAll($TS::Children,$condition))
}
function Get-SectionRows{
    $counts=[ordered]@{}
    foreach($section in Get-Sections){
        $name=$section.Current.Name
        $section.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Wait-Until {(Find-Id 'WindowsTweakSectionTitle').Current.Name -eq $name} ('the '+$name+' group') 20|Out-Null
        $count=Wait-Until {
            $all=(Get-Window).FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Text))
            @($all|Where-Object {$_.Current.Name -match '^\d+ settings?$'})[0]
        } ('the '+$name+' setting count') 20
        $counts[$name]=[int]($count.Current.Name -replace '\D','')
    }
    $counts
}
function Start-App([int]$AppBuild){
    $document=Get-Content -LiteralPath $fixture -Raw|ConvertFrom-Json
    $document.context.windowsBuild=$AppBuild
    [IO.File]::WriteAllText($fixture,($document|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
    $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    Wait-Until {$w=Get-Window;if($w -and (Find-Id 'WindowsTweaksList')){$w}} 'the Windows tweaks page' 240|Out-Null
    Wait-Ready|Out-Null
}
function Stop-App{
    if($script:app -and -not $script:app.HasExited){
        $script:app.CloseMainWindow()|Out-Null
        if(-not $script:app.WaitForExit(20000)){$script:app.Kill();$script:app.WaitForExit()}
    }
}
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend') | Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory|Where-Object Name -notin 'native','bin','state'
    $backend|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    foreach($name in $customFiles){
        $path=Join-Path $settings $name
        if(Test-Path -LiteralPath $path){$saved[$name]=[IO.File]::ReadAllBytes($path)}
    }
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $hostOut=Join-Path $appRoot 'backend\bin\optimizer'
    $hookArgs=@('-p:RooIndustriesTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject --configuration Debug --self-contained false -o $hostOut @hookArgs
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App\RooIndustries.OptimizationSuite.App.csproj'
    $appOut=Join-Path $work 'app\'
    $appArgs=@('--configuration','Debug','-p:Platform=x64','-p:WindowsAppSDKSelfContained=true',"-p:OutDir=$appOut")
    & $DotNetPath build $appProject @appArgs @hookArgs
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $releaseOut=Join-Path $work 'release\'
    & $DotNetPath build $hostProject --configuration Release "-p:OutDir=$releaseOut" '--disable-build-servers' '-v' 'q'
    if($LASTEXITCODE -ne 0){throw 'The helper release build failed'}
    $releaseText=[Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes((Join-Path $releaseOut 'Optimizer.Core.dll')))
    Check (-not $releaseText.Contains('ROO_INDUSTRIES_TEST_RESTORE_POINTS')) 'A release build carries no restore-point fixture hook'
    & $DotNetPath build $appProject --configuration Release -p:Platform=x64 "-p:OutDir=$releaseOut" '--disable-build-servers' '-v' 'q'
    if($LASTEXITCODE -ne 0){throw 'The app release build failed'}
    $appRelease=[Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes((Join-Path $releaseOut 'RooIndustries.OptimizationSuite.App.dll')))
    Check (-not $appRelease.Contains('ROO_INDUSTRIES_TEST_TWEAK_FIXTURE')) 'A release build carries no tweak fixture hook'
    Invoke-Host 'tweak-fixture-create' @{schemaVersion=1;repoRoot=$appRoot;fixturePath=$fixture;confirm=$true}
    $switch=@{Type='Registry';Header='Newer build switch';Params=@{Section='User';Path='Software\RooIndustriesNewerBuildUi'}}
    $switch.Params.Name='Newer';$switch.Params.ValueOn='1';$switch.Params.ValueOff='0';$switch.Params.ValueKind='DWord'
    [IO.File]::WriteAllText($switches,(@{switches=@{newer=$switch}}|ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
    $env:ROO_INDUSTRIES_TEST_RESTORE_POINTS=$points
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows'
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $checked=[int]$catalog.checkedThroughBuild
    Start-App $checked
    $expected=Get-SectionRows
    Stop-App
    Start-App $Build
    $seen=Get-SectionRows
    Check ($seen.Count -gt 1) ('The page shows its tweak groups on Windows build '+$Build)
    Check (($seen.Values|Measure-Object -Sum).Sum -gt 0) ('The page lists settings it can change on Windows build '+$Build)
    foreach($name in @($expected.Keys)){
        $same=$name+' lists the same '+$expected[$name]+' settings on build '+$Build+' as on build '+$checked
        Check ($seen[$name] -eq $expected[$name]) ($same+': '+$seen[$name])
    }
    (Get-Sections)[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $advanced=Find-Named 'Show advanced options'
    $advanced.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    $tools=Wait-Until {Find-Id 'WindowsTweaksProfileTools'} 'the profiles and tools panel'
    $tools.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Wait-Until {$button=Find-Id 'WindowsImportChoices';$button -and $button.Current.IsEnabled} 'the tools'|Out-Null
    $preset='Gaming toggles'+$dot+'Fullscreen Optimizations'+$dot+'disabled'
    Choose-Preset 'Fullscreen Optimizations' $preset|Out-Null
    $status=Submit-Review {Invoke-Element (Find-Id 'WindowsTweaksPreview')} 'the preset'
    Check ($status -eq 'Windows settings saved') ('The '+$preset+' preset applies on Windows build '+$Build+': '+$status)
    Check ((Read-FixtureValue '\System\GameConfigStore' 'GameDVR_FSEBehaviorMode') -eq 2) 'The preset writes its values'
    $status=Submit-Review {Invoke-Element (Wait-Until {$b=Find-Id 'WindowsTweaksRestore';if($b.Current.IsEnabled){$b}} 'Undo')} 'undo'
    Check ($status -eq 'Windows settings saved') ('Undo of the preset finishes on Windows build '+$Build+': '+$status)
    Check ($null -eq (Read-FixtureValue '\System\GameConfigStore' 'GameDVR_FSEBehaviorMode')) 'Undo removes the preset values'
    Invoke-Element (Find-Id 'WindowsRestorePoints')
    Invoke-Element (Wait-Until {Find-Named ('Create restore point'+[char]0x2026)} 'the restore point menu')
    $fresh=Wait-Until {Find-Named 'Allow a new point even if Windows created one recently'} 'the restore point dialog'
    $fresh.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Invoke-Element (Find-Id 'PrimaryButton')
    $status=Wait-Until {$text=Get-Status;if($text -notlike 'Creating*'){$text}} 'the restore point' 120
    Check ($status -eq 'Windows restore point verified') ('A fresh restore point is created on Windows build '+$Build+': '+$status)
    Check ($null -eq (Read-FixtureValue '\SystemRestore' 'SystemRestorePointCreationFrequency')) 'The creation-frequency policy is restored'
    Wait-Ready|Out-Null
    Invoke-Element (Find-Id 'WindowsImportChoices')
    $dialog=Wait-Until {
        $windows=$A::RootElement.FindAll($TS::Children,[Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty,$app.Id))
        foreach($window in @($windows)){
            if($window.Current.ClassName -eq '#32770'){return $window}
            $inner=$window.FindFirst($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ClassNameProperty,'#32770'))
            if($inner){return $inner}
        }
    } 'the file picker'
    $edits=$dialog.FindAll($TS::Descendants,[Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Edit))
    $name=@($edits|Where-Object {$_.Current.AutomationId -eq '1148' -or $_.Current.Name -like 'File name*'})[0]
    if(-not $name){
        $dialog.FindAll($TS::Descendants,[Windows.Automation.Condition]::TrueCondition)|ForEach-Object {
            'DIALOG '+$_.Current.ControlType.ProgrammaticName+' | '+$_.Current.AutomationId+' | '+$_.Current.Name
        }
        throw 'The file picker has no file name box'
    }
    $name.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($switches)
    $open=$dialog.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty,'1'),
        [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty,$CT::Button)))
    Invoke-Element $open
    $status=Wait-Until {$text=Get-Status;if($text -match 'imported|import'){$text}} 'the import'
    Check ($status -eq 'Custom switches imported') ('The custom switch imports on Windows build '+$Build+': '+$status)
    Wait-Ready|Out-Null
    Choose-Preset 'Newer build switch' ('Newer build switch'+$dot+'On')|Out-Null
    $status=Submit-Review {Invoke-Element (Find-Id 'WindowsTweaksPreview')} 'the custom switch'
    Check ($status -eq 'Windows settings saved') ('The imported switch applies on Windows build '+$Build+': '+$status)
    Check ((Read-FixtureValue '\Software\RooIndustriesNewerBuildUi' 'Newer') -eq 1) 'The imported switch writes its value'
    $status=Submit-Review {Invoke-Element (Wait-Until {$b=Find-Id 'WindowsTweaksRestore';if($b.Current.IsEnabled){$b}} 'Undo')} 'undo'
    Check ($status -eq 'Windows settings saved') ('Undo of the imported switch finishes on Windows build '+$Build+': '+$status)
    Check ($null -eq (Read-FixtureValue '\Software\RooIndustriesNewerBuildUi' 'Newer')) 'Undo removes the imported value'
} catch {
    $failures.Add($_.Exception.Message)
    Write-Output ('FAIL '+$_.Exception.Message)
    if($app -and -not $app.HasExited -and (Get-Window)){
        (Get-Window).FindAll($TS::Descendants,[Windows.Automation.Condition]::TrueCondition)|ForEach-Object {
            try{'UI '+$_.Current.ControlType.ProgrammaticName+' | '+$_.Current.AutomationId+' | '+$_.Current.Name}catch{}
        }|Select-Object -First 200
    }
} finally {
    Stop-App
    foreach($name in $customFiles){
        $path=Join-Path $settings $name
        if($saved.ContainsKey($name)){[IO.File]::WriteAllBytes($path,$saved[$name])}
        elseif(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if($failures.Count){throw ('Newer build UI checks failed: '+($failures -join '; '))}
