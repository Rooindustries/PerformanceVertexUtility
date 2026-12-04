param([string]$DotNetPath = $env:ROO_INDUSTRIES_DOTNET_EXE)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Validation.Common.ps1')
. (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$A = [Windows.Automation.AutomationElement]
$TS = [Windows.Automation.TreeScope]
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$appName = 'RooIndustries.OptimizationSuite.App'
$settings = Join-Path (Get-RooIndustriesLocalDataRoot) 'settings.json'
$hadSettings = Test-Path -LiteralPath $settings
$original = if ($hadSettings) { [IO.File]::ReadAllBytes($settings) } else { $null }
$script:app = $null
$script:window = $null
$script:held = $null

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    Write-Output ('PASS ' + $Message)
}

function Poll([scriptblock]$Probe, [double]$Seconds) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $value = & $Probe
        if ($value) { return $value }
        Start-Sleep -Milliseconds 25
    } while ([DateTime]::UtcNow -lt $until)
    return $null
}

function Find([string]$Id) {
    $condition = [Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty, $Id)
    $script:window.FindFirst($TS::Descendants, $condition)
}

function Errors {
    if ($script:app.HasExited) { return @() }
    $all = $script:window.FindAll($TS::Descendants, [Windows.Automation.Condition]::TrueCondition)
    @($all | Where-Object { $_.Current.Name -like '*Another program kept*' })
}

function Dialogs {
    if ($script:app.HasExited) { return @() }
    $close = [Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty, 'CloseButton')
    @($script:window.FindAll($TS::Descendants, $close))
}

function Window {
    $mine = [Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty, $script:app.Id)
    $closable = [Windows.Automation.PropertyCondition]::new($A::IsWindowPatternAvailableProperty, $true)
    $A::RootElement.FindFirst($TS::Children, [Windows.Automation.AndCondition]::new($mine, $closable))
}

function Stop-Helpers {
    $parents = [Collections.Generic.Queue[int]]::new()
    $parents.Enqueue($script:app.Id)
    while ($parents.Count) {
        $parent = $parents.Dequeue()
        foreach ($child in @(Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + $parent))) {
            if ($child.CreationDate -lt $script:started) { continue }
            $parents.Enqueue([int]$child.ProcessId)
            Write-Host ('Stopped a process the app left running: ' + $child.CommandLine)
            Stop-Process -Id $child.ProcessId -Force -ErrorAction SilentlyContinue
        }
    }
}

function Open-App {
    if ($hadSettings) { [IO.File]::WriteAllBytes($settings, $original) } else { [IO.File]::WriteAllText($settings, '{}') }
    $script:started = Get-Date
    $script:app = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
    $script:window = Poll {
        if ($script:app.HasExited) { throw ('The app exited during startup with code ' + $script:app.ExitCode) }
        Window
    } 120
    if (-not $script:window) { throw 'The app window did not appear.' }
    $named = [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Settings')
    $listItem = [Windows.Automation.ControlType]::ListItem
    $isItem = [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $listItem)
    $item = Poll { $script:window.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new($named, $isItem)) } 60
    if (-not $item) { throw 'The Settings item did not appear.' }
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if (-not (Poll { Find 'EffectsToggle' } 30)) { throw 'The Settings page did not open.' }
    $script:held = [IO.FileStream]::new($settings, 'Open', 'Read', 'ReadWrite')
}

function Close-Window {
    $open = Poll { Window } 10
    if (-not $open) { throw 'The app window could not be closed.' }
    $open.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
}

function Toggle-Effects {
    $toggle = Poll { Find 'EffectsToggle' } 30
    if (-not $toggle) { throw 'The Reduce visual effects switch was not found.' }
    $toggle.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
}

function Release {
    $script:held.Dispose()
    $script:held = $null
}

function Close-Held([bool]$Twice) {
    Open-App
    $before = [IO.File]::ReadAllBytes($settings)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Toggle-Effects
    Start-Sleep -Milliseconds 1500
    Toggle-Effects
    Start-Sleep -Milliseconds 300
    Close-Window
    if ($Twice) {
        Start-Sleep -Milliseconds 100
        Close-Window
    }
    $shown = Poll { if (@(Errors).Count) { $clock.ElapsedMilliseconds } } 10
    Start-Sleep -Milliseconds 500
    $count = if (@(Errors).Count) { @(Dialogs).Count } else { 0 }
    if ($count) {
        $button = Poll { Find 'CloseButton' } 10
        $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    $exited = $script:app.WaitForExit(15000)
    Stop-Helpers
    Release
    $whole = [Convert]::ToBase64String([IO.File]::ReadAllBytes($settings)) -eq [Convert]::ToBase64String($before)
    $result = [pscustomobject]@{ shown = $shown; count = $count; exited = $exited; whole = $whole }
    Write-Host ('Close with settings.json held, twice=' + $Twice + ': ' + ($result | ConvertTo-Json -Compress))
    return $result
}

try {
    if (@(Get-Process -Name $appName -ErrorAction SilentlyContinue).Count) {
        throw 'Another app window is open; this run left it alone.'
    }
    if (-not $DotNetPath) { $DotNetPath = (Get-Command dotnet.exe -ErrorAction Stop).Source }
    $appRoot = Join-Path $root ('docs\internal\frontend\' + $appName)
    $project = Join-Path $appRoot ($appName + '.csproj')
    & $DotNetPath build $project --configuration Debug -p:Platform=x64 -p:WindowsAppSDKSelfContained=true
    if ($LASTEXITCODE) { throw 'The app build failed.' }
    $builds = Get-ChildItem -LiteralPath (Join-Path $appRoot 'bin\x64\Debug') -Recurse -Filter ($appName + '.exe')
    $exe = @($builds | Sort-Object LastWriteTimeUtc -Descending)[0].FullName

    Open-App
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Close-Window
    $closed = $script:app.WaitForExit(3000)
    $clock.Stop()
    Stop-Helpers
    Release
    $idle = 'Closing with settings.json held and nothing waiting to save closes at once'
    Assert $closed ($idle + ' (' + $clock.ElapsedMilliseconds + ' ms)')

    $results = Close-Held $false
    $once = $results[-1]
    $what = 'Closing with settings.json held and two changes waiting shows the real error once'
    $what += ' within one 2 s limit (3 s with the clicks), then closes and leaves the file whole'
    $passed = $once.shown -and $once.shown -lt 3000 -and $once.count -eq 1 -and $once.exited -and $once.whole
    Assert $passed ($what + ' (' + $once.shown + ' ms)')

    $results = Close-Held $true
    $twice = $results[-1]
    $what = 'A second close while the settings save is finishing is ignored,'
    $what += ' the error shows once and the window then closes'
    $passed = $twice.shown -and $twice.shown -lt 3000 -and $twice.count -eq 1 -and $twice.exited -and $twice.whole
    Assert $passed ($what + ' (' + $twice.shown + ' ms)')
} finally {
    if ($script:held) { $script:held.Dispose() }
    if ($script:app -and -not $script:app.HasExited) { Stop-RooIndustriesValidationProcess $script:app }
    if ($script:app) { Stop-Helpers }
    if ($hadSettings) { [IO.File]::WriteAllBytes($settings, $original) }
    elseif (Test-Path -LiteralPath $settings) { Remove-Item -LiteralPath $settings -Force }
}
