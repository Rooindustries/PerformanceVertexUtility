param([string]$DotNetPath=$env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
if(-not $DotNetPath){
    $candidate=Join-Path $env:USERPROFILE '.dotnet/dotnet.exe'
    $DotNetPath=if(Test-Path $candidate){$candidate}else{(Get-Command dotnet.exe -ErrorAction Stop).Source}
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-constrained-ui-'+[guid]::NewGuid().ToString('N'))
$appRoot=Join-Path $work 'root'
$appOut=Join-Path $work 'app\'
$data=Join-Path $work 'data'
$markerKey='Software\RooIndustriesConstrainedFixture-'+[guid]::NewGuid().ToString('N')
$sentence='Windows locks down PowerShell on this PC (Constrained Language mode), so this can''t run here. Nothing was changed.'
$expected=$sentence+' (code 1)'
$app=$null
$failures=[Collections.Generic.List[string]]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$A=[Windows.Automation.AutomationElement]
$TS=[Windows.Automation.TreeScope]
$CT=[Windows.Automation.ControlType]
function Has($Property,$Value){[Windows.Automation.PropertyCondition]::new($Property,$Value)}
function Get-Window{$A::RootElement.FindFirst($TS::Children,(Has $A::ProcessIdProperty $script:app.Id))}
function Get-Names($Element,$Type){
    if(-not $Element){return @()}
    @($Element.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $Type))|ForEach-Object {$_.Current.Name})
}
function Get-Texts{Get-Names (Get-Window) $CT::Text}
function Close-App{
    if($script:app -and -not $script:app.HasExited){
        $script:app.CloseMainWindow()|Out-Null
        if(-not $script:app.WaitForExit(20000)){
            [void](Stop-RooIndustriesProcess $script:app.Id $script:app.StartTime 1 $script:app.Path 10000)
        }
    }
    $script:app=$null
}
function Open-App([string]$Nav){
    Close-App
    $env:ROO_INDUSTRIES_INITIAL_NAV=$Nav
    $script:app=Start-Process -FilePath (Join-Path $appOut 'RooIndustries.OptimizationSuite.App.exe') -PassThru
}
function Wait-Until([scriptblock]$Done){
    $deadline=[DateTime]::UtcNow.AddSeconds(240)
    $last=$null
    while([DateTime]::UtcNow -lt $deadline){
        try{if(& $Done){return $true}}catch{$last=$_}
        Start-Sleep -Milliseconds 250
    }
    if($last){Write-Warning ('The last check before the timeout failed: '+$last.Exception.Message)}
    $false
}
function Test-Arm([string]$Name,[scriptblock]$Body){
    try{& $Body;Write-Output ('PASS '+$Name)}
    catch{$failures.Add($Name);Write-Output ('FAIL '+$Name+': '+$_.Exception.Message)}
}
$setNames=@('ROO_INDUSTRIES_TEST_DATA_ROOT','ROO_INDUSTRIES_TEST_REGISTRY_ROOT','MSBUILDDISABLENODEREUSE')
$setNames+=@('DOTNET_CLI_USE_MSBUILD_SERVER','ROO_INDUSTRIES_BACKEND_ROOT','ROO_INDUSTRIES_INITIAL_NAV')
$setNames+=@('ROO_INDUSTRIES_DOTNET_EXE','ROO_INDUSTRIES_TEST_LANGUAGE_MODE')
$savedEnvironment=Save-RooIndustriesEnvironment $setNames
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
    $env:MSBUILDDISABLENODEREUSE='1'
    $env:DOTNET_CLI_USE_MSBUILD_SERVER='0'
    $hostProject=Join-Path $root 'backend\native\Optimizer.Host\Optimizer.Host.csproj'
    $appProject=Join-Path $root 'docs\internal\frontend\RooIndustries.OptimizationSuite.App'
    $appProject=Join-Path $appProject 'RooIndustries.OptimizationSuite.App.csproj'
    $hooks=@('-p:RooIndustriesTestHooks=true','-p:GovernorTestHooks=true','-p:UseSharedCompilation=false','--disable-build-servers','-v','q')
    & $DotNetPath publish $hostProject -c Debug --self-contained false -o (Join-Path $appRoot 'backend\bin\optimizer') @hooks
    if($LASTEXITCODE -ne 0){throw 'The helper test build failed'}
    & $DotNetPath build $appProject -c Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true "-p:OutDir=$appOut" @hooks
    if($LASTEXITCODE -ne 0){throw 'The app test build failed'}
    $env:ROO_INDUSTRIES_BACKEND_ROOT=$appRoot
    $env:ROO_INDUSTRIES_DOTNET_EXE=$DotNetPath
    $env:ROO_INDUSTRIES_TEST_LANGUAGE_MODE='ConstrainedLanguage'
    Test-Arm 'With the app''s PowerShell locked down, the dashboard says why' {
        Open-App 'dashboard'
        $script:shown=@()
        [void](Wait-Until {$script:shown=Get-Texts;@($script:shown|Where-Object {$_ -like '*Constrained Language*'}).Count})
        $refusal=@($script:shown|Where-Object {$_ -like '*Constrained Language*'})
        if($refusal.Count -ne 1 -or $refusal[0] -cne $expected){throw ('Shown: '+($script:shown -join ' | '))}
    }
    Test-Arm 'The helper''s provider script refuses first and the helper passes the refusal on' {
        $request='{"schemaVersion":1,"repoRoot":'+(ConvertTo-Json $appRoot)+',"queueJournalPath":"fixture","appId":"fixture"}'
        $ErrorActionPreference='Continue'
        $reply=(@($request|& $DotNetPath (Join-Path $appRoot 'backend\bin\optimizer\Optimizer.Host.dll') 'cleanup-authority' '-' 2>$null) -join "`n").Trim()
        $ErrorActionPreference='Stop'
        $message=[string]($reply|ConvertFrom-Json).error.message
        if($message -notmatch 'FULL_LANGUAGE_REQUIRED' -or $message -match 'core types'){throw ('Reply: '+$reply)}
    }
    Test-Arm 'The BIOS page reads the motherboard, is refused first and says why' {
        Open-App 'tools'
        $script:opened=$false
        $script:shown=@()
        [void](Wait-Until {
            if(-not $script:opened){
                $open=(Get-Window).FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'OpenFirmware'))
                $open.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
                $script:opened=$true
            }
            $script:shown=Get-Texts
            $script:shown -ccontains $sentence
        })
        $raw=@($script:shown|Where-Object {$_ -like '*FULL_LANGUAGE_REQUIRED*' -or $_ -like '*Firmware inspection exited*'})
        if(-not ($script:shown -ccontains $sentence) -or $raw.Count){throw ('Shown: '+($script:shown -join ' | '))}
    }
    Test-Arm 'With advanced options shown, the Teredo row says Not available here and why, with no Retry' {
        Open-App 'windows'
        $script:ready=$false
        $script:rows=@()
        [void](Wait-Until {
            $window=Get-Window
            if(-not $script:ready){
                $search=$window.FindFirst($TS::Descendants,(Has $A::AutomationIdProperty 'WindowsTweaksSearch'))
                $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('Teredo')
                $box=$window.FindFirst($TS::Descendants,[Windows.Automation.AndCondition]::new((Has $A::ControlTypeProperty $CT::CheckBox),(Has $A::NameProperty 'Show advanced options')))
                $toggle=$box.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
                if($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On){$toggle.Toggle()}
                $script:ready=$true
            }
            $script:rows=@($window.FindAll($TS::Descendants,(Has $A::ControlTypeProperty $CT::ListItem))|ForEach-Object {
                $texts=Get-Names $_ $CT::Text
                if(@($texts|Where-Object {$_ -like '*Teredo*'}).Count){[pscustomobject]@{texts=$texts;buttons=(Get-Names $_ $CT::Button)}}
            })
            $script:rows.Count -and -not @($script:rows|Where-Object {-not ($_.texts -ccontains 'Not available here' -and $_.texts -ccontains $sentence)}).Count
        })
        if(-not $script:rows.Count){throw 'No Teredo row was shown.'}
        foreach($row in $script:rows){
            $seen=($row.texts -join ' | ')+' || buttons: '+($row.buttons -join ' | ')
            if(-not ($row.texts -ccontains 'Not available here')){throw ('The row is not marked Not available here: '+$seen)}
            if(-not ($row.texts -ccontains $sentence)){throw ('The row does not say why: '+$seen)}
            if($row.buttons -contains 'Retry'){throw ('The row offers Retry: '+$seen)}
            if(@($row.texts|Where-Object {$_ -like '*FULL_LANGUAGE_REQUIRED*'}).Count){throw ('The row shows the raw code: '+$seen)}
        }
    }
    Close-App
    if($failures.Count){throw ($failures.Count.ToString()+' check(s) failed: '+($failures -join '; '))}
} finally {
    try {
        Close-App
    } finally {
        Restore-RooIndustriesEnvironment $savedEnvironment
        try {
            [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree($markerKey,$false)
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
