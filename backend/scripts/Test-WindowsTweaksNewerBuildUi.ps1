param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE,[int]$Build=0)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\..\tools\validation\Shared\RegistryRedirect.ps1')
Assert-RooIndustriesDisposableMachine
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $root 'tools\validation\WindowsTweaksUi\SectionLayout.ps1')
. (Join-Path $root 'tools\validation\Shared\UiClick.Common.ps1')
$script:ClickPage='Windows'
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$catalogPath=Join-Path $root 'backend\catalogs\windows-tweaks.json'
$catalog=Get-Content -LiteralPath $catalogPath -Raw -Encoding UTF8|ConvertFrom-Json
$checked=[int]$catalog.checkedThroughBuild
if($Build -eq 0){$Build=$checked+100}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-newer-build-ui-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$markerKey='Software\RooIndustriesNewerBuildFixture-'+[guid]::NewGuid().ToString('N')
$fixture=Join-Path $work 'windows.json'
$points=Join-Path $work 'restore-points.json'
$switches=Join-Path $work 'newer-build-switch.json'
$data=Join-Path $work 'data'
$app=$null
$failures=[Collections.Generic.List[string]]::new()
$dot=' '+[char]0x00B7+' '
$utf8=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RooIndustriesNewerBuildUi {
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint flags);
 [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
 public static extern uint GetLongPathName(string s, StringBuilder l, uint n);
}
'@
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
$CT=[Windows.Automation.ControlType]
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
    $detail=''
    while([DateTime]::UtcNow -lt $deadline){
        try{$value=& $Probe;$detail=''}catch{$value=$null;$detail=': '+(Format-Failure $_)}
        if($value){return $value}
        Start-Sleep -Milliseconds 250
    }
    throw ('Timed out waiting for '+$What+$detail)
}
function Format-Failure($Failure){
    $location=$Failure.InvocationInfo
    'line '+$location.ScriptLineNumber+' ('+$location.Line.Trim()+'): '+$Failure.Exception.Message
}
function Has($Property,$Value){[Windows.Automation.PropertyCondition]::new($Property,$Value)}
function Get-AppWindows{@($A::RootElement.FindAll($TS::Children,(Has $A::ProcessIdProperty $app.Id)))}
function Get-Window{$A::RootElement.FindFirst($TS::Children,(Has $A::ProcessIdProperty $app.Id))}
function Find-Id([string]$Id){(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty $Id))}
function Find-Named([string]$Name){(Get-Window).FindFirst($TS::Descendants,(Has $A::NameProperty $Name))}
function Get-Status{(Find-Id 'WindowsTweaksStatus').Current.Name}
function Wait-Enabled([string]$Id,[string]$What,[int]$Seconds=120){
    Wait-Until {$found=Find-Id $Id;if($found -and $found.Current.IsEnabled){$found}} "$What ($Id)" $Seconds
}
function Wait-Ready{Wait-Enabled 'WindowsTweaksRefresh' 'the page to finish loading' 300|Out-Null}
function Send-Literal([string]$Text){[Windows.Forms.SendKeys]::SendWait(($Text -replace '[+^%~(){}\[\]]','{$0}'))}
function Focus-Window([IntPtr]$Handle){[RooIndustriesNewerBuildUi]::SetForegroundWindow($Handle)|Out-Null}
function Invoke-Host([string]$Command,[hashtable]$Request){
    $hostDll=Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll'
    $output=($Request|ConvertTo-Json -Depth 10)|& $DotNetPath $hostDll $Command '-'
    if($LASTEXITCODE -ne 0){throw ('Host '+$Command+' failed: '+($output -join ' '))}
}
function Read-FixtureValue([string]$KeySuffix,[string]$Name){
    $document=Get-Content -LiteralPath $fixture -Raw -Encoding UTF8|ConvertFrom-Json
    foreach($key in $document.keys.PSObject.Properties){
        if(-not $key.Value.nativeKey.EndsWith($KeySuffix,[StringComparison]::OrdinalIgnoreCase)){continue}
        $value=$key.Value.values.PSObject.Properties[$Name.ToUpperInvariant()]
        if($value){return [BitConverter]::ToUInt32([Convert]::FromBase64String($value.Value.bytes),0)}
    }
    $null
}
function Submit-Review([string]$OpenId,[string]$What){
    Invoke-Element (Wait-Until {Find-Id $OpenId} ('the button to review '+$What)) -Seconds 120
    $approval=Wait-Until {
        $box=Find-Named 'These changes look right'
        if($box -and $box.Current.IsEnabled){$box}
    } ('the review of '+$What)
    $approval.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Invoke-Element (Wait-Until {Find-Id 'WindowsTweaksApply'} 'Apply') -Seconds 120
    Wait-Until {
        $text=Get-Status
        $finished=$text -in 'Windows settings saved','Windows settings undone','Profile saved'
        if($finished -or $text -match 'failed|attention|not confirmed|Couldn'){$text}
    } ('Apply of '+$What) 180
}
function Find-InApp([string]$Name){
    foreach($window in Get-AppWindows){
        $found=$window.FindFirst($TS::Descendants,(Has $A::NameProperty $Name))
        if($found){return $found}
    }
    $null
}
function Choose-Preset([string]$Search,[string]$Name){
    $edit=Wait-Until {
        $box=Find-Id 'WindowsTweaksPreset'
        if($box){$box.FindFirst($TS::Descendants,(Has $A::ControlTypeProperty $CT::Edit))}
    } 'the WindowsTweaksPreset text box'
    Focus-Window ([IntPtr]::new([long](Get-Window).Current.NativeWindowHandle))
    $edit.SetFocus()
    $edit.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('')
    Send-Literal $Search
    $item=Wait-Until {Find-InApp $Name} ('the '+$Name+' suggestion')
    $walker=[Windows.Automation.TreeWalker]::ControlViewWalker
    while($item -and $item.Current.ControlType -ne $CT::ListItem){$item=$walker.GetParent($item)}
    if(-not $item){throw "No list item for the $Name suggestion"}
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Until {$text=Get-Status;if($text -match '^\d+ changes? picked$'){$text}} ('the '+$Name+' preset to queue')
}
function Get-Sections{
    Wait-Until {
        $list=Find-Id 'WindowsTweakSections'
        if($list){$list.FindAll($TS::Children,(Has $A::ControlTypeProperty $CT::ListItem))}
    } 'WindowsTweakSections list items' 20
}
function Get-SectionRows{
    $counts=[ordered]@{}
    foreach($section in Get-Sections){
        $name=$section.Current.Name
        $section.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Wait-Until {(Find-Id 'WindowsTweaksList').Current.Name -eq $name} ('the '+$name+' group') 20|Out-Null
        $count=Wait-Until {
            $list=Find-Id 'WindowsTweaksList'
            if($list.Current.HelpText -match '^\d+ settings?$'){$list}
        } ('the '+$name+' setting count') 20
        $counts[$name]=[int]($count.Current.HelpText -replace '\D','')
    }
    $counts
}
function Start-App([int]$AppBuild){
    $document=Get-Content -LiteralPath $fixture -Raw -Encoding UTF8|ConvertFrom-Json
    $document.context.windowsBuild=$AppBuild
    [IO.File]::WriteAllText($fixture,($document|ConvertTo-Json -Depth 30),$utf8)
    $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
    [void]$script:app.Handle
    Wait-Until {Find-Id 'WindowsTweaksList'} 'the Windows tweaks page' 240|Out-Null
    Wait-Ready
    Set-TweakSectionLayout (Get-Window)
}
function Stop-App{
    if(-not $script:app){return}
    if(-not $script:app.HasExited){
        $script:app.CloseMainWindow()|Out-Null
        if(-not $script:app.WaitForExit(20000) -and ($problem=Stop-RooIndustriesTestProcess $script:app)){throw $problem}
    }
    Wait-RooIndustriesChildren $script:app
}
function Get-MarkerName([string]$Root){
    $existing=[IO.Path]::GetFullPath($Root).TrimEnd('\')
    $rest=''
    while(-not [IO.Directory]::Exists($existing) -and [IO.Path]::GetDirectoryName($existing)){
        $rest=[IO.Path]::Combine((Split-Path $existing -Leaf),$rest)
        $existing=[IO.Path]::GetDirectoryName($existing)
    }
    $buffer=[Text.StringBuilder]::new(1024)
    $length=[RooIndustriesNewerBuildUi]::GetLongPathName($existing,$buffer,1024)
    $long=if($length -eq 0 -or $length -ge 1024){$existing}else{$buffer.ToString()}
    $path=if($rest){[IO.Path]::Combine($long,$rest)}else{$long}
    [IO.Path]::GetFullPath($path).TrimEnd('\').ToUpperInvariant()
}
function Remove-FixtureMarkers{
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($markerKey,$true)
    if(-not $key){return}
    try{
        foreach($root in $data,(Join-Path $data 'operations')){
            $name=Get-MarkerName $root
            foreach($suffix in '','|protected-at','|repair'){$key.DeleteValue($name+$suffix,$false)}
        }
    }finally{$key.Dispose()}
}
function Get-Win11ExcludedNames{
    $coveragePath=Join-Path $root 'backend\catalogs\windows-tweak-coverage.json'
    $coverage=Get-Content -LiteralPath $coveragePath -Raw -Encoding UTF8|ConvertFrom-Json
    $names=foreach($file in Get-ChildItem -LiteralPath (Join-Path $root 'backend\catalogs\sources') -Filter '*.json'){
        $source=Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8|ConvertFrom-Json
        $records=@($source.records)
        for($index=0;$index -lt $records.Count;$index++){
            $record=$records[$index]
            $excluded=@($record.sourceAvailability.excludedWindows)+@($record.sourceConstraints.excludedWindows)
            if($excluded -notcontains 'Win11'){continue}
            $covered=@($coverage.records|Where-Object {$_.product -eq $source.product -and $_.variant -eq $index})
            $ids=@($covered.options.selections.settingId)
            @($catalog.settings|Where-Object {$_.id -in $ids}).name
        }
    }
    @($names|Sort-Object -Unique)
}
function Undo-All([string]$What){Submit-Review 'WindowsTweaksRestore' ('undo of '+$What)}
function Invoke-Step([string]$Name,[scriptblock]$Body){
    try{& $Body}catch{Check $false ($Name+': '+(Format-Failure $_))}
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_TEST_TWEAK_FIXTURE')
$setNames+=@('ROO_INDUSTRIES_TEST_RESTORE_POINTS','ROO_INDUSTRIES_INITIAL_NAV','ROO_INDUSTRIES_DOTNET_EXE','DOTNET_ROOT')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
$step='Prepare the newer build fixture'
try {
    Start-RooIndustriesFixtureGuard -MachineKeys @($markerKey) -Folders @($work)
    New-RooIndustriesFixtureFolder $work
    New-Item -ItemType Directory -Force -Path $data|Out-Null
    $env:ROO_INDUSTRIES_TEST_DATA_ROOT=$data
    $env:ROO_INDUSTRIES_TEST_REGISTRY_ROOT=$markerKey
    New-Item -ItemType Directory -Force -Path (Join-Path $appRoot 'backend')|Out-Null
    $backend=Get-ChildItem -LiteralPath (Join-Path $root 'backend') -Directory
    $backend=$backend|Where-Object Name -notin 'native','bin','state'
    $backend|Copy-Item -Destination (Join-Path $appRoot 'backend') -Recurse
    $publication=Join-Path $PSScriptRoot '..\native\Storage\RooIndustriesPublication.cs'
    Copy-Item -LiteralPath $publication -Destination (Join-Path $appRoot 'backend\scripts')
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App'
    $appProject=Join-Path $appProject 'RooIndustries.OptimizationSuite.App.csproj'
    $quiet=@('-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true')+$quiet
    $hostOut=Join-Path $appRoot 'backend\bin\optimizer'
    & $DotNetPath publish $hostProject -c Debug --self-contained false -o $hostOut @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    $platform=@('-p:Platform=x64','-p:WindowsAppSDKSelfContained=true')
    & $DotNetPath build $appProject -c Debug @platform "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    Invoke-Host 'tweak-fixture-create' @{schemaVersion=1;repoRoot=$appRoot;fixturePath=$fixture;confirm=$true}
    $values=@{Section='User';Path='Software\RooIndustriesNewerBuildUi';Name='Newer'}
    $values+=@{ValueOn='1';ValueOff='0';ValueKind='DWord'}
    $switch=@{Type='Registry';Header='Newer build switch';Params=$values}
    [IO.File]::WriteAllText($switches,(@{switches=@{newer=$switch}}|ConvertTo-Json -Depth 5),$utf8)
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_TEST_TWEAK_FIXTURE=$fixture
    $env:ROO_INDUSTRIES_TEST_RESTORE_POINTS=$points
    $env:ROO_INDUSTRIES_INITIAL_NAV='windows'
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $env:DOTNET_ROOT=Split-Path $DotNetPath -Parent
    $step="Read groups on Windows build $checked"
    Start-App $checked
    $expected=Get-SectionRows
    Stop-App
    $step="Read groups on Windows build $Build"
    Start-App $Build
    $seen=Get-SectionRows
    $on=' on Windows build '+$Build
    Check ($seen.Count -gt 1) ('The page shows its tweak groups'+$on)
    Check (($seen.Values|Measure-Object -Sum).Sum -gt 0) ('The page lists settings it can change'+$on)
    foreach($name in @($expected.Keys)){
        $same=$name+' lists the same '+$expected[$name]+' settings on build '+$Build+' as on build '+$checked
        Check ($seen[$name] -eq $expected[$name]) ($same+': '+$seen[$name])
    }
    $step='Open advanced options and profile tools'
    (Get-Sections)[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $advanced=Wait-Until {Find-Named 'Show advanced'} 'Show advanced'
    $advanced.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    $tools=Wait-Until {Find-Id 'WindowsTweaksProfileTools'} 'the profiles and tools panel'
    $tools.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Wait-Enabled 'WindowsImportChoices' 'the tools'|Out-Null
    Invoke-Step 'The Windows 11 exclusions' {
        $excludedNames=Get-Win11ExcludedNames
        Check ($excludedNames.Count -gt 0) 'The catalog sources name settings they leave out on Windows 11'
        $search=(Find-Id 'WindowsTweaksSearch').GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
        foreach($name in $excludedNames){
            $search.SetValue($name)
            $rowShown={(Find-Id 'WindowsTweaksList').FindFirst($TS::Descendants,(Has $A::NameProperty $name))}
            $row=Wait-Until $rowShown $name 20
            $walker=[Windows.Automation.TreeWalker]::ControlViewWalker
            while($row -and $row.Current.ControlType -ne $CT::ListItem){$row=$walker.GetParent($row)}
            $state=$name+': current value Not available here'
            $stateShown={$row.FindFirst($TS::Descendants,(Has $A::NameProperty $state))}
            $what=$name+', which its source leaves out on Windows 11, is not offered'+$on
            try{Wait-Until $stateShown $state 20|Out-Null;Check $true $what}
            catch{Check $false ($what+': '+(Format-Failure $_))}
        }
        $search.SetValue('')
    }
    Invoke-Step 'The preset round trip' {
        $preset='Gaming toggles'+$dot+'Fullscreen Optimizations'+$dot+'disabled'
        Choose-Preset 'Fullscreen Optimizations' $preset|Out-Null
        $status=Submit-Review 'WindowsTweaksPreview' 'the preset'
        Check ($status -eq 'Windows settings saved') ('The '+$preset+' preset applies'+$on+': '+$status)
        $mode=Read-FixtureValue '\System\GameConfigStore' 'GameDVR_FSEBehaviorMode'
        Check ($mode -eq 2) 'The preset writes its values'
        $status=Undo-All 'the preset'
        Check ($status -eq 'Windows settings undone') ('Undo of the preset finishes'+$on+': '+$status)
        $mode=Read-FixtureValue '\System\GameConfigStore' 'GameDVR_FSEBehaviorMode'
        Check ($null -eq $mode) 'Undo removes the preset values'
    }
    Invoke-Step 'The fresh restore point' {
        Invoke-Element (Wait-Until {Find-Id 'WindowsRestorePoints'} 'restore points') -Seconds 120
        Invoke-Element (Wait-Until {Find-Named ('Create restore point'+[char]0x2026)} 'the restore point menu')
        $freshName='Allow a new point even if Windows created one recently'
        $fresh=Wait-Until {Find-Named $freshName} 'the restore point dialog'
        $fresh.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
        $before=Get-Status
        Invoke-Element (Wait-Until {Find-Id 'PrimaryButton'} 'restore point confirmation') -Seconds 120
        $status=Wait-Until {$text=Get-Status;if($text -ne $before -and $text -notlike 'Creating*'){$text}} 'the restore point' 180
        Check ($status -eq 'Windows restore point verified') ('A fresh restore point is created'+$on+': '+$status)
        $frequency=Read-FixtureValue '\SystemRestore' 'SystemRestorePointCreationFrequency'
        Check ($null -eq $frequency) 'The creation-frequency policy is restored'
    }
    Invoke-Step 'The imported switch round trip' {
        Wait-Ready
        Invoke-Element (Wait-Until {Find-Id 'WindowsImportChoices'} 'import') -Seconds 120
        $dialog=Wait-Until {
            foreach($window in Get-AppWindows){
                if($window.Current.ClassName -eq '#32770'){return $window}
                $inner=$window.FindFirst($TS::Descendants,(Has $A::ClassNameProperty '#32770'))
                if($inner){return $inner}
            }
        } 'the file picker'
        $handle=[IntPtr]::new([long]$dialog.Current.NativeWindowHandle)
        Focus-Window ([RooIndustriesNewerBuildUi]::GetAncestor($handle,2))
        Send-Literal $switches
        [Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $status=Wait-Until {$text=Get-Status;if($text -match 'import'){$text}} 'the import'
        Check ($status -eq 'Settings file imported') ('The custom switch imports'+$on+': '+$status)
        Wait-Ready
        Choose-Preset 'Newer build switch' ('Newer build switch'+$dot+'On')|Out-Null
        $status=Submit-Review 'WindowsTweaksPreview' 'the custom switch'
        Check ($status -eq 'Windows settings saved') ('The imported switch applies'+$on+': '+$status)
        $newer=Read-FixtureValue '\Software\RooIndustriesNewerBuildUi' 'Newer'
        Check ($newer -eq 1) 'The imported switch writes its value'
        $status=Undo-All 'the custom switch'
        Check ($status -eq 'Windows settings undone') ('Undo of the imported switch finishes'+$on+': '+$status)
        $newer=Read-FixtureValue '\Software\RooIndustriesNewerBuildUi' 'Newer'
        Check ($null -eq $newer) 'Undo removes the imported value'
    }
} catch {
    Check $false ($step+': '+(Format-Failure $_))
    if($app -and -not $app.HasExited -and (Get-Window)){
        Write-Output ('Window bounds: '+(Get-Window).Current.BoundingRectangle)
        $everything=(Get-Window).FindAll($TS::Descendants,[Windows.Automation.Condition]::TrueCondition)
        $everything|Select-Object -First 200|ForEach-Object {
            $current=$_.Current
            try{'UI '+$current.ControlType.ProgrammaticName+' | '+$current.AutomationId+' | '+$current.Name}catch{}
        }
    }
} finally {
    try {
        Stop-App
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            Remove-FixtureMarkers
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            try{if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force}}
            catch{Check $false ('The work folder is deleted: '+$_.Exception.Message)}
        }
    }
}
if($failures.Count){throw ('Newer build UI checks failed: '+($failures -join '; '))}
