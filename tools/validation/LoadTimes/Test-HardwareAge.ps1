param(
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Exe = 'C:\Program Files\Roo Industries\Optimization Suite\app\RooIndustries.OptimizationSuite.App.exe'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CleanupOwnership.Common.ps1')
. (Join-Path $PSScriptRoot '..\Shared\UiClick.Common.ps1')
$script:AppReceipt = $null
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class HardwareCheckU32 {
 [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
 [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hgt, uint flags);
 [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
}
'@
[HardwareCheckU32]::SetProcessDPIAware() | Out-Null
[HardwareCheckU32]::SetThreadExecutionState([uint32]2147483651) | Out-Null
$A = [Windows.Automation.AutomationElement]; $TS = [Windows.Automation.TreeScope]; $CT = [Windows.Automation.ControlType]
$script:LogPath = Join-Path $OutDir 'hardware.log'
$script:Failures = 0
$script:CurrentStep = 'initialization'
$script:App = $null

function Log([string]$m) { [IO.File]::AppendAllText($script:LogPath, (Get-Date).ToUniversalTime().ToString('HH:mm:ss.fff') + 'Z ' + $m + "`r`n") }
function Check([bool]$ok, [string]$name, [string]$detail) { if (-not $ok) { $script:Failures++ }; Log ($(if ($ok) { 'PASS ' } else { 'FAIL ' }) + $name + ' :: ' + $detail) }
function WaitFor([scriptblock]$probe, [double]$seconds, [string]$what) {
    $script:CurrentStep = "wait for $what"
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) { try { $r = & $probe } catch { $r = $null }; if ($r) { return $r }; Start-Sleep -Milliseconds 100 }
    throw "Timed out waiting for $what"
}
function Nav([string]$name) {
    $item = WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty, $name), [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::ListItem))) } 30 "nav $name"
    Invoke-Element $item -Page $name
    $script:ClickPage = $name
    $script:CurrentStep = "check $name"
    Log "nav $name"; Start-Sleep -Milliseconds 800
}
function Start-RooIndustriesApp {
    $script:CurrentStep = 'launch app'
    Stop-RooIndustriesApp
    $script:App = Start-Process $Exe -PassThru
    $script:AppReceipt = New-OwnedProcess $script:App
    $script:Win = WaitFor { @($A::RootElement.FindAll($TS::Children, [Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty, $script:App.Id)) | Where-Object { $_.Current.NativeWindowHandle -ne 0 -and ($_.Current.Name -like 'Performance Vertex Utility*' -or $_.Current.Name -like 'Roo Industries*') })[0] } 60 'main window'
    $h = [IntPtr]::new($script:Win.Current.NativeWindowHandle); [HardwareCheckU32]::ShowWindow($h, 9) | Out-Null; [HardwareCheckU32]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, 1600, 1000, 0x0040) | Out-Null; [HardwareCheckU32]::SetForegroundWindow($h) | Out-Null
    WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Start here')) } 60 'Home' | Out-Null
}
function Stop-RooIndustriesApp {
    try { Stop-OwnedValidationApp $script:App $script:AppReceipt } finally { if ($script:App -and $script:App.HasExited) { $script:App = $null; $script:AppReceipt = $null } }
    Start-Sleep 1
}
function App-Log {
    $root = [Environment]::GetFolderPath('LocalApplicationData')
    $folder = if (Test-Path (Join-Path $root ('RooIndustriesOptimizationSuite' -replace 'Industries',''))) { ('RooIndustriesOptimizationSuite' -replace 'Industries','') } else { 'RooIndustriesOptimizationSuite' }
    Join-Path $root ($folder + '\logs\app.log')
}
function Timing-Lines([string]$action) {
    $log = App-Log
    if (-not (Test-Path $log)) { return }
    $pattern = '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) \[timing\] ' + [regex]::Escape($action) + ' '
    Get-Content $log | Select-String $pattern | Where-Object { [datetime]::ParseExact($_.Matches[0].Groups[1].Value, 'yyyy-MM-dd HH:mm:ss', $null) -ge $script:Started } | ForEach-Object { $_.Line }
}
function Hardware-Reads { @(Timing-Lines 'Get-DriverHardwareSummary.ps1').Count }

try {
    $script:Started = (Get-Date).AddSeconds(-2)
    $before = Hardware-Reads
    $catalogs = @(Timing-Lines 'tweak-catalog').Count
    $statusBefore = @(Timing-Lines 'timer-refresh-status').Count
    $confirmedBefore = @(Timing-Lines 'timer-refresh-installed').Count
    Start-RooIndustriesApp
    Nav 'Home'
    $first = $before + 1
    WaitFor { (Hardware-Reads) -ge $first } 60 'the first hardware summary read' | Out-Null
    Check (@(Timing-Lines 'Get-DriverHardwareSummary.ps1')[$before] -match ' ms completed$') 'Home completed the first hardware summary read' ''
    WaitFor { @(Timing-Lines 'tweak-catalog').Count -gt $catalogs } 120 'the Windows tweaks preload after sign-in refresh' | Out-Null
    $startup = Hardware-Reads
    $status = @(Timing-Lines 'timer-refresh-status').Count - $statusBefore
    $confirmed = @(Timing-Lines 'timer-refresh-installed').Count - $confirmedBefore
    Check ($startup -eq $first) 'startup without a settings change keeps the first hardware summary' "reads before=$first after=$startup timer status=$status confirmed=$confirmed"
    Nav 'Settings'; Start-Sleep 3
    $inventories = @(Timing-Lines 'Get-ProcessInventory.ps1').Count
    Nav 'Home'
    WaitFor { @(Timing-Lines 'Get-ProcessInventory.ps1').Count -gt $inventories } 60 'Home checking running processes again' | Out-Null
    Start-Sleep 5
    $quick = Hardware-Reads
    Check ($quick -eq $first) 'a revisit to Home within 10 minutes reuses the hardware summary' ("reads before=$first after=$quick")
    Nav 'Settings'
    Log 'waiting 10.5 minutes'
    Start-Sleep 630
    Nav 'Home'
    $reread = $false; $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and -not $reread) { $reread = (Hardware-Reads) -gt $quick; if (-not $reread) { Start-Sleep 1 } }
    Check $reread 'Home reads the hardware summary again on a visit more than 10 minutes after the last read' ("reads before=$quick after=" + (Hardware-Reads))
} catch {
    $script:Failures++
    $step = "hardware $script:CurrentStep at line $($_.InvocationInfo.ScriptLineNumber)"
    Log ("FATAL step=$step :: " + ($_ | Out-String))
}
finally {
    try { Stop-RooIndustriesApp }
    catch {
        $script:Failures++
        Log ('FATAL step=stop app :: ' + ($_ | Out-String))
    }
    Log ('RESULT failures=' + $script:Failures)
    'x' | Set-Content (Join-Path $OutDir 'hardware.done')
}
