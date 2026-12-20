param(
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Exe = 'C:\Program Files\Roo Industries\Optimization Suite\app\RooIndustries.OptimizationSuite.App.exe'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
. (Join-Path $PSScriptRoot 'CleanupOwnership.Common.ps1')
. (Join-Path $PSScriptRoot '..\..\..\backend\scripts\Validation.Common.ps1')
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type 'using System;using System.Runtime.InteropServices;public static class RooIndustriesSignInHold{[DllImport("ntdll.dll")]public static extern int NtSuspendProcess(IntPtr h);[DllImport("ntdll.dll")]public static extern int NtResumeProcess(IntPtr h);[DllImport("advapi32.dll",SetLastError=true)]static extern bool OpenProcessToken(IntPtr h,int a,out IntPtr t);[DllImport("advapi32.dll",SetLastError=true)]static extern bool GetTokenInformation(IntPtr t,int c,out int v,int l,out int r);[DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr h);public static bool Elevated(IntPtr h){IntPtr t;if(!OpenProcessToken(h,8,out t))throw new System.ComponentModel.Win32Exception();try{int v,r;if(!GetTokenInformation(t,20,out v,4,out r))throw new System.ComponentModel.Win32Exception();return v!=0;}finally{CloseHandle(t);}}}'
$A = [Windows.Automation.AutomationElement]; $TS = [Windows.Automation.TreeScope]
$script:LogPath = Join-Path $OutDir 'sign-in-hold.log'
$script:Failures = 0
$local = [Environment]::GetFolderPath('LocalApplicationData')
$data = Join-Path $local $(if (Test-Path (Join-Path $local ('RooIndustriesOptimizationSuite' -replace 'Industries', ''))) { 'RooIndustriesOptimizationSuite' -replace 'Industries', '' } else { 'RooIndustriesOptimizationSuite' })
$work = Join-Path $env:TEMP ('roo-industries-sign-in-hold-' + [Guid]::NewGuid().ToString('N'))
$profileId = [Guid]::NewGuid().ToString('N')
$profileRoot = Join-Path $data ('operations\launch-profile-' + $profileId)
$flag = Join-Path $work 'hold.flag'
$plainTask = 'RooIndustriesSignInHoldLimited_' + [Guid]::NewGuid().ToString('N')
$receipts = [Collections.Generic.List[object]]::new()
$helpers = [Collections.Generic.List[object]]::new()
$owned = $false

function Log([string]$m) { [IO.File]::AppendAllText($script:LogPath, (Get-Date).ToUniversalTime().ToString('HH:mm:ss.fff') + 'Z ' + $m + "`r`n") }
function Check([bool]$ok, [string]$name, [string]$detail) { if (-not $ok) { $script:Failures++ }; Log ($(if ($ok) { 'PASS ' } else { 'FAIL ' }) + $name + ' :: ' + $detail) }
function WaitFor([scriptblock]$probe, [double]$seconds, [string]$what) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) { try { $r = & $probe } catch { $r = $null }; if ($r) { return $r }; Start-Sleep -Milliseconds 100 }
    throw "Timed out waiting for $what"
}
function Find-Window($process) { $A::RootElement.FindFirst($TS::Children, [Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty, $process.Id)) }
function Count-Log([string]$like) { $file = Join-Path $data 'logs\app.log'; if (Test-Path -LiteralPath $file) { @(Get-Content -LiteralPath $file | Where-Object { $_ -like $like }).Count } else { 0 } }
function Get-SignInStart { @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'Performance Vertex Utility Saved Launch Settings *' }) }
function Add-Helpers($process) { if ($process) { @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)") | ForEach-Object { $helpers.Add($_) } } }
function Write-Json([string]$Path, $Value) { [IO.File]::WriteAllText($Path, (ConvertTo-Json $Value -Depth 8), [Text.UTF8Encoding]::new($false)) }

try {
    if (-not (Test-Path -LiteralPath $Exe)) { throw 'The app is not installed.' }
    if (-not (Test-Path -LiteralPath $data)) { throw ('The data folder of the installed app is missing: ' + $data) }
    if (@(Get-ChildItem -LiteralPath (Join-Path $data 'operations') -Directory -Filter 'launch-profile-*' -ErrorAction SilentlyContinue).Count) { throw 'Saved launch settings already exist on this PC; this row leaves them unchanged.' }
    if ((Get-SignInStart).Count) { throw 'A sign-in start for saved launch settings already exists; this row leaves it unchanged.' }
    $owned = $true
    New-Item -ItemType Directory -Force -Path $work, $profileRoot | Out-Null
    $owner = [ordered]@{ machine = $env:COMPUTERNAME; userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
    $preview = Join-Path $profileRoot 'reviewed-preview.json'
    Write-Json $preview ([ordered]@{
        schemaVersion = 1; operationId = $profileId; owner = $owner
        launcher = [ordered]@{ processId = 4; creationTimeFileTimeUtc = '1'; executablePath = (Join-Path $work ('launcher-' + $profileId + '.exe')) }
        launcherHash = 'A' * 64; gamePath = (Join-Path $work ('game-' + $profileId + '.exe')); gameHash = 'B' * 64; gameLength = 1
        gameModifiedAtUtc = '2026-01-01T00:00:00Z'; topologyHash = 'C' * 64
        originalAffinity = [ordered]@{ group = 0; mask = '0x1' }; controls = [ordered]@{ cpuPriority = 'High' }
        originalLaunchSettings = [ordered]@{ imageKeyExisted = $false; optionsKeyExisted = $false; values = @{} }
        launcherChanges = $null; acceptLauncherScope = $true
    })
    Write-Json (Join-Path $profileRoot 'profile.json') ([ordered]@{ schemaVersion = 1; profileId = $profileId; owner = $owner; enabled = $true; reviewHash = (Get-FileHash -LiteralPath $preview -Algorithm SHA256).Hash })

    $before = @(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue | ForEach-Object Id)
    $plainAction = New-ScheduledTaskAction -Execute (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -Argument ('/d /c "set __COMPAT_LAYER=RunAsInvoker&& "' + $Exe + '""')
    $plainPrincipal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $plainTask -Action $plainAction -Principal $plainPrincipal | Out-Null
    Start-ScheduledTask -TaskName $plainTask
    $plain = WaitFor { @(Get-Process -Name 'RooIndustries.OptimizationSuite.App' -ErrorAction SilentlyContinue | Where-Object { $_.Id -notin $before -and $_.Path -ieq $Exe })[0] } 60 'the copy without administrator rights to start'
    $null = $plain.Handle
    $receipts.Add((New-OwnedAppProcess $plain))
    WaitFor { Find-Window $plain } 120 'the window of the copy without administrator rights' | Out-Null
    if ([RooIndustriesSignInHold]::Elevated($plain.Handle)) { throw 'The copy meant to run without administrator rights started with them' }

    $hooks = Count-Log '*test hooks enabled*'
    $starts = Count-Log '*Started at sign-in for saved launch settings*'
    $env:ROO_INDUSTRIES_TEST_HOLD_CHANGE = $flag
    try { $signIn = Start-Process -FilePath $Exe -ArgumentList '--saved-settings' -PassThru }
    finally { Remove-Item Env:ROO_INDUSTRIES_TEST_HOLD_CHANGE -ErrorAction SilentlyContinue }
    $receipts.Add((New-OwnedAppProcess $signIn))
    $null = $signIn.Handle
    WaitFor { (Count-Log '*Started at sign-in for saved launch settings*') -gt $starts -or $signIn.HasExited } 120 'the sign-in copy to start' | Out-Null
    if ($signIn.HasExited) { throw ('The sign-in copy ended before its change was held, with exit code ' + $signIn.ExitCode) }
    if ((Count-Log '*test hooks enabled*') -le $hooks) { throw 'The installed app has no test hooks; install the -TestHooks build first.' }
    New-Item -ItemType File -Path $flag | Out-Null
    Start-Sleep -Seconds 2
    if ($signIn.HasExited) { throw ('The sign-in copy ended before a copy with administrator rights took the single-window key, with exit code ' + $signIn.ExitCode) }
    Log ('the sign-in copy ' + $signIn.Id + ' holds a change while the copy without administrator rights ' + $plain.Id + ' has the single-window key')
    if ([RooIndustriesSignInHold]::NtSuspendProcess($signIn.Handle) -ne 0) { throw 'The sign-in copy could not be paused' }
    try {
        $plain.CloseMainWindow() | Out-Null
        if (-not ($plain.WaitForExit(20000) -and $plain.ExitCode -eq 0)) { throw 'The copy without administrator rights did not close with exit code 0' }
        $admin = Start-Process -FilePath $Exe -PassThru
        $receipts.Add((New-OwnedAppProcess $admin))
        WaitFor { Find-Window $admin } 120 'the window of the copy with administrator rights' | Out-Null
    } finally {
        if ([RooIndustriesSignInHold]::NtResumeProcess($signIn.Handle) -ne 0) { throw 'The sign-in copy could not be resumed' }
    }
    $cut = $signIn.WaitForExit(12000)
    $cutDetail = if ($cut) { ' (exit code ' + $signIn.ExitCode + ' while the change was held)' } else { '' }
    Remove-Item -LiteralPath $flag
    $ended = $cut -or $signIn.WaitForExit(20000)
    $code = if ($ended) { [string]$signIn.ExitCode } else { 'none, still running 20 s after the change finished' }
    Check (-not $cut -and $code -eq '0') 'the sign-in copy waits for its held change before it ends' ('the copy without administrator rights closed and one with them took the single-window key; the sign-in copy ended while its change was held: ' + $cut + $cutDetail + '; exit code once the change finished: ' + $code)
    Add-Helpers $admin
    Add-Helpers $signIn
} catch { $script:Failures++; Log ('FATAL ' + ($_ | Out-String)) }
finally {
    function Step([string]$what, [scriptblock]$body) { try { & $body } catch { $script:Failures++; Log ('CLEANUP NEEDED: ' + $what + ': ' + $_.Exception.Message) } }
    if ($owned) {
        Step 'stop the helpers the copies started' {
            foreach ($helper in $helpers) {
                $deadline = (Get-Date).AddSeconds(60)
                while ((Get-Date) -lt $deadline -and (Get-CimInstance Win32_Process -Filter ('ProcessId=' + $helper.ProcessId))) { Start-Sleep -Milliseconds 200 }
                Stop-OwnedRow $helper
            }
        }
        Step 'stop the copies this row started' { foreach ($receipt in $receipts) { if ($receipt -and -not $receipt.process.HasExited) { Stop-OwnedProcess $receipt } } }
        Step 'wait for the helpers of the copies this row started' { foreach ($receipt in $receipts) { if ($receipt.tree) { $retained = $receipt.tree.Drain(60000); if ($retained.Count) { throw ('retained app helper after the 60 s drain: ' + (ConvertTo-Json -InputObject $retained -Compress)) } } } }
        Step 'remove the task that started the copy without administrator rights' { Get-ScheduledTask -TaskName $plainTask -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false }
        Step 'remove the sign-in start' { Get-SignInStart | Unregister-ScheduledTask -Confirm:$false }
        Step 'remove the saved launch settings fixture' { if (Test-Path -LiteralPath $profileRoot) { Remove-Item -LiteralPath $profileRoot -Recurse -Force } }
        Step 'remove the work folder' { if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force } }
        Check (-not (Get-SignInStart).Count -and -not (Test-Path -LiteralPath $profileRoot)) 'no sign-in start or saved launch settings are left' ''
    }
    Log ('RESULT failures=' + $script:Failures + ' skipped=0')
    'x' | Set-Content (Join-Path $OutDir 'sign-in-hold.done')
}
