param(
    [Parameter(Mandatory)][ValidateSet('before', 'after', 'undo-blocker', 'timer-on', 'clm-remove', 'timer-repair')][string]$Phase,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Exe = 'C:\Program Files\Roo Industries\Optimization Suite\app\RooIndustries.OptimizationSuite.App.exe',
    [string]$InstalledEpochLease
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class MigrationU32 {
 [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
 [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hgt, uint flags);
 [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
 [DllImport("shell32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CommandLineToArgvW(string command,out int count);
 [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
 public static string[] SplitCommandLine(string command){int count;var memory=CommandLineToArgvW(command,out count);if(memory==IntPtr.Zero)throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());try{var arguments=new string[count];for(int i=0;i<count;i++)arguments[i]=Marshal.PtrToStringUni(Marshal.ReadIntPtr(memory,i*IntPtr.Size));return arguments;}finally{LocalFree(memory);}}
}
'@
[MigrationU32]::SetProcessDPIAware() | Out-Null
[MigrationU32]::SetThreadExecutionState([uint32]2147483651) | Out-Null
$A = [Windows.Automation.AutomationElement]; $TS = [Windows.Automation.TreeScope]; $CT = [Windows.Automation.ControlType]
$script:LogPath = Join-Path $OutDir ('migration-' + $Phase + '.log')
$script:Failures = 0
$Setting = 'windows.0689e69eedc05770'
$TimerSetting = 'windows.e9d78835a38cf818'
$BlockerSetting = 'windows.71e22a554a5cb947'
$BlockerFolder = Join-Path $env:ProgramFiles 'LogiDownloadAssistant'
$script:OlderAsked = 0
$script:OlderText = ''
$script:SawPreparing = $false
$Profile = 'roo-industries-migration-check'
$TimerProfile = 'roo-industries-migration-timer'
$SharedTimerProfile = 'roo-industries-migration-timer-shared'
$BlockerProfile = 'roo-industries-migration-blocker'
$RuleName = 'roo-industries-migration-rule'
$Personalize = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
$StatePath = Join-Path $env:TEMP 'roo-industries-migration-state.json'
$ProbePath = Join-Path $env:TEMP 'RooIndustriesMigrationProbe.exe'

function Log([string]$m) { [IO.File]::AppendAllText($script:LogPath, (Get-Date).ToUniversalTime().ToString('HH:mm:ss.fff') + 'Z ' + $m + "`r`n") }
function Check([bool]$ok, [string]$name, [string]$detail) { if (-not $ok) { $script:Failures++ }; Log ($(if ($ok) { 'PASS ' } else { 'FAIL ' }) + $name + ' :: ' + $detail) }
$install = Split-Path (Split-Path $Exe -Parent) -Parent
$scripts = Join-Path $install 'backend\scripts'
$hostExe = Join-Path $install 'backend\bin\optimizer\Optimizer.Host.exe'
$system = [Environment]::GetFolderPath('System')
. (Join-Path $PSScriptRoot 'LauncherChecks.Common.ps1')
. (Join-Path $PSScriptRoot 'CleanupOwnership.Common.ps1')
. (Join-Path $PSScriptRoot 'LoadTimesHandoff.Common.ps1')
$handoff = if ($InstalledEpochLease) { New-HandoffContext (Split-Path $OutDir -Parent) $InstalledEpochLease }
. (Join-Path $PSScriptRoot '..\ConstrainedRun.Common.ps1')
$script:MigrationProbe = $null
$script:MigrationProbeIdentity = $null
$script:MigrationFile = $null
$script:MigrationFileIdentity = $null
$script:AppReceipt = $null
$script:AfterOpened = $false
$script:TimerUndo = 'due'
$script:PersistentOutputTasks = @()
$script:PersistentOutputProcesses = @()
function Blocker-Receipts { @(foreach ($folder in (Join-Path $env:LOCALAPPDATA 'RooOptimizationSuite'), (Join-Path $env:LOCALAPPDATA 'RooIndustriesOptimizationSuite')) { if (Test-Path -LiteralPath $folder) { Get-ChildItem -LiteralPath $folder -Recurse -Filter 'logitech-downloads.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName } } }) }
function Timer-Task { @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'RooIndustries.Timer.*' })[0] }
function Timer-Pins($task) {
    if (-not $task) { return @() }
    $script = [regex]::Match([string]$task.Actions[0].Arguments, '-File "([^"]+startup\.ps1)"').Groups[1].Value
    if ($script -and (Test-Path -LiteralPath $script)) { @([regex]::Matches((Get-Content -LiteralPath $script -Raw), '-cne ''([0-9A-F]{64})''') | ForEach-Object { $_.Groups[1].Value }) } else { @() }
}
function Timer-Registration($Task, [string]$ControlRoot, [switch]$Earlier) {
    $startup = Get-Content -LiteralPath (Join-Path $ControlRoot 'startup.json') -Raw | ConvertFrom-Json
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if (-not $Task -or $Task.TaskPath -cne '\' -or $startup.phase -cne 'created' -or $startup.taskName -cne $Task.TaskName -or $startup.owner.machine -ine $env:COMPUTERNAME -or $startup.owner.userSid -cne $sid) { throw 'Timer registration does not match its ownership receipt; retained.' }
    $taskReceipt = Get-OwnedTaskReceipt $Task.TaskName $Task.TaskPath
    Add-Type -AssemblyName System.Xml.Linq
    $definition = [Xml.Linq.XDocument]::Parse($taskReceipt.xml)
    $enabled = $definition.Root.Element($definition.Root.Name.Namespace + 'Settings').Element($definition.Root.Name.Namespace + 'Enabled')
    if ($enabled) { $enabled.Remove() }
    $fingerprint = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($definition.ToString([Xml.Linq.SaveOptions]::DisableFormatting) + "`n" + $taskReceipt.sddl))).Replace('-', '')
    if ($fingerprint -ine $startup.definitionHash) { throw 'Timer task native XML/security fingerprint differs from its startup receipt; retained.' }
    if (@($Task.Actions).Count -ne 1 -or [string]$Task.Actions[0].Execute -ine (Join-Path $system 'conhost.exe')) { throw 'Timer task action differs from its startup receipt; retained.' }
    if ($Earlier) {
        $earlierScript = Join-Path $ControlRoot 'startup.ps1'
        $earlierAction = '--headless "' + (Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe') + '" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $earlierScript + '"'
        if ($null -ne $startup.script -or [string]$Task.Actions[0].Arguments -ine $earlierAction -or $startup.scriptHash -ine (Get-FileHash -LiteralPath $earlierScript -Algorithm SHA256).Hash) { throw 'Earlier timer task action differs from its startup receipt; retained.' }
        return $taskReceipt
    }
    $shipped = Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1'
    if ($startup.script -ine $shipped -or $startup.scriptHash -ine (Get-FileHash -LiteralPath $shipped -Algorithm SHA256).Hash -or -not (Test-ShippedTimerAction ([string]$Task.Actions[0].Arguments) $ControlRoot)) { throw 'Timer task action differs from its startup receipt; retained.' }
    $taskReceipt
}
function Timer-Ownership($Task, [string]$ControlRoot, [string]$SessionPath, [DateTime]$StartedAfter, [ValidateSet('worker','autostart')][string]$LaunchKind = 'worker', [switch]$Earlier) {
    $taskReceipt = Timer-Registration $Task $ControlRoot -Earlier:$Earlier
    $state = Get-Content -LiteralPath $SessionPath -Raw | ConvertFrom-Json
    $launchPath = Join-Path $(if ($LaunchKind -ceq 'autostart') { Split-Path $SessionPath -Parent } else { $ControlRoot }) 'launch.json'
    $launch = Get-Content -LiteralPath $launchPath -Raw | ConvertFrom-Json
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $assembly = Join-Path (Split-Path $hostExe -Parent) 'Optimizer.Host.dll'
    if ($launch.owner.machine -ine $env:COMPUTERNAME -or $launch.owner.userSid -cne $sid -or $launch.root -ine $ControlRoot -or $launch.assemblyPath -ine $assembly -or $launch.assemblyHash -ine (Get-FileHash -LiteralPath $assembly -Algorithm SHA256).Hash -or
        ($state.launch | ConvertTo-Json -Depth 8 -Compress) -cne ($launch | ConvertTo-Json -Depth 8 -Compress) -or $state.executable -ine $hostExe -or -not $state.acquired -or $state.released -or $null -ne $state.error) { throw 'Timer output does not match this installed helper and its startup/launch receipts; retained.' }
    $row = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $state.processId) -ErrorAction Stop
    $arguments = if ($row) { [MigrationU32]::SplitCommandLine([string]$row.CommandLine) } else { @() }
    if (-not $row -or $row.ExecutablePath -ine $hostExe -or $arguments.Count -ne 3 -or -not [string]::Equals($arguments[0], $hostExe, [StringComparison]::OrdinalIgnoreCase) -or $arguments[1] -cne '--timer-worker' -or -not [string]::Equals($arguments[2], $launchPath, [StringComparison]::OrdinalIgnoreCase)) { throw 'Timer worker command differs from its launch receipt; retained.' }
    $process = Get-Process -Id $state.processId -ErrorAction Stop
    try {
        $owned = New-OwnedProcess $process
        if ($owned.Identity.creationTimeFileTimeUtc -cne [string]$state.creationTime -or $owned.Identity.imagePath -ine [RooIndustriesValidationOwnership.Native]::Canonical($hostExe) -or $process.StartTime.ToUniversalTime() -lt $StartedAfter) { throw 'Timer worker native identity differs from its session receipt; retained.' }
        [pscustomobject]@{task=$taskReceipt;process=$owned.Identity;sessionPath=$SessionPath;sessionSha256=(Get-FileHash -LiteralPath $SessionPath -Algorithm SHA256).Hash}
    } finally { $process.Dispose() }
}
function Timer-WorkerLive($Identity) { $process = Get-Process -Id $Identity.pid -ErrorAction SilentlyContinue; if (-not $process) { return $false }; try { $owned = $null; try { $owned = New-OwnedProcess $process } catch { $denied = $_.Exception.GetBaseException(); if ($denied -isnot [ComponentModel.Win32Exception] -or $denied.NativeErrorCode -ne 5) { throw } }; $null -ne $owned -and $owned.Identity.creationTimeFileTimeUtc -ceq [string]$Identity.creationTimeFileTimeUtc } finally { $process.Dispose() } }
function Test-ShippedTimerAction([string]$Arguments, [string]$ControlRoot) {
    $values = '--headless', (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'), '-WindowStyle', 'Hidden', '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1')
    $prefix = (@($values | ForEach-Object { if ($_.Contains(' ')) { '"' + $_ + '"' } else { $_ } }) -join ' ') + ' '
    if (-not $Arguments.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or $Arguments.Substring($prefix.Length) -cnotmatch '\A(?:[0-9A-F]{4})+\z') { return $false }
    $hex = $Arguments.Substring($prefix.Length)
    (-join @(for ($index = 0; $index -lt $hex.Length; $index += 4) { [char][int]('0x' + $hex.Substring($index, 4)) })) -ieq $ControlRoot -and -not (Test-Path -LiteralPath (Join-Path $ControlRoot 'startup.ps1'))
}
function Timer-StartupEvidence([string]$ControlRoot, $Task) {
    $scriptPath = Join-Path $ControlRoot 'startup.ps1'; $receiptPath = Join-Path $ControlRoot 'startup.json'
    $scriptExists = Test-Path -LiteralPath $scriptPath -PathType Leaf; $receiptExists = Test-Path -LiteralPath $receiptPath -PathType Leaf
    $receipt = if ($receiptExists) { Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json } else { $null }
    [ordered]@{ root=$ControlRoot; taskPresent=($null -ne $Task); taskName=$(if ($Task) { $Task.TaskName } else { $null }); scriptExists=$scriptExists; receiptExists=$receiptExists; scriptSha256=$(if ($scriptExists) { (Get-FileHash -LiteralPath $scriptPath).Hash } else { $null }); scriptBytes=$(if ($scriptExists) { (Get-Item -LiteralPath $scriptPath).Length } else { $null }); receiptSha256=$(if ($receiptExists) { (Get-FileHash -LiteralPath $receiptPath).Hash } else { $null }); receiptTaskName=$receipt.taskName; receiptPhase=$receipt.phase; receiptOwnerSid=$receipt.owner.userSid; receiptOwnerMachine=$receipt.owner.machine; receiptScriptHash=$receipt.scriptHash }
}
function Invoke-ConstrainedSetup([string]$Action) {
    $log = Join-Path $OutDir ('setup-clm-' + $Action.ToLowerInvariant() + '.log')
    $body = Join-Path $OutDir ('setup-clm-' + $Action.ToLowerInvariant() + '.body.txt')
    $command = '$ExecutionContext.SessionState.LanguageMode=''ConstrainedLanguage''; ' + (Get-ConstrainedRun (Join-Path $scripts 'Invoke-GovernorSetup.ps1') ('-Action ' + $Action + ' -AppRoot ' + ("'"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($install)+"'") + ' -LogPath ' + ("'"+[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($log)+"'")) $body) + '; exit $LASTEXITCODE'
    $run = Start-Process -FilePath (Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe') -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) -WindowStyle Hidden -Wait -PassThru
    [ordered]@{ completed=$true; exit=$run.ExitCode; process=[ordered]@{ creationTimeFileTimeUtc=$run.StartTime.ToFileTimeUtc() }; elapsedMilliseconds=[long][Math]::Ceiling(($run.ExitTime - $run.StartTime).TotalMilliseconds) } | ConvertTo-Json | Set-Content -LiteralPath ($log -replace '\.log$', '.run.json') -Encoding UTF8
    $run, $(if (Test-Path -LiteralPath $log) { [IO.File]::ReadAllText($log) } else { '' }), (Get-ConstrainedMode $body)
}
function Invoke-ConstrainedGameCleanup {
    $out = Join-Path $OutDir 'uninstall-clm-game-cleanup.out.txt'; $err = Join-Path $OutDir 'uninstall-clm-game-cleanup.err.txt'
    $body = Join-Path $OutDir 'uninstall-clm-game-cleanup.body.txt'
    $command = '$ExecutionContext.SessionState.LanguageMode=''ConstrainedLanguage''; ' + (Get-ConstrainedRun (Join-Path $scripts 'Invoke-ProtectedGameSession.ps1') '-Action RemoveAll -ConfirmApply' $body) + '; exit $LASTEXITCODE'
    $run = Start-Process -FilePath (Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe') -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) -WorkingDirectory $install -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $run, [IO.File]::ReadAllText($out), [IO.File]::ReadAllText($err), (Get-ConstrainedMode $body)
}
function Stop-PriorTimer($Task, [string]$ControlRoot, [string]$SessionPath) {
    if (-not (Test-Path -LiteralPath $SessionPath)) { return }
    $prior = Get-Content -LiteralPath $SessionPath -Raw | ConvertFrom-Json
    if (-not $prior.acquired -or $prior.released -or -not (Timer-WorkerLive @{ pid = $prior.processId; creationTimeFileTimeUtc = $prior.creationTime })) { return }
    $priorTimer = Timer-Ownership $Task $ControlRoot $SessionPath ([DateTime]::MinValue)
    Stop-OwnedProcessIdentity $priorTimer.process
    Check $true 'the existing exact owned timer worker was stopped' ('pid=' + $priorTimer.process.pid + ' creation=' + $priorTimer.process.creationTimeFileTimeUtc)
}
function Saved-BeforeProtection([string]$file) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $markers = Get-Item -LiteralPath (Get-RooIndustriesMarkerKey '') -ErrorAction SilentlyContinue
    for ($directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($file)); $directory; $directory = [IO.Path]::GetDirectoryName($directory)) { if ($markers -and $null -ne $markers.GetValue((Get-RooIndustriesDataRootMarkerName $directory))) { return -not (Test-RooIndustriesWrittenAfterProtection $file) } }
    $false
}
function Timer-Files([string]$ControlRoot) { @('startup.ps1', 'startup.json' | ForEach-Object { $f = Join-Path $ControlRoot $_; $_ + '=' + $(if (Test-Path -LiteralPath $f) { (Get-FileHash -LiteralPath $f).Hash } else { '<absent>' }) }) }
function Installed-Helper-Hashes { @((Join-Path (Split-Path $hostExe -Parent) 'Optimizer.Host.dll'), $hostExe | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash }) }
function Policy-Tasks { @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like '*OptimizationSuite.ProcessRules.*' }) }
function Policy-Workers([string]$requestPath) { if (-not $requestPath) { return @() }; @(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'policy-run' -and $_.CommandLine.IndexOf($requestPath, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
function Any-Policy-Workers { @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -in 'Optimizer.Host.exe', 'dotnet.exe' -and [string]$_.CommandLine -match 'policy-run' }) }
function Data-Root {
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    $markers = Get-Item -LiteralPath 'HKLM:\SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots' -ErrorAction SilentlyContinue
    $current = Join-Path $local 'RooIndustriesOptimizationSuite'; $legacy = Join-Path $local ('RooIndustriesOptimizationSuite' -replace 'Industries','')
    if ((Test-Path -LiteralPath $legacy -PathType Container) -and -not ($markers -and $null -ne $markers.GetValue($current.ToUpperInvariant()) -and $null -eq $markers.GetValue($legacy.ToUpperInvariant()))) { $legacy } else { $current }
}
function Shot([string]$name) {
    $bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $b = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height; $g = [Drawing.Graphics]::FromImage($b)
    $g.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $b.Size); $b.Save((Join-Path $OutDir ('shot-' + $Phase + '-' + $name + '.png')), [Drawing.Imaging.ImageFormat]::Png); $g.Dispose(); $b.Dispose()
}
function WaitFor([scriptblock]$probe, [double]$seconds, [string]$what) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) { try { $r = & $probe } catch { $r = $null }; if ($r) { return $r }; Start-Sleep -Milliseconds 100 }
    throw "Timed out waiting for $what"
}
function WaitEnabled([string]$id, [double]$seconds, [string]$page) {
    $deadline = (Get-Date).AddSeconds($seconds); $last = 'not found'
    while ((Get-Date) -lt $deadline) {
        try { $b = ById $id; if (-not $b) { $last = 'not found' } elseif ($b.Current.IsEnabled) { return $b } else { $last = 'IsEnabled=False' } } catch { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 100
    }
    throw "Timed out after $seconds s waiting for $id on $page to be enabled; last state: $last"
}
function ById($id) { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::AutomationIdProperty, $id)) }
function Texts { @($script:Win.FindAll($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Text)) | Where-Object { -not $_.Current.IsOffscreen } | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) }
function Control-State($e) { "'" + $e.GetCurrentPropertyValue($A::NameProperty) + "' (id '" + $e.GetCurrentPropertyValue($A::AutomationIdProperty) + "', enabled " + $e.GetCurrentPropertyValue($A::IsEnabledProperty) + ')' }
function Use-Control($e, [scriptblock]$act) {
    if (-not $e) { throw 'The control to use was not found.' }
    $seen = $null
    try {
        $seen = Control-State $e
        $deadline = (Get-Date).AddSeconds(60)
        while (-not $e.GetCurrentPropertyValue($A::IsEnabledProperty)) { if ((Get-Date) -ge $deadline) { throw 'it stayed disabled for 60 seconds' }; Start-Sleep -Milliseconds 100 }
        & $act
    } catch {
        $failure = $_.Exception
        try { $seen = Control-State $e } catch { $seen = if ($seen) { 'the control last seen as ' + $seen + ', now gone' } else { 'a control that is no longer available' } }
        throw [InvalidOperationException]::new('Could not use ' + $seen + ': ' + $failure.Message, $failure)
    }
}
function Invoke-Element($e) {
    Use-Control $e {
        $p = $null
        if ($e.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke() }
        elseif ($e.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select() }
        elseif ($e.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern, [ref]$p)) { $p.Toggle() }
        else { throw 'it offers no Invoke, SelectionItem or Toggle pattern' }
    }
}
function Set-Toggle($e, [bool]$on) {
    Use-Control $e {
        $pattern = $e.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
        if (([string]$e.GetCurrentPropertyValue([Windows.Automation.TogglePattern]::ToggleStateProperty) -eq 'On') -ne $on) { $pattern.Toggle(); Start-Sleep -Milliseconds 400 }
    }
}
function Set-Expanded($e, [bool]$open) {
    Use-Control $e {
        $pattern = $e.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        if (([string]$e.GetCurrentPropertyValue([Windows.Automation.ExpandCollapsePattern]::ExpandCollapseStateProperty) -eq 'Expanded') -ne $open) { if ($open) { $pattern.Expand() } else { $pattern.Collapse() } }
    }
}
function Select-Item($e) { Use-Control $e { $e.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select() } }
function Set-Text($e, [string]$text) { Use-Control $e { $e.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($text) } }
function Nav([string]$name) {
    $item = WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty, $name), [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::ListItem))) } 30 "nav $name"
    Invoke-Element $item; Log "nav $name"
}
function Older-Dialog { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Saved by an older version')) }
function Tweaks-Idle {
    $deadline = (Get-Date).AddSeconds(600); $seen = $false
    while ((Get-Date) -lt $deadline) {
        $dialog = $null; try { $dialog = Older-Dialog } catch {}
        if ($dialog) {
            if (-not $seen) {
                $seen = $true; $script:OlderAsked++
                $script:OlderText = (@(Texts | Where-Object { $_ -like '*saved by an older version*' }) -join ' | ')
                Log ('the app asked about the backup saved by an older version: ' + $script:OlderText)
                Shot 'older-version'
                $continue = $script:Win.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Continue'), [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Button)))
                if ($continue) { Invoke-Element $continue }
            }
        } else {
            $seen = $false
            $r = ById 'WindowsTweaksRefresh'; $s = ById 'WindowsTweaksStatus'
            if ($r -and $r.Current.IsEnabled -and $s -and $s.Current.Name -notmatch '^Loading') { return $s.Current.Name }
        }
        Start-Sleep -Milliseconds 150
    }
    throw 'Timed out waiting for Windows tweaks idle'
}
function Review-Texts { @((ById 'WindowsTweaksReview').FindAll($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Text)) | ForEach-Object { $_.Current.Name } | Where-Object { $_ }) }
function Transparency { $v = Get-ItemProperty $Personalize -Name EnableTransparency -ErrorAction SilentlyContinue; if ($v) { [string]$v.EnableTransparency } else { '<absent>' } }
function Read-MigrationTweakState {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\RooIndustriesOptimizationSuite\Tweaks\' + $sid)
        if (-not $key) { throw 'Migration tweak State key is missing.' }
        try {
            $security = $key.GetAccessControl()
            if ($security.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin 'S-1-5-18', 'S-1-5-32-544') { throw 'Migration tweak State owner is unprotected.' }
            foreach ($ace in $security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
                if ($ace.AccessControlType -eq 'Allow' -and -not ($ace.IdentityReference.Value -eq 'S-1-3-0' -and ($ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) -and $ace.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' -and ([long]$ace.RegistryRights -band 0xD0006)) { throw 'Migration tweak State has an untrusted writer.' }
            }
            if ($key.GetValueKind('State') -ne 'Binary') { throw 'Migration tweak State is not Binary.' }
            $bytes = [byte[]]$key.GetValue('State')
        } finally { $key.Dispose() }
    } finally { $base.Dispose() }
    $saved = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    if ($saved.schemaVersion -ne 1 -or $saved.context.owner.userSid -cne $sid -or $saved.context.owner.machine -ine $env:COMPUTERNAME -or $saved.PSObject.Properties.Name -notcontains 'profiles') { throw 'Migration tweak State context or schema differs.' }
    Log ('tweak State bytes=' + $bytes.Length + ' sha256=' + [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', ''))
    return $saved
}
function Has-SavedChoices([string]$id) { $choices = Join-Path (Data-Root) 'settings\windows-choices.json'; (Test-Path -LiteralPath $choices) -and @((Get-Content -LiteralPath $choices -Raw | ConvertFrom-Json).profiles | Where-Object id -CEQ $id).Count -gt 0 }
function Has-Profile([string[]]$texts) { for ($i = 0; $i -lt $texts.Count - 1; $i++) { if ($texts[$i] -ceq $Profile -and $texts[$i + 1] -match 'settings? · undo (it|them) in Windows tweaks$') { return $true } }; return $false }
function Undo-Texts { Nav 'Undo changes'; $seen = @{ last = $null }; WaitFor { $t = @(Texts); $prev = $seen.last; $seen.last = if (($t -contains 'What you can undo') -and ($t -notcontains 'Checking what you can undo')) { $t -join "`n" } else { $null }; if ($null -ne $seen.last -and $seen.last -ceq $prev) { $t } } 60 'Undo page' }
function Select-Tab([string]$id) { Invoke-Element (WaitFor { ById $id } 20 $id); Start-Sleep 1 }
function Find-PickItem($combo, [string]$like) {
    $item = @($combo.FindAll($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::ListItem)) | Where-Object { $_.Current.Name -like $like })[0]
    if ($item) { return $item }
    $container = $null
    if (-not $combo.TryGetCurrentPattern([Windows.Automation.ItemContainerPattern]::Pattern, [ref]$container)) { return $null }
    $cursor = $null
    for ($i = 0; $i -lt 1000; $i++) {
        $cursor = $container.FindItemByProperty($cursor, $null, $null)
        if (-not $cursor) { return $null }
        $virtual = $null; $isVirtual = $cursor.TryGetCurrentPattern([Windows.Automation.VirtualizedItemPattern]::Pattern, [ref]$virtual)
        $name = $cursor.Current.Name
        if (-not $name -and $isVirtual) { $virtual.Realize(); $name = $cursor.Current.Name }
        if ($name -notlike $like) { continue }
        if ($isVirtual) { $virtual.Realize() }
        $scroll = $null; if ($cursor.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern, [ref]$scroll)) { $scroll.ScrollIntoView() }
        return $cursor
    }
    $null
}
function Pick([string]$id, [string]$like) {
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $combo = WaitEnabled $id 60 'Games > Processes'
        Set-Expanded $combo $true; Start-Sleep -Milliseconds 700
        $item = WaitFor { Find-PickItem $combo $like } 20 "$id item $like"
        try { Select-Item $item }
        catch {
            $cause = $_.Exception; while ($cause -and $cause -isnot [Windows.Automation.ElementNotEnabledException] -and $cause -isnot [Windows.Automation.ElementNotAvailableException]) { $cause = $cause.InnerException }
            if (-not $cause -or $attempt -eq 4) { throw }
            Log "the $id list was refreshed while choosing $like; trying again"
            Start-Sleep -Seconds 2
            continue
        }
        Start-Sleep -Milliseconds 500
        Set-Expanded $combo $false
        return
    }
}
function Process-Status([string]$pattern, [double]$seconds, [string]$what) { WaitFor { $s = ById 'ProcessStatus'; if ($s -and $s.Current.Name -match $pattern) { $s.Current.Name } } $seconds $what }
function Probe-Priority($id) { try { [string](Get-Process -Id $id -ErrorAction Stop).PriorityClass } catch { '<gone>' } }
function Set-Profile([string]$profileName = $Profile) {
    $advanced = WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Show advanced options')) } 20 'Show advanced options'
    Set-Toggle $advanced $true; Start-Sleep 1
    $expander = WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Profiles & tools')) } 20 'Profiles & tools'
    Set-Expanded $expander $true; Start-Sleep 1
    $name = WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Profile name'), [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Edit))) } 20 'Profile name box'
    Set-Text $name $profileName; Start-Sleep 1
}
function Restore-Profile([string]$profileName, [string]$expect, [string]$forbid, [switch]$MayBeEmpty) {
    Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
    Set-Profile $profileName
    $restore = WaitEnabled 'WindowsTweaksRestore' 60 'Windows tweaks'
    Invoke-Element $restore; Start-Sleep 2; Tweaks-Idle | Out-Null
    Apply-Reviewed "restore $profileName" $expect $forbid -MayBeEmpty:$MayBeEmpty
}
function Clear-Picks {
    Invoke-Element (WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.AndCondition]::new([Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Undo picks'), [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Button))) } 20 'Undo picks button')
    WaitFor { $s = ById 'WindowsTweaksStatus'; $s -and $s.Current.Name -eq 'Nothing selected' } 20 'previous selections cleared' | Out-Null
}
function Assert-TimerProfileOnly([string]$when) {
    $saved = @((Read-MigrationTweakState).profiles | Where-Object id -CEQ $TimerProfile)
    $controls = @($saved.controls | Where-Object { $null -ne $_ })
    $startup = @($controls | Where-Object { $_.target.address.kind -eq 'timer-startup' }).Count
    $request = @($controls | Where-Object { $_.target.address.kind -eq 'timer' -and $_.target.address.property -eq 'half-millisecond' }).Count
    $other = @(@($saved.claims) + $controls | Where-Object { $null -ne $_ -and $_.settingId -cne $TimerSetting }).Count
    $only = $saved.Count -eq 1 -and @($saved.selections).Count -eq 1 -and $saved[0].selections[0].settingId -ceq $TimerSetting -and $startup -ge 1 -and $request -ge 1 -and $startup + $request -eq $controls.Count -and $other -eq 0
    Check $only "the $when timer profile claims only the half-millisecond request and timer startup" ('profiles=' + $saved.Count + ' selections=' + @($saved.selections).Count + ' controls=' + $controls.Count + ' startup=' + $startup + ' request=' + $request + ' other=' + $other)
    if (-not $only) { throw 'Timer fixture shares another setting; refusing to continue.' }
}
function Remove-AfterChanges {
    if ($script:TimerUndo -eq 'refused') { Log ('CLEANUP NEEDED: the ' + $TimerProfile + ' profile stays applied because another profile shares its timer-startup') }
    elseif ($script:TimerUndo -eq 'due') { try { Restore-Profile $TimerProfile 'timer' 'Transparency|Hypervisor|SEHOP|IPv6|Firewall|Defender|Logitech' } catch { $script:Failures++; Log ('CLEANUP NEEDED: the ' + $TimerProfile + ' profile may still be applied: ' + $_.Exception.Message) } }
    Nav 'Games'; Start-Sleep 1; Select-Tab 'ProcessesTab'
    Set-Expanded (WaitFor { ById 'ProcessSavedRules' } 10 'saved rules') $true; Start-Sleep 1
    Pick 'ProcessRulesList' ($RuleName + '*')
    Invoke-Element (WaitEnabled 'ProcessDeleteRule' 30 'Games > Processes')
    $deleted = Process-Status '^(Rule deleted|Couldn.t update the rule)' 180 'rule delete'
    $released = $null; try { $released = WaitFor { if ((Probe-Priority $state.probeId) -eq 'Normal') { $true } } 60 'rule released' } catch {}
    Check ($deleted -match '^Rule deleted' -and [bool]$released) 'deleting the migrated rule gives the probe its normal priority back' ($deleted + ' priority=' + (Probe-Priority $state.probeId))
    Shot 'done'
}
function Show-Advanced([bool]$on) { Set-Toggle (WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Show advanced options')) } 20 'Show advanced options') $on; Start-Sleep 1 }
function Choose-Setting([string]$settingId, [string]$search, [string]$choice) {
    $box = WaitFor { ById 'WindowsTweaksSearch' } 30 'search box'
    Set-Text $box $search; Start-Sleep 1
    $selector = WaitFor { ById ($settingId + '.select') } 30 ($search + ' row')
    Set-Toggle $selector $false; Set-Toggle $selector $true
    $combo = $null; try { $combo = WaitFor { ById ($settingId + '.value') } 5 'value combo' } catch {}
    if ($combo) {
        Set-Expanded $combo $true; Start-Sleep -Milliseconds 800
        $item = WaitFor { $combo.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, $choice)) } 10 "choice $choice"
        Select-Item $item; Start-Sleep -Milliseconds 500
    } else {
        Log ("$search offers a single change, so its switch alone selects it")
    }
    Invoke-Element (WaitEnabled 'WindowsTweaksPreview' 30 'Windows tweaks'); Start-Sleep 2; Tweaks-Idle | Out-Null
}
function Apply-Reviewed([string]$what, [string]$expect = 'Transparency', [string]$forbid = 'timer|Hypervisor|SEHOP|IPv6|Firewall|Defender', [switch]$MayBeEmpty) {
    $script:Reviewed = @()
    if ($MayBeEmpty -and (Tweaks-Idle) -cin 'Selected values already match', 'Remove this saved profile') { Log "$what review has no Windows changes" } else {
        try {WaitFor { $r = ById 'WindowsTweaksReview'; if ($r -and @($r.FindAll($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::ControlTypeProperty, $CT::Text))).Count) { $r } } 60 "$what review" | Out-Null} catch { Log ('the review did not appear; status: ' + (ById 'WindowsTweaksStatus').Current.Name + ' | detail: ' + (ById 'WindowsTweaksDetail').Current.Name + ' | texts: ' + ((Texts | Select-Object -First 40) -join ' | ')); throw }
        $texts = @(Review-Texts); $script:Reviewed = $texts
        Log ("$what review: " + ($texts -join ' | '))
        if ((($texts -join ' ') -notmatch $expect) -or @($texts | Where-Object { $_ -match $forbid }).Count) { throw "$what review is not exactly the $expect change; refusing to apply" }
    }
    Set-Toggle (ById 'WindowsTweaksApproval') $true
    Invoke-Element (WaitEnabled 'WindowsTweaksApply' 30 'Windows tweaks')
    Start-Sleep 2
    Tweaks-Idle | Out-Null
}
function Log-Since([string]$path, [long]$from) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
    try { if ($stream.Length -lt $from) { $from = 0 }; $stream.Position = $from; (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
}
function Close-App { if ($script:App -and -not $script:App.HasExited) { $script:App.CloseMainWindow() | Out-Null; if (-not $script:App.WaitForExit(20000)) { Stop-OwnedProcess $script:AppReceipt } } }
function Timer-Row([string]$current, [string]$detail) {
    $box = WaitFor { ById 'WindowsTweaksSearch' } 30 'search box'
    Set-Text $box 'Start timer at Windows sign-in'; Start-Sleep 1
    $name = 'Start timer at Windows sign-in: current value '
    $seen = WaitFor { $e = $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, $name + $current)); if ($e) { $e.Current.Name } } 30 ('timer startup row reading ' + $current)
    if ($detail) { WaitFor { $script:Win.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, $detail)) } 10 'timer startup row detail' | Out-Null }
    $seen
}
function Simple-TimerRow([string]$repair) {
    Show-Advanced $false
    Set-Text (WaitFor { ById 'WindowsTweaksSearch' } 30 'search box') 'Start timer at Windows sign-in'; Start-Sleep 1
    $simple = $null; try { $simple = WaitFor { $t = @(Texts); if (($t -ccontains 'Needs repair') -and ($t -ccontains $repair)) { $t } } 30 'the simple timer startup row to read Needs repair' } catch {}
    $shown = @(Texts | Where-Object { $_ -ceq 'Needs repair' -or $_ -ceq $repair -or $_ -like 'On · *' })
    [pscustomobject]@{ ok = $null -ne $simple -and -not ($shown -like 'On · *'); shown = $shown -join ' | ' }
}
function Timer-Workers { @(Get-CimInstance Win32_Process -Filter "Name='Optimizer.Host.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -ieq $hostExe -and [string]$_.CommandLine -match '--timer-worker' }) }
function Open-App {
    if (@(Get-Process RooIndustries.OptimizationSuite.* -ErrorAction SilentlyContinue).Count) { throw 'An app is already open; refusing to stop an unowned process.' }
    $script:App = Start-Process $Exe -PassThru
    $script:AppReceipt = New-OwnedProcess $script:App
    $script:Win = $null
    $deadline = (Get-Date).AddSeconds(900)
    while ((Get-Date) -lt $deadline -and -not $script:Win) {
        $windows = @($A::RootElement.FindAll($TS::Children, [Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty, $script:App.Id)) | Where-Object { $_.Current.NativeWindowHandle -ne 0 })
        foreach ($window in $windows) {
            if (-not $script:SawPreparing -and $window.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Preparing your saved settings'))) {
                $script:SawPreparing = $true; Shot 'preparing'; Log 'the Preparing your saved settings window is showing'
            }
        }
        $script:Win = @($windows | Where-Object { ($_.Current.Name -like 'Performance Vertex Utility*' -or $_.Current.Name -like 'Roo Industries*') -and $_.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, 'Start here')) })[0]
        if (-not $script:Win) { Start-Sleep -Milliseconds 200 }
    }
    if (-not $script:Win) { throw 'Timed out waiting for the main window and Home' }
    $h = [IntPtr]::new($script:Win.Current.NativeWindowHandle); [MigrationU32]::ShowWindow($h, 9) | Out-Null; [MigrationU32]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, 1600, 1000, 0x0040) | Out-Null; [MigrationU32]::SetForegroundWindow($h) | Out-Null
}

function Read-MigrationProbeOwnership($State) {
    if (-not $State.probeIdentity -or -not $State.probeFileIdentity -or -not $State.probeIdentity.creationTimeFileTimeUtc) { throw 'Migration ownership receipt is missing; resources retained.' }
    if ([int]$State.probeId -ne [int]$State.probeIdentity.pid -or [IO.Path]::GetFullPath($State.probeFileIdentity.path) -ine [IO.Path]::GetFullPath($ProbePath)) { throw 'Migration ownership fields disagree; resources retained.' }
    if ($State.probeIdentity.imagePath -ine [RooIndustriesValidationOwnership.Native]::Canonical($ProbePath)) { throw 'Migration image ownership differs; resources retained.' }
    [pscustomobject]@{probeIdentity=$State.probeIdentity;probeFileIdentity=$State.probeFileIdentity}
}

function Remove-MigrationProbe {
    $stopped = $true
    try {
        if ($script:MigrationProbeIdentity) { Stop-OwnedProcessIdentity $script:MigrationProbeIdentity }
        elseif ($script:MigrationProbe) { Stop-OwnedProcess $script:MigrationProbe }
    } catch { $stopped = $false; Log ('CLEANUP NEEDED: migration probe retained: ' + $_.Exception.Message) }
    if (-not $stopped) { return }
    try {
        if ($script:MigrationFile) { Remove-OwnedProbe $script:MigrationFile }
        elseif ($script:MigrationFileIdentity) { $file = Open-OwnedProbe $script:MigrationFileIdentity; try { Remove-OwnedProbe $file } finally { $file.Dispose() } }
    } catch { Log ('CLEANUP NEEDED: migration probe file retained: ' + $_.Exception.Message) }
}

$script:App = $null
try {
    if ($Phase -eq 'before') {
        if (Test-Path -LiteralPath $BlockerFolder) { throw "$BlockerFolder already exists on this PC; refusing to change it." }
        if ((Test-Path -LiteralPath $StatePath) -or (Test-Path -LiteralPath $ProbePath)) { throw 'Migration fixture already exists; recover it before starting.' }
        Open-App
        Log ('version ' + (Get-Item $Exe).VersionInfo.ProductVersion)
        $undo = @(Undo-Texts)
        if (Has-Profile $undo) { throw "A $Profile profile already exists on this PC; refusing to change it." }
        $registryBefore = Transparency
        Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
        Set-Profile
        Clear-Picks
        $search = WaitFor { ById 'WindowsTweaksSearch' } 30 'search box'
        Set-Text $search 'Transparency Effects'; Start-Sleep 1
        $row = WaitFor { ById ($Setting + '.select') } 30 'Transparency Effects row'
        $target = if ($registryBefore -eq '0') { 'On (1)' } else { 'Off (0)' }
        Set-Toggle $row $true
        $combo = WaitFor { ById ($Setting + '.value') } 20 'value combo'
        Set-Expanded $combo $true; Start-Sleep -Milliseconds 800
        $choice = WaitFor { $combo.FindFirst($TS::Descendants, [Windows.Automation.PropertyCondition]::new($A::NameProperty, $target)) } 10 "choice $target"
        Select-Item $choice; Start-Sleep -Milliseconds 500
        Invoke-Element (WaitEnabled 'WindowsTweaksPreview' 30 'Windows tweaks'); Start-Sleep 2; Tweaks-Idle | Out-Null
        Apply-Reviewed 'apply'
        WaitFor { if ((Transparency) -ne $registryBefore) { $true } } 60 'registry change' | Out-Null
        $registryApplied = Transparency
        Check ($registryApplied -ne $registryBefore) 'the earlier version applied the tweak profile' "before=$registryBefore after=$registryApplied"

        $script:MigrationFile = Copy-OwnedProbe (Join-Path $system 'PING.EXE') $ProbePath
        $script:MigrationFileIdentity = $MigrationFile.Identity
        $probe = Start-Process $ProbePath -ArgumentList '-n', '7200', '127.0.0.1' -WindowStyle Hidden -PassThru
        $script:MigrationProbe = New-OwnedProcess $probe
        $script:MigrationProbeIdentity = $MigrationProbe.Identity
        $probeId = $probe.Id
        (Get-Process -Id $probeId).PriorityClass = 'Normal'
        Check ((Probe-Priority $probeId) -eq 'Normal') 'the probe starts at normal priority (a process started by a scheduled task inherits below normal, so it is set explicitly)' ('priority=' + (Probe-Priority $probeId))
        Start-Sleep 3
        Nav 'Games'; Start-Sleep 1; Select-Tab 'ProcessesTab'
        Invoke-Element (WaitEnabled 'ProcessRefresh' 60 'Games > Processes'); Start-Sleep 2
        Pick 'ProcessPicker' '*RooIndustriesMigrationProbe*'
        Process-Status '^Controls for' 60 'probe controls' | Out-Null
        Pick 'cpuPriority' 'Below normal'
        Invoke-Element (WaitEnabled 'ProcessPreview' 30 'Games > Processes')
        Process-Status '^Review the requested controls' 60 'process review' | Out-Null
        Set-Expanded (WaitFor { ById 'ProcessSavedRules' } 10 'saved rules') $true; Start-Sleep 1
        Set-Text (WaitFor { ById 'ProcessRuleName' } 10 'rule name') $RuleName; Start-Sleep 1
        Invoke-Element (WaitEnabled 'ProcessSaveRule' 30 'Games > Processes')
        $saved = Process-Status '^(Rule saved and (on|enabled)\.|Rule saved\. The governor is paused|Saved rules need attention)' 180 'rule save'
        Check ($saved -match '^Rule saved') 'the earlier version saved the governor rule' ($saved + ' :: ' + (ById 'ProcessDetail').Current.Name)
        $enforced = $null; try { $enforced = WaitFor { if ((Probe-Priority $probeId) -eq 'BelowNormal') { $true } } 240 'rule enforced' } catch {}
        Check ([bool]$enforced) 'the earlier version enforces the rule on the probe' ('priority=' + (Probe-Priority $probeId))
        Shot 'saved'
        Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
        Set-Profile $TimerProfile
        Clear-Picks
        Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
        $timerApplyStarted = [DateTime]::UtcNow
        Apply-Reviewed 'timer apply' 'timer' 'Transparency|Hypervisor|SEHOP|IPv6|Firewall|Defender'
        Assert-TimerProfileOnly 'earlier'
        $timerTask = $null; try { $timerTask = WaitFor { @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'RooIndustries.Timer.*' })[0] } 90 'the sign-in timer task' } catch {}
        Check ($null -ne $timerTask) 'the earlier version registered the sign-in timer' ($(if ($timerTask) { $timerTask.TaskName + ' state=' + $timerTask.State } else { 'no RooIndustries.Timer task' }))
        $timerControl = Join-Path (Data-Root) 'operations\windows-timer'
        $timerOutput = Timer-Ownership $timerTask $timerControl (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RooIndustriesOptimizationSuite.Timer\session.json') $timerApplyStarted -Earlier
        Check ($null -ne $timerOutput.process) 'the earlier timer worker has an exact native identity and matching launch receipt' ('pid=' + $timerOutput.process.pid + ' session=' + $timerOutput.sessionPath + ' sha256=' + $timerOutput.sessionSha256)
        Shot 'timer'
        Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
        Set-Profile $BlockerProfile
        Clear-Picks
        Choose-Setting $BlockerSetting 'Logitech download folder writes' 'Enabled'
        Apply-Reviewed 'download folder blocker apply' 'Logitech' 'Transparency|timer|Hypervisor|SEHOP|IPv6|Firewall|Defender'
        $blockerState = Read-MigrationTweakState
        $savedBlocker = @($blockerState.profiles | Where-Object id -CEQ $BlockerProfile)
        $blockerClaims = @($savedBlocker.controls | Where-Object { $null -ne $_ })
        $timerClaims = @($blockerClaims | Where-Object { $_.target.address.kind -eq 'timer-startup' -or ($_.target.address.kind -eq 'timer' -and $_.target.address.property -eq 'half-millisecond') })
        $blockerOnly = $savedBlocker.Count -eq 1 -and @($savedBlocker.selections).Count -eq 1 -and $savedBlocker[0].selections[0].settingId -ceq $BlockerSetting -and $blockerClaims.Count -gt 0 -and @(@($savedBlocker.claims) + $blockerClaims | Where-Object { $null -ne $_ -and $_.settingId -cne $BlockerSetting }).Count -eq 0
        Check ($blockerOnly -and $timerClaims.Count -eq 0) 'the earlier blocker profile claims only the blocker, with no timer-startup or half-millisecond claim' ('profiles=' + $savedBlocker.Count + ' controls=' + $blockerClaims.Count + ' timerClaims=' + $timerClaims.Count)
        if (-not $blockerOnly -or $timerClaims.Count -gt 0) { throw 'Blocker fixture shares another setting; refusing to continue.' }
        $blockerFolderMade = $null; try { $blockerFolderMade = WaitFor { if (Test-Path -LiteralPath $BlockerFolder) { $true } } 90 'the download folder' } catch {}
        $receipts = @(Blocker-Receipts)
        Check ([bool]$blockerFolderMade -and $receipts.Count -ge 1) 'the earlier version applied the download folder blocker and saved its receipt, the file the older-version question is about' ('folder=' + [bool]$blockerFolderMade + ' receipts=' + ($receipts -join ','))
        Shot 'blocker'
        $oldRequest = Join-Path (Data-Root) 'process-rules\worker-request.json'
        $oldWorkers = @(Any-Policy-Workers | Where-Object {$_.CommandLine.IndexOf($oldRequest,[StringComparison]::OrdinalIgnoreCase) -ge 0} | ForEach-Object { [ordered]@{ pid = $_.ProcessId; created = $_.CreationDate.ToUniversalTime().ToString('o'); name = $_.Name } })
        $oldTasks = @(Policy-Tasks | ForEach-Object { $_.TaskName })
        Check ($oldWorkers.Count -ge 1 -and $oldTasks.Count -ge 1) 'the earlier version has a governor task and a running governor worker to replace' ('workers=' + $oldWorkers.Count + ' tasks=' + $oldTasks.Count)
        Stop-OwnedProcessIdentity $timerOutput.process
        $timerGone = -not (Timer-WorkerLive $timerOutput.process)
        $timerKept = @(Get-ScheduledTask -TaskName $timerTask.TaskName -TaskPath '\' -ErrorAction SilentlyContinue).Count -eq 1
        Check ($timerGone -and $timerKept) 'the exact earlier timer worker has ended, as after a crash, and the earlier sign-in task is still registered' ('pid=' + $timerOutput.process.pid + ' creation=' + $timerOutput.process.creationTimeFileTimeUtc + ' gone=' + $timerGone + ' task=' + $timerTask.TaskName + ' registered=' + $timerKept)
        $script:PersistentOutputTasks = @(Policy-Tasks | ForEach-Object { Get-OwnedTaskReceipt $_.TaskName $_.TaskPath }) + @($timerOutput.task)
        $script:PersistentOutputProcesses = @(Any-Policy-Workers | Where-Object { $_.CommandLine.IndexOf($oldRequest,[StringComparison]::OrdinalIgnoreCase) -ge 0 } | ForEach-Object { (New-OwnedProcess (Get-Process -Id $_.ProcessId)).Identity })
        [ordered]@{ registryBefore = $registryBefore; registryApplied = $registryApplied; probeId = $probe.Id; probeStart = $probe.StartTime.ToUniversalTime().ToString('o'); probeIdentity = $MigrationProbeIdentity; probeFileIdentity = $MigrationFileIdentity; oldWorkers = $oldWorkers; oldTasks = $oldTasks; timerTask = $(if ($timerTask) { $timerTask.TaskName } else { '' }); timerWorker = $timerOutput.process; timerScriptHash = (Get-FileHash -LiteralPath (Join-Path $timerControl 'startup.ps1')).Hash; timerReceiptHash = (Get-FileHash -LiteralPath (Join-Path $timerControl 'startup.json')).Hash } | ConvertTo-Json -Depth 5 | ForEach-Object { $bytes = [Text.Encoding]::UTF8.GetBytes($_); $file = [IO.File]::Open($StatePath, 'CreateNew', 'Write', 'Read'); try { $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() } }
    } elseif ($Phase -eq 'undo-blocker') {
        Open-App
        Restore-Profile $BlockerProfile 'Logitech' 'Transparency|timer|Hypervisor|SEHOP|IPv6|Firewall|Defender'
        $blockerGone = $null; try { $blockerGone = WaitFor { if (-not (Test-Path -LiteralPath $BlockerFolder)) { $true } } 90 'the download folder to be removed' } catch {}
        Check ([bool]$blockerGone) 'the new version undoes the download folder blocker applied by the earlier version and removes the folder it created' ('folderExists=' + (Test-Path -LiteralPath $BlockerFolder))
        Shot 'blocker-undone'
    } elseif ($Phase -eq 'timer-on') {
        $timerState = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RooIndustriesOptimizationSuite.Timer'
        $stateFile = Join-Path $timerState 'session.json'
        $stampBefore = if (Test-Path -LiteralPath $stateFile) { (Get-Item -LiteralPath $stateFile).LastWriteTimeUtc } else { [DateTime]::MinValue }
        $earlierTask = Timer-Task
        $controlRoot = Join-Path (Data-Root) 'operations\windows-timer'
        $startupBefore = Timer-StartupEvidence $controlRoot $earlierTask
        $earlierPins = @(Timer-Pins $earlierTask); $installedHashes = @(Installed-Helper-Hashes)
        Log ('NOTE the sign-in timer registered by the earlier version pins ' + $earlierPins.Count + ' helper file hashes and ' + @($earlierPins | Where-Object { $installedHashes -contains $_ }).Count + ' of them match the installed files')
        Open-App
        Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
        Set-Profile $TimerProfile
        Clear-Picks
        Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
        Apply-Reviewed 'timer on' 'timer' 'Transparency|Hypervisor|SEHOP|IPv6|Firewall|Defender|Logitech'
        Assert-TimerProfileOnly 'new'
        $stateMade = $null; try { $stateMade = WaitFor { if ((Test-Path -LiteralPath $stateFile) -and (Get-Item -LiteralPath $stateFile).LastWriteTimeUtc -gt $stampBefore) { $true } } 90 'the timer state to be written' } catch {}
        Check ([bool]$stateMade) 'the new version starts the timer and creates its state folder outside the data folder' ($timerState + ' written=' + [bool]$stateMade)
        $timerTask = Timer-Task
        $timerOutput = Timer-Ownership $timerTask $controlRoot $stateFile ([DateTime]::MinValue)
        Check ($null -ne $timerOutput.process) 'the timer worker runs from the installed helper' ('pid=' + $timerOutput.process.pid + ' image=' + $timerOutput.process.imagePath + ' session=' + $timerOutput.sessionPath + ' sha256=' + $timerOutput.sessionSha256)
        Check (Test-ShippedTimerAction ([string]$timerTask.Actions[0].Arguments) $controlRoot) 'turning the setting on replaces the earlier task with the installed startup script and removes its generated script' ([string]$timerTask.Actions[0].Arguments)
        [ordered]@{ before=$startupBefore; after=(Timer-StartupEvidence $controlRoot $timerTask); task=$timerOutput.task; process=$timerOutput.process; hostDllSha256=(Get-FileHash -LiteralPath (Join-Path (Split-Path $hostExe -Parent) 'Optimizer.Host.dll')).Hash; hostExeSha256=(Get-FileHash -LiteralPath $hostExe).Hash } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $OutDir 'timer-startup-applied.json') -Encoding UTF8
        Shot 'timer-on'
        $script:PersistentOutputTasks = @($timerOutput.task)
        $script:PersistentOutputProcesses = @($timerOutput.process)
    } elseif ($Phase -eq 'clm-remove') {
        $timerControl = Join-Path (Data-Root) 'operations\windows-timer'
        $timerTask = Timer-Task
        if (-not $timerTask) { throw 'No sign-in timer task from before the upgrade; run migration-timer-on and the upgrade first.' }
        $timerTaskReceipt = Timer-Registration $timerTask $timerControl
        Stop-PriorTimer $timerTask $timerControl (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RooIndustriesOptimizationSuite.Timer\session.json')
        $tasksBefore = @(Get-ScheduledTask | ForEach-Object { $_.TaskPath + $_.TaskName })
        $filesBefore = Timer-Files $timerControl
        Assert-OwnedTaskUnchanged $timerTaskReceipt
        $gameRun, $gameOut, $gameErr, $gameMode = Invoke-ConstrainedGameCleanup
        Check ($gameMode -ceq 'ConstrainedLanguage' -and $gameRun.ExitCode -ne 0 -and $gameErr.Contains('FULL_LANGUAGE_REQUIRED') -and -not $gameOut.Trim()) 'an uninstall in Constrained Language refuses the game session cleanup before its body and exits nonzero, so the uninstaller warns that some game launch settings could not be put back' ('mode=' + $gameMode + ' exit=' + $gameRun.ExitCode + ' :: ' + $gameOut + ' :: ' + $gameErr)
        $clmRun, $clmText, $clmMode = Invoke-ConstrainedSetup 'Remove'
        $tasksAfter = @(Get-ScheduledTask | ForEach-Object { $_.TaskPath + $_.TaskName })
        $removed = @($tasksBefore | Where-Object { $tasksAfter -cnotcontains $_ })
        $added = @($tasksAfter | Where-Object { $tasksBefore -cnotcontains $_ })
        $filesAfter = Timer-Files $timerControl
        Check ($clmMode -ceq 'ConstrainedLanguage' -and $clmRun.ExitCode -eq 0 -and $clmText -match 'ConstrainedLanguage, so setup uses Task Scheduler only' -and $clmText -match ('(?m)Timer startup: removed: timer task ' + [regex]::Escape($timerTaskReceipt.name) + '\s*$')) 'an uninstall setup in Constrained Language removes the sign-in timer task this install owns' ('mode=' + $clmMode + ' exit=' + $clmRun.ExitCode + ' :: ' + $clmText)
        Check ($removed.Count -eq 1 -and $removed[0] -ceq ($timerTaskReceipt.path + $timerTaskReceipt.name) -and $added.Count -eq 0) 'the Constrained Language uninstall removes exactly that task and no other' ('removed=' + ($removed -join ',') + ' added=' + ($added -join ','))
        Check (($filesBefore -join '|') -ceq ($filesAfter -join '|')) 'the Constrained Language uninstall leaves the timer receipt and script as the Full Language uninstall does' ('before=' + ($filesBefore -join ',') + ' after=' + ($filesAfter -join ','))
    } elseif ($Phase -eq 'timer-repair') {
        $shipped = Join-Path $scripts 'Start-RooIndustriesTimer.ps1'
        $aside = Join-Path $OutDir 'Start-RooIndustriesTimer.ps1.aside'
        $shippedHash = (Get-FileHash -LiteralPath $shipped -Algorithm SHA256).Hash
        $controlRoot = Join-Path (Data-Root) 'operations\windows-timer'
        $receiptPath = Join-Path $controlRoot 'startup.json'
        $repair = 'The timer''s sign-in files in the app''s install folder are missing or not protected. Install the app again to repair it.'
        $forbid = 'Transparency|Hypervisor|SEHOP|IPv6|Firewall|Defender|Logitech'
        $appLog = Join-Path (Data-Root) 'logs\app.log'
        if (Timer-Task) { throw 'A sign-in timer task already exists on this PC; refusing to change it.' }
        if (Timer-Workers) { throw 'A timer worker is already running on this PC; refusing to change it.' }
        Open-App
        $undo = @(Undo-Texts)
        foreach ($name in $TimerProfile, $SharedTimerProfile) { if (($undo -ccontains $name) -or (Has-SavedChoices $name)) { throw "A $name profile already exists on this PC; refusing to change it." } }
        $applied = $false; $sharedApplied = $false
        try {
            Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
            Set-Profile $TimerProfile
            Clear-Picks
            Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
            $applied = $true
            $timerOnStarted = [DateTime]::UtcNow
            Apply-Reviewed 'timer on' 'timer' $forbid
            $task = WaitFor { Timer-Task } 90 'the sign-in timer task'
            $worker = Timer-Ownership $task $controlRoot (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RooIndustriesOptimizationSuite.Timer\session.json') $timerOnStarted
            $taskReceipt = $worker.task
            $receiptHash = (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash
            Set-Profile $SharedTimerProfile
            Invoke-Element (ById 'WindowsTweaksPreview'); Start-Sleep 2; Tweaks-Idle | Out-Null
            $sharedApplied = $true
            Apply-Reviewed 'a second profile with sign-in start on' 'timer' $forbid -MayBeEmpty
            Close-App
            Move-Item -LiteralPath $shipped -Destination $aside
            Log ('moved the shipped sign-in script aside: ' + $shipped)
            $logFrom = if (Test-Path -LiteralPath $appLog) { (Get-Item -LiteralPath $appLog).Length } else { 0 }
            Open-App
            $refresh = $null; try { $refresh = WaitFor { $text = Log-Since $appLog $logFrom; if ($text -match '\[timer\] Sign-in start') { $text } } 90 'the startup refresh in the app log' } catch {}
            Check (([string]$refresh).Contains('[timer] Sign-in start: timer startup needs repair: ' + $repair) -and -not ([string]$refresh).Contains('Sign-in start refresh failed')) 'with the shipped script missing, the app log records the startup refresh as needing repair, not as failed' (@(([string]$refresh) -split "`r?`n" | Where-Object { $_ -match 'Sign-in start' }) -join ' | ')
            Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
            $simple = Simple-TimerRow $repair
            Check $simple.ok 'with the shipped script missing, the default simple view reads Needs repair with the repair message, not On' $simple.shown
            Shot 'timer-repair-simple'
            Set-Profile $TimerProfile
            $kept = $true; try { Assert-OwnedTaskUnchanged $taskReceipt } catch { $kept = $false }
            Check ($kept -and (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ceq $receiptHash) 'with the shipped script missing, the startup refresh leaves the sign-in task and its receipt unchanged' ($task.TaskName + ' receipt=' + $receiptHash)
            $read = $null; try { $read = Timer-Row 'Needs repair' $repair } catch { Log ('timer startup row texts: ' + (@(Texts | Where-Object { $_ -like 'Start timer at Windows sign-in*' }) -join ' | ')) }
            Check ($null -ne $read) 'with the shipped script missing, the timer startup row reads Needs repair and says to install the app again' ([string]$read)
            Shot 'timer-repair'
            if (-not $read) { throw 'The timer startup row does not show the repair; refusing to continue.' }
            $undo = @(Undo-Texts)
            $listed = ($undo -ccontains $TimerProfile) -and ($undo -ccontains $SharedTimerProfile)
            Restore-Profile $SharedTimerProfile 'timer' $forbid -MayBeEmpty
            $outcome = (ById 'WindowsTweaksStatus').Current.Name + ' | ' + (ById 'WindowsTweaksDetail').Current.Name
            $undo = @(Undo-Texts)
            $kept = $true; try { Assert-OwnedTaskUnchanged $taskReceipt } catch { $kept = $false }
            Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
            Set-Profile $TimerProfile
            $read = $null; try { $read = Timer-Row 'Needs repair' $repair } catch {}
            Check ($listed -and ($undo -ccontains $TimerProfile) -and -not ($undo -ccontains $SharedTimerProfile) -and $kept -and (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ceq $receiptHash -and $null -ne $read) 'with the script missing and two profiles holding sign-in start on, undoing one leaves the other profile, the task and its receipt, and the row still reads Needs repair' ('listed=' + $listed + ' outcome=' + $outcome + ' undo=' + ($undo -join ' | ') + ' taskKept=' + $kept + ' row=' + $read)
            Shot 'timer-repair-shared-undo'
            if ($undo -ccontains $SharedTimerProfile) { throw 'The second timer profile was not undone; refusing to continue.' }
            Stop-OwnedProcessIdentity $worker.process
            Check (-not (Timer-WorkerLive $worker.process)) 'the timer worker has ended while sign-in start stays on, as after a sign-in with the script missing' ('pid=' + $worker.process.pid + ' creation=' + $worker.process.creationTimeFileTimeUtc)
            Invoke-Element (ById 'WindowsTweaksRefresh'); Start-Sleep 2; Tweaks-Idle | Out-Null
            $simple = Simple-TimerRow $repair
            Set-Profile $TimerProfile
            $read = $null; try { $read = Timer-Row 'Needs repair' $repair } catch {}
            Check ($simple.ok -and $null -ne $read) 'with the timer worker ended and the script missing, both views read Needs repair with the repair message' ('simple=' + $simple.shown + ' advanced=' + $read)
            Shot 'timer-repair-stopped'
            Clear-Picks
            Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
            $logFrom = if (Test-Path -LiteralPath $appLog) { (Get-Item -LiteralPath $appLog).Length } else { 0 }
            Apply-Reviewed 'timer on with the worker ended' 'timer' $forbid
            Log ('the review above lists the changes in the order the apply runs them; app log during the apply: ' + (@((Log-Since $appLog $logFrom) -split "`r?`n" | Where-Object { $_ -match 'timer' }) -join ' | '))
            Check (@($script:Reviewed | Where-Object { $_ -like '* → Needs repair' }).Count -eq 1 -and -not ($script:Reviewed -match 'Re-take ownership')) 'with the timer worker ended and the script missing, the review shows the sign-in start as needing repair, not as re-taking ownership' ($script:Reviewed -join ' | ')
            $outcome = (ById 'WindowsTweaksStatus').Current.Name + ' | ' + (ById 'WindowsTweaksDetail').Current.Name
            $kept = $true; try { Assert-OwnedTaskUnchanged $taskReceipt } catch { $kept = $false }
            $noWorker = $null; try { $noWorker = WaitFor { if (-not (Timer-Workers)) { $true } } 10 'no timer worker' } catch {}
            Check ($outcome -match 'not confirmed' -and $outcome.Contains('Install the app again to repair it.') -and $kept -and (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ceq $receiptHash -and [bool]$noWorker) 'with the timer worker ended and the script missing, turning it on is refused with the install-again message, the task and receipt stay as they were and no timer worker runs' ($outcome + ' taskKept=' + $kept + ' workers=' + @(Timer-Workers).Count)
            Shot 'timer-on-stopped-refused'
            Clear-Picks
            Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Disabled'
            Apply-Reviewed 'timer off' 'timer' $forbid
            $gone = $null; try { $gone = WaitFor { if (-not (Timer-Task) -and -not (Test-Path -LiteralPath $receiptPath)) { $true } } 90 'the sign-in task and receipt to be removed' } catch {}
            Check ([bool]$gone) 'choosing Off with the script missing removes the sign-in task and its receipt' ('task=' + [bool](Timer-Task) + ' receipt=' + (Test-Path -LiteralPath $receiptPath))
            Check ($null -ne (Timer-Row 'Disabled' '')) 'the timer startup row reads Disabled after Off' 'Disabled'
            Clear-Picks
            Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
            Apply-Reviewed 'timer on while it needs repair' 'timer' $forbid
            $outcome = (ById 'WindowsTweaksStatus').Current.Name + ' | ' + (ById 'WindowsTweaksDetail').Current.Name
            $noWorker = $null; try { $noWorker = WaitFor { if (-not (Timer-Workers)) { $true } } 10 'no timer worker' } catch {}
            Check ($outcome -match 'not confirmed' -and $outcome.Contains('Install the app again to repair it.') -and -not (Timer-Task) -and -not (Test-Path -LiteralPath $receiptPath) -and [bool]$noWorker) 'with the script still missing, turning it on again is refused with the install-again message and no task, receipt or timer worker appears' ($outcome + ' task=' + [bool](Timer-Task) + ' receipt=' + (Test-Path -LiteralPath $receiptPath) + ' workers=' + @(Timer-Workers).Count)
            Shot 'timer-on-refused'
            Move-Item -LiteralPath $aside -Destination $shipped
            Check ((Get-FileHash -LiteralPath $shipped -Algorithm SHA256).Hash -ceq $shippedHash) 'the shipped sign-in script is back unchanged' $shippedHash
            Clear-Picks
            Choose-Setting $TimerSetting 'Start timer at Windows sign-in' 'Enabled'
            Apply-Reviewed 'timer on again' 'timer' $forbid
            $task = WaitFor { Timer-Task } 90 'the sign-in timer task'
            Timer-Registration $task $controlRoot | Out-Null
            Check ($null -ne (Timer-Row 'Enabled' '')) 'with the script back, turning it on registers the task again and the row reads Enabled' $task.TaskName
            Shot 'timer-repaired'
        } finally {
            if ((Test-Path -LiteralPath $aside) -and -not (Test-Path -LiteralPath $shipped)) { Move-Item -LiteralPath $aside -Destination $shipped }
            $restored = (Test-Path -LiteralPath $shipped) -and (Get-FileHash -LiteralPath $shipped -Algorithm SHA256).Hash -ceq $shippedHash
            if (-not $restored) { $script:Failures++; Log ('CLEANUP NEEDED: the shipped sign-in script was not restored: ' + $shipped + ' (copy at ' + $aside + ')') }
            if ($applied) {
                $cleared = $null
                $owned = @(if ($sharedApplied) { $SharedTimerProfile }) + $TimerProfile
                try {
                    foreach ($name in $owned) {
                        $held = $true; try { $held = @((Read-MigrationTweakState).profiles | Where-Object id -CEQ $name).Count -gt 0 -or (Has-SavedChoices $name) } catch {}
                        if ($held) {
                            if (-not $script:App -or $script:App.HasExited) { Open-App }
                            Restore-Profile $name 'timer' $forbid -MayBeEmpty
                        }
                    }
                    $cleared = WaitFor { if (-not (Timer-Task) -and -not (Test-Path -LiteralPath $receiptPath) -and -not (Timer-Workers)) { $true } } 90 'the timer profile cleanup'
                } catch { Log ('timer profile cleanup failed: ' + $_.Exception.Message) }
                $stray = @(Timer-Workers)
                foreach ($row in $stray) { try { Stop-OwnedRow $row; Log ('stopped a timer worker left after the cleanup: pid=' + $row.ProcessId) } catch { Log ('CLEANUP NEEDED: timer worker pid=' + $row.ProcessId + ' retained: ' + $_.Exception.Message) } }
                Check ([bool]$cleared) 'the timer profile cleanup leaves no sign-in task, receipt or timer worker' ('task=' + [bool](Timer-Task) + ' receipt=' + (Test-Path -LiteralPath $receiptPath) + ' workers=' + $stray.Count)
                if (-not $cleared) { Log ('CLEANUP NEEDED: restore the ' + ($owned -join ' and ') + ' profiles in Windows tweaks') }
            }
        }
    } else {
        $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        if ($state.timerScriptHash -cnotmatch '\A[0-9A-F]{64}\z' -or $state.timerReceiptHash -cnotmatch '\A[0-9A-F]{64}\z' -or [string]$state.timerWorker.creationTimeFileTimeUtc -notmatch '^[1-9][0-9]*$') { throw 'The earlier timer script/receipt hashes or worker identity are missing; retained.' }
        Copy-Item -LiteralPath $StatePath -Destination (Join-Path $OutDir 'migration-state.json') -Force
        $ownership = Read-MigrationProbeOwnership $state
        $script:MigrationFile = Open-OwnedProbe $ownership.probeFileIdentity
        $script:MigrationProbeIdentity = $ownership.probeIdentity
        $script:MigrationFileIdentity = $ownership.probeFileIdentity
        $probe = Get-Process -Id $state.probeId -ErrorAction SilentlyContinue
        if ($probe) { $script:MigrationProbe = New-OwnedProcess $probe; if ($MigrationProbe.Identity.creationTimeFileTimeUtc -cne $MigrationProbeIdentity.creationTimeFileTimeUtc -or $MigrationProbe.Identity.imagePath -ine $MigrationProbeIdentity.imagePath) { throw 'Migration process identity changed; retained.' } }
        Check ($null -ne $probe -and $probe.StartTime.ToUniversalTime().ToString('o') -eq $state.probeStart) 'the probe from before the upgrade is still running' ('pid=' + $state.probeId)
        $enforced = $null; try { $enforced = WaitFor { if ((Probe-Priority $state.probeId) -eq 'BelowNormal') { $true } } 150 'rule enforced after upgrade' } catch {}
        Check ([bool]$enforced) 'after the upgrade the governor still enforces the earlier rule' ('priority=' + (Probe-Priority $state.probeId))
        $tasks = @(Policy-Tasks)
        Check ($tasks.Count -ge 1) 'the upgraded install has a governor task' ('tasks=' + $tasks.Count + ' before=' + @($state.oldTasks).Count)
        $upgradedRequest = $null
        foreach ($task in $tasks) {
            $xmlText = Task-Xml $task.TaskName $task.TaskPath
            Set-Content -LiteralPath (Join-Path $OutDir ('task-' + $task.TaskName + '.xml')) -Value $xmlText -Encoding UTF8
            $policyRoot = ([string]$task.Description -split ' \| ')[-1]
            $upgradedRequest = Join-Path $policyRoot 'worker-request.json'
            Check-TaskLauncher ('upgraded governor task ' + $task.TaskName) $xmlText $hostExe @('policy-run', $upgradedRequest) (Split-Path $hostExe -Parent)
        }
        $worker = $null; try { $worker = WaitFor { @(Policy-Workers $upgradedRequest | Where-Object { $_.ExecutablePath -ieq $hostExe })[0] } 150 'the upgraded governor worker' } catch {}
        $old = @($state.oldWorkers | ForEach-Object { [string]$_.pid + '|' + [string]$_.created })
        Check ($null -ne $worker -and $old -notcontains ([string]$worker.ProcessId + '|' + $worker.CreationDate.ToUniversalTime().ToString('o'))) 'the governor worker running after the upgrade is the installed new one, not the worker of the earlier version' ($(if ($worker) { 'pid=' + $worker.ProcessId + ' image=' + $worker.ExecutablePath + ' earlier=' + ($old -join ',') } else { 'no governor worker from ' + $hostExe + ' for ' + $upgradedRequest }))
        if ($worker) { Check-Chain 'upgraded governor' $worker ([xml](Task-Xml $tasks[0].TaskName $tasks[0].TaskPath)).Task.Actions.Exec.Arguments }
        $fresh = Start-Process $ProbePath -ArgumentList '-n', '7200', '127.0.0.1' -WindowStyle Hidden -PassThru
        $freshReceipt = New-OwnedProcess $fresh
        try {
            (Get-Process -Id $fresh.Id).PriorityClass = 'Normal'
            $freshStart = Probe-Priority $fresh.Id
            $freshEnforced = $null; try { $freshEnforced = WaitFor { if ((Probe-Priority $fresh.Id) -eq 'BelowNormal') { $true } } 150 'rule applied to a new process after the upgrade' } catch {}
            Check ($freshStart -eq 'Normal' -and [bool]$freshEnforced) 'a process started after the upgrade gets the migrated rule from the new governor (starts Normal, reaches BelowNormal)' ("started at $freshStart, now " + (Probe-Priority $fresh.Id))
        } finally { Stop-OwnedProcess $freshReceipt; $fresh.Dispose() }
        Open-App
        $script:AfterOpened = $true
        Log ('version ' + (Get-Item $Exe).VersionInfo.ProductVersion)
        $undo = @(Undo-Texts)
        Check (Has-Profile $undo) 'the Undo page lists the profile applied by the earlier version' ($undo -join ' | ')
        Shot 'undo'
        . (Join-Path $scripts 'BrandCompatibility.Common.ps1')
        $operations = Join-Path (Data-Root) 'operations'
        $olderBackups = @(@(Join-Path $operations 'ultimate-plan.json') + @(Get-ChildItem -LiteralPath (Join-Path $operations 'download-blockers') -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) | Where-Object { Saved-BeforeProtection $_ })
        Log ('backups saved before the data folder was protected: ' + ($olderBackups -join ','))
        Nav 'Windows tweaks'; Tweaks-Idle | Out-Null
        Set-Profile
        $restore = WaitEnabled 'WindowsTweaksRestore' 60 'Windows tweaks'
        Invoke-Element $restore; Start-Sleep 2; Tweaks-Idle | Out-Null
        Apply-Reviewed 'restore'
        $registryRestored = Transparency
        Check ($registryRestored -eq [string]$state.registryBefore) 'the new version restores the tweak applied by the earlier version' ("before=" + $state.registryBefore + " applied=" + $state.registryApplied + " restored=" + $registryRestored)
        $undo = @(Undo-Texts)
        Check (-not (Has-Profile $undo)) 'the restored profile leaves the Undo page' ($undo -join ' | ')
        $expectAsked = [int]($olderBackups.Count -gt 0)
        Check ($script:OlderAsked -eq $expectAsked -and ($expectAsked -eq 0 -or $script:OlderText -match 'saved by an older version')) 'the app asks once about a backup saved by an older version only when it was saved before the data folder was protected, and the undo went on' ('asked=' + $script:OlderAsked + ' expected=' + $expectAsked + ' text=' + $script:OlderText)
        $timerTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'RooIndustries.Timer.*' })
        Check ($timerTasks.Count -eq 1 -and $timerTasks[0].TaskName -eq $state.timerTask) 'the sign-in timer of the earlier version is still registered after the upgrade' ('now=' + (($timerTasks | ForEach-Object { $_.TaskName + ' ' + $_.State }) -join ',') + ' before=' + $state.timerTask)
        $timerState = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RooIndustriesOptimizationSuite.Timer'
        Log ('download folder blocker receipts after the upgrade: ' + (@(Blocker-Receipts) -join ','))
        Log ('sign-in timer state folder after the upgrade: ' + (Test-Path -LiteralPath $timerState) + ' (' + $timerState + ')')
        if ($timerTasks.Count -ne 1 -or $timerTasks[0].TaskName -cne $state.timerTask) { throw 'The migrated timer task differs; refusing to start it.' }
        $timerControl = Join-Path (Data-Root) 'operations\windows-timer'
        $timerTaskReceipt = Timer-Registration $timerTasks[0] $timerControl
        $setupLog = Join-Path (Split-Path (Split-Path $OutDir -Parent) -Parent) 'upgrade\setup.log'
        $refreshLines = @([IO.File]::ReadAllLines($setupLog) | Where-Object { $_ -match ('Timer startup: refreshed: timer startup ' + [regex]::Escape($state.timerTask) + '\s*$') })
        Check ($refreshLines.Count -ge 1) 'the upgrade setup log confirms that the sign-in timer script was refreshed' ($setupLog + ' :: ' + ($refreshLines -join ' | '))
        if (-not $refreshLines.Count) { throw 'No timer refresh was confirmed by setup; refusing to start it.' }
        $startupPath = Join-Path $install 'backend\scripts\Start-RooIndustriesTimer.ps1'
        $startupHash = (Get-FileHash -LiteralPath $startupPath).Hash
        $startupReceipt = Get-Content -LiteralPath (Join-Path $timerControl 'startup.json') -Raw | ConvertFrom-Json
        $pinned = @($startupReceipt.verify | ForEach-Object { $_.location + '|' + $_.hash }) -join ','
        $installed = @((Join-Path (Split-Path $hostExe -Parent) 'Optimizer.Host.dll'), $hostExe | ForEach-Object { $_ + '|' + (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash }) -join ','
        Check ($pinned -ieq $installed -and $startupReceipt.scriptHash -ceq $startupHash) 'the upgrade replaces the earlier generated script with the installed startup script, and the receipt pins the installed helper files' ('pinned=' + $pinned + ' installed=' + $installed)
        if ($pinned -ine $installed) { throw 'The upgraded startup receipt does not pin this install; refusing to start the task.' }
        $receiptPath = Join-Path $timerControl 'startup.json'
        $receiptBytes = [IO.File]::ReadAllBytes($receiptPath)
        try {
            [IO.File]::WriteAllText($receiptPath, [IO.File]::ReadAllText($receiptPath).Replace([string]$startupReceipt.verify[0].hash, '0' * 64))
            $clmRun, $clmText, $clmMode = Invoke-HandoffInstallerStep $handoff 'migration-after' $OutDir $install { Invoke-ConstrainedSetup 'Resume' } 'setup-clm-resume.log' 'setup-clm-resume.run.json'
            $clmPinned = @((Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json).verify | ForEach-Object { $_.location + '|' + $_.hash }) -join ','
        } finally {
            [IO.File]::WriteAllBytes($receiptPath, $receiptBytes)
        }
        Check ($clmMode -ceq 'ConstrainedLanguage' -and $clmRun.ExitCode -eq 0 -and $clmPinned -ieq $installed -and $clmText -match 'ConstrainedLanguage, so setup uses Task Scheduler only' -and $clmText -match ('(?m)Timer startup: refreshed: timer startup ' + [regex]::Escape($state.timerTask) + '\s*$')) 'an upgrade setup in Constrained Language refreshes a sign-in timer receipt that no longer pins the installed helper files' ('mode=' + $clmMode + ' exit=' + $clmRun.ExitCode + ' pinned=' + $clmPinned + ' :: ' + $clmText)
        if ($clmPinned -ine $installed) { throw 'Constrained Language setup left the sign-in timer receipt stale; refusing to start the task.' }
        $timerTaskReceipt = Timer-Registration (Get-ScheduledTask -TaskName $state.timerTask -TaskPath '\') $timerControl
        [ordered]@{task=$timerTaskReceipt;scriptPath=$startupPath;scriptSha256=$startupHash;pinned=$pinned;oldScriptSha256=$state.timerScriptHash;receiptSha256=(Get-FileHash -LiteralPath (Join-Path $timerControl 'startup.json')).Hash;oldReceiptSha256=$state.timerReceiptHash;setupLog=$setupLog;setupLogSha256=(Get-FileHash -LiteralPath $setupLog).Hash;refreshLines=$refreshLines} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $OutDir 'timer-startup-upgraded.json') -Encoding UTF8
        $timerSession = Join-Path $timerState 'session.json'
        $earlierAlive = Timer-WorkerLive $state.timerWorker
        Check (-not $earlierAlive) 'the earlier timer worker that before ended is still gone after the upgrade' ('pid=' + $state.timerWorker.pid + ' creation=' + $state.timerWorker.creationTimeFileTimeUtc)
        if ($earlierAlive) { throw 'The earlier timer worker is running again; refusing to start the sign-in task.' }
        Assert-OwnedTaskUnchanged $timerTaskReceipt
        $taskStarted = [DateTime]::UtcNow
        Start-ScheduledTask -TaskName $timerTaskReceipt.name -TaskPath $timerTaskReceipt.path
        $timerOutput = WaitFor { Timer-Ownership (Get-ScheduledTask -TaskName $timerTaskReceipt.name -TaskPath $timerTaskReceipt.path) $timerControl $timerSession $taskStarted 'autostart' } 90 'the upgraded sign-in task to acquire the timer through the installed helper'
        Check ($null -ne $timerOutput.process) 'starting the exact upgraded sign-in task launches the installed timer helper with a new native identity' ('pid=' + $timerOutput.process.pid + ' creation=' + $timerOutput.process.creationTimeFileTimeUtc + ' image=' + $timerOutput.process.imagePath + ' sessionSha256=' + $timerOutput.sessionSha256)
        $timerOutput | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $OutDir 'timer-signin-worker.json') -Encoding UTF8
        $timerProcess = Get-Process -Id $timerOutput.process.pid -ErrorAction Stop
        try {
            $heldTimer = New-OwnedProcess $timerProcess
            if ($heldTimer.Identity.creationTimeFileTimeUtc -cne $timerOutput.process.creationTimeFileTimeUtc -or $heldTimer.Identity.imagePath -ine $timerOutput.process.imagePath) { throw 'Timer identity changed before its profile cleanup; retained.' }
            $timerUndoState = Read-MigrationTweakState
            $sharedStartup = @($timerUndoState.profiles | Where-Object id -CNE $TimerProfile | ForEach-Object { $_.controls } | Where-Object { $_.target.address.kind -eq 'timer-startup' -and $_.target.identity -ceq ('timer-startup:' + $timerTaskReceipt.name) })
            Check ($sharedStartup.Count -eq 0) 'no other profile claims the upgraded timer-startup before the timer profile undo' ('otherClaims=' + $sharedStartup.Count)
            if ($sharedStartup.Count -gt 0) { $script:TimerUndo = 'refused'; throw 'The timer-startup is shared with another profile; refusing a restore that cannot stop it.' }
            Restore-Profile $TimerProfile 'timer' 'Transparency|Hypervisor|SEHOP|IPv6|Firewall|Defender|Logitech'
            $script:TimerUndo = 'done'
            $timerReleased = Get-Content -LiteralPath $timerSession -Raw | ConvertFrom-Json
            Check ($timerProcess.WaitForExit(30000) -and $timerReleased.released -and $null -ne $timerReleased.releaseStatus -and $timerReleased.releaseStatus -ge 0 -and $timerReleased.creationTime -ceq $timerOutput.process.creationTimeFileTimeUtc -and $null -eq $timerReleased.error) 'the existing timer profile cleanup stops the exact sign-in worker and confirms its native release' ('pid=' + $timerOutput.process.pid + ' released=' + $timerReleased.released + ' releaseStatus=' + $timerReleased.releaseStatus)
            Check (@(Get-ScheduledTask -TaskName $timerTaskReceipt.name -TaskPath $timerTaskReceipt.path -ErrorAction SilentlyContinue).Count -eq 0) 'the timer profile cleanup removes the exact upgraded sign-in task' $timerTaskReceipt.name
        } finally { $timerProcess.Dispose() }
    }
} catch { $script:Failures++; Log ('FATAL ' + ($_ | Out-String)); try { Shot 'fatal' } catch {} }
finally {
    if ($script:AfterOpened) { try { Remove-AfterChanges } catch { $script:Failures++; Log ('CLEANUP NEEDED: the ' + $RuleName + ' rule may still be saved: ' + $_.Exception.Message) } }
    try { if ($script:App -and -not $script:App.HasExited) { $script:App.CloseMainWindow() | Out-Null; if (-not $script:App.WaitForExit(20000)) { Stop-OwnedProcess $script:AppReceipt } } } catch { Log ('CLEANUP NEEDED: migration app retained: ' + $_.Exception.Message) }
    if ($Phase -eq 'after' -or $script:Failures -gt 0) { Remove-MigrationProbe }
    if ($script:MigrationFile) { $script:MigrationFile.Dispose() }
    if ($Phase -eq 'before' -and $script:Failures -gt 0) { Log ('CLEANUP NEEDED: the earlier version may have left the ' + $Profile + ' profile applied and the ' + $RuleName + ' rule saved; restore the profile and delete the rule in the app') }
    if ($script:Failures -eq 0 -and $Phase -in 'before','timer-on') { [ordered]@{ scenario=('migration-' + $Phase); tasks=$script:PersistentOutputTasks; processes=$script:PersistentOutputProcesses } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $OutDir 'persistent-resources.json') -Encoding UTF8 }
    Log ('RESULT failures=' + $script:Failures)
    'x' | Set-Content (Join-Path $OutDir ('migration-' + $Phase + '.done'))
}
