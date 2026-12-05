param([string]$IsccPath = '')
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $IsccPath) {
    foreach ($candidate in @((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'), (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'))) { if (Test-Path -LiteralPath $candidate) { $IsccPath = $candidate; break } }
}
if (-not $IsccPath) { throw 'Inno Setup 6 was not found.' }
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message }; Write-Output ('PASS ' + $Message) }
$work = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-process-' + [Guid]::NewGuid().ToString('N'))
$protected = Join-Path $env:ProgramFiles ('roo-industries-setup-process-' + [Guid]::NewGuid().ToString('N'))
$letters = @([char[]](82..90) | Where-Object { -not (Test-Path -LiteralPath ([string]$_ + ':\')) } | Select-Object -First 2 | ForEach-Object { [string]$_ + ':' })
$subst = Join-Path ([Environment]::SystemDirectory) 'subst.exe'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'This check needs an administrator PowerShell.' }
if ($letters.Count -lt 2) { throw 'This check needs two free drive letters between R and Z.' }
$helperTemp = Join-Path $env:ProgramData 'RooIndustriesOptimizationSuite\temp'
$helperRoot = Split-Path $helperTemp
if (Test-Path -LiteralPath $helperRoot) { throw 'This check needs a PC without the setup helper temp folder or its parent.' }
$wideName = 'jp ' + [char]0x65E5 + [char]0x672C
try { [void][Text.Encoding]::GetEncoding([Text.Encoding]::Default.CodePage, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback).GetBytes($wideName); throw ('This check needs a Windows language for non-Unicode programs that cannot spell ' + $wideName + '.') } catch [Text.EncoderFallbackException] { }
function Set-Folder([string]$Path, [string]$Sddl) { $acl = New-Object Security.AccessControl.DirectorySecurity; $acl.SetSecurityDescriptorSddlForm($Sddl); [IO.Directory]::CreateDirectory($Path) | Out-Null; Set-Acl -LiteralPath $Path -AclObject $acl }
if (@(Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*', 'RooIndustriesOptimizationSuite.GovernorSetupWatchdog' -ErrorAction SilentlyContinue).Count -gt 0) { throw 'This check needs a PC without existing governor tasks.' }
try {
    [IO.Directory]::CreateDirectory((Join-Path $work 'setup-temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $work 'governor-app')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\scripts\Invoke-GovernorSetup.ps1') -Destination $work
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs') -Destination $work
    & $IsccPath /Q "/DOutputDir=$work" (Join-Path $repoRoot 'tools\release\SetupProcess.Test.iss')
    if ($LASTEXITCODE -ne 0) { throw 'The setup process check did not compile.' }
    $named = Join-Path $protected ('O' + [char]0x2019 + 'Neil caf' + [char]0xe9)
    $copy = Join-Path $named 'app\RooIndustriesSetupCloseFixture.exe'
    [IO.Directory]::CreateDirectory((Split-Path $copy)) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $named 'temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $named 'setup')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $work 'Invoke-GovernorSetup.ps1'), (Join-Path $work 'RooIndustriesProcessStop.cs') -Destination (Join-Path $named 'setup')
    Add-Type -TypeDefinition 'public static class RooIndustriesSetupCloseFixture { public static void Main() { System.Threading.Thread.Sleep(600000); } }' -OutputAssembly $copy -OutputType ConsoleApplication
    $start = [Diagnostics.ProcessStartInfo]::new($copy)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $held = [Diagnostics.Process]::Start($start)
    $savedTemp = $env:TEMP, $env:TMP
    try {
        $env:TEMP = Join-Path $named 'temp'
        $env:TMP = $env:TEMP
        $close = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), ('/closescript="' + (Join-Path $named 'setup\Invoke-GovernorSetup.ps1') + '"'), ('/close="' + $copy + '"')) -PassThru
    } finally { $env:TEMP, $env:TMP = $savedTemp }
    try {
        $close.WaitForExit()
        $closeReport = @(Get-Content -LiteralPath (Join-Path $work 'close-report.txt'))
        Assert ($closeReport -contains 'close=1' -and $held.WaitForExit(15000)) ('Setup closes a windowless copy of the app installed under a typographic apostrophe, with its own temp folder under one too: ' + ($closeReport -join ' '))
    } finally { if (-not $held.HasExited) { $held.Kill(); [void]$held.WaitForExit(15000) } }
    $trust = Join-Path $protected 'trust'
    $adminOnly = 'O:BAG:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    [IO.File]::WriteAllText((Join-Path $work 'probe.ps1'), "Set-Content -LiteralPath (Join-Path `$PSScriptRoot 'ran.txt') 'ran'`r`nexit 5`r`n")
    [IO.Directory]::CreateDirectory((Join-Path $trust 'ok\setup')) | Out-Null
    Set-Folder (Join-Path $trust 'open') ($adminOnly + '(A;OICI;0x1301bf;;;BU)')
    [IO.Directory]::CreateDirectory((Join-Path $trust 'open\setup')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $work 'probe.ps1') -Destination (Join-Path $trust 'open\setup')
    Set-Folder (Join-Path $trust 'loose') $adminOnly
    Copy-Item -LiteralPath (Join-Path $work 'probe.ps1') -Destination (Join-Path $trust 'loose')
    $loose = Get-Acl -LiteralPath (Join-Path $trust 'loose\probe.ps1'); $loose.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Write', 'Allow'))); Set-Acl -LiteralPath (Join-Path $trust 'loose\probe.ps1') -AclObject $loose
    New-Item -ItemType Junction -Path (Join-Path $trust 'linked') -Target (Join-Path $trust 'ok\setup') | Out-Null
    Set-Folder (Join-Path $trust 'rootopen') ($adminOnly + '(A;OICI;0x1200a9;;;BU)(A;;0x40;;;BU)')
    Set-Folder (Join-Path $trust 'rootopen\setup') $adminOnly
    Copy-Item -LiteralPath (Join-Path $work 'probe.ps1') -Destination (Join-Path $trust 'rootopen\setup')
    Set-Folder (Join-Path $trust 'rootok') ($adminOnly + '(A;OICI;0x1200a9;;;BU)(A;OICIIO;0x1301bf;;;AU)(A;;0x4;;;AU)')
    & $subst $letters[0] (Join-Path $trust 'rootopen'); & $subst $letters[1] (Join-Path $trust 'rootok')
    $check = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), ('/trust="' + $trust + '"'), ('/openroot=' + $letters[0]), ('/okroot=' + $letters[1])) -PassThru
    $check.WaitForExit()
    $trustReport = @(Get-Content -LiteralPath (Join-Path $work 'trust-report.txt'))
    function Refusal([string]$Path) { ' Standard users can change ' + $Path + ', so setup did not run its helper from there.' }
    $ok = Join-Path $trust 'ok\setup'
    $made = Get-Acl -LiteralPath $ok
    Assert ($trustReport -contains ('protect ' + $ok + ' 1 ') -and $made.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and $made.AreAccessRulesProtected -and -not @($made.Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -notin 'S-1-5-18', 'S-1-5-32-544' }).Count) ('Setup makes its helper folder administrator- and SYSTEM-only: ' + $made.Sddl)
    Assert ($trustReport -contains ('run ' + $ok + '\probe.ps1 in ' + $ok + ' ran=1 exit=5')) 'Setup runs a helper from that folder and passes its exit code through'
    Assert ($trustReport -contains ('protect ' + (Join-Path $trust 'open\setup') + ' 0' + (Refusal (Join-Path $trust 'open'))) -and $trustReport -contains ('run ' + (Join-Path $trust 'open\setup\probe.ps1') + ' in ' + (Join-Path $trust 'open\setup') + ' refused' + (Refusal (Join-Path $trust 'open\setup'))) -and -not (Test-Path -LiteralPath (Join-Path $trust 'open\setup\ran.txt'))) 'Setup refuses a helper folder whose install folder standard users can change, and never runs the helper'
    Assert ($trustReport -contains ('run ' + (Join-Path $trust 'loose\probe.ps1') + ' in ' + (Join-Path $trust 'loose') + ' refused' + (Refusal (Join-Path $trust 'loose\probe.ps1'))) -and -not (Test-Path -LiteralPath (Join-Path $trust 'loose\ran.txt'))) 'Setup refuses a helper file standard users can change in an administrator-only folder'
    Assert ($trustReport -contains ('protect ' + (Join-Path $trust 'linked') + ' 0' + (Refusal (Join-Path $trust 'linked'))) -and $trustReport -contains ('run ' + (Join-Path $trust 'linked\probe.ps1') + ' in ' + (Join-Path $trust 'linked') + ' refused' + (Refusal (Join-Path $trust 'linked')))) 'Setup refuses a helper folder that is a link'
    Assert ($trustReport -contains ('protect ' + $letters[0] + '\setup 0' + (Refusal ($letters[0] + '\'))) -and $trustReport -contains ('run ' + $letters[0] + '\setup\probe.ps1 in ' + $letters[0] + '\setup refused' + (Refusal ($letters[0] + '\'))) -and -not (Test-Path -LiteralPath (Join-Path $trust 'rootopen\setup\ran.txt'))) 'Setup refuses a drive whose root lets standard users delete or rename what it holds'
    Assert ($trustReport -contains ('protect ' + $letters[1] + '\setup 1 ') -and $trustReport -contains ('run ' + $letters[1] + '\setup\probe.ps1 in ' + $letters[1] + '\setup ran=1 exit=5')) 'Setup accepts a drive whose root lets standard users only add folders, as the Windows drive does'
    $wide = Join-Path $protected ($wideName + '\setup')
    Set-Folder $wide $adminOnly
    [IO.File]::WriteAllText((Join-Path $wide 'temp-probe.ps1'), "`$ErrorActionPreference = 'Stop'`r`nAdd-Type -TypeDefinition 'public static class RooIndustriesTempProbe { public static int Code() { return 6; } }'`r`n[IO.File]::WriteAllText((Join-Path `$PSScriptRoot 'temp.txt'), `$env:TEMP + '|' + (Get-Acl -LiteralPath `$env:TEMP).Sddl)`r`nexit [RooIndustriesTempProbe]::Code()`r`n")
    function Invoke-Mode([string]$Mode, [string]$Report) { $run = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), $Mode) -PassThru; $run.WaitForExit(); @(Get-Content -LiteralPath (Join-Path $work $Report)) }
    function Invoke-Wide { if (Test-Path -LiteralPath (Join-Path $wide 'temp.txt')) { [IO.File]::Delete((Join-Path $wide 'temp.txt')) }; Invoke-Mode ('/wide="' + $wide + '"') 'wide-report.txt' }
    $wideReport = Invoke-Wide
    $seen = @(if (Test-Path -LiteralPath (Join-Path $wide 'temp.txt')) { [IO.File]::ReadAllText((Join-Path $wide 'temp.txt')).Split('|') } else { '', '' })
    $used = New-Object Security.AccessControl.DirectorySecurity
    if ($seen[1]) { $used.SetSecurityDescriptorSddlForm($seen[1]) }
    Assert ($wideReport -contains 'wide ran=1 exit=6' -and $seen[0] -ceq $helperTemp -and $used.AreAccessRulesProtected -and $used.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544' -and -not @($used.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' }).Count -and (Test-Path -LiteralPath $helperTemp)) ('A helper whose setup folder Windows cannot pass to it compiles code in the administrator- and SYSTEM-only ProgramData temp folder, which setup keeps: ' + ($wideReport -join ' ') + ' ' + ($seen -join ' '))
    $cleanupReport = Invoke-Mode '/cleanup=1' 'cleanup-report.txt'
    Assert ($cleanupReport -contains 'cleanup temp=0 parent=0') ('Uninstall removes the empty helper temp folder and parent that setup made: ' + ($cleanupReport -join ' '))
    Set-Folder $helperTemp ($adminOnly + '(A;OICI;0x1301bf;;;BU)')
    $squatted = (Get-Acl -LiteralPath $helperTemp).Sddl
    $wideReport = Invoke-Wide
    Assert ($wideReport -contains ('wide refused Another account created or can change ' + $helperTemp + ', so setup did not use it for its helpers'' temporary files. Delete that folder, then try again.') -and -not (Test-Path -LiteralPath (Join-Path $wide 'temp.txt'))) ('Setup refuses a helper temp folder standard users can change, and never runs the helper: ' + ($wideReport -join ' '))
    $keptFolder = Join-Path $work 'kept-setup'
    [IO.Directory]::CreateDirectory($keptFolder) | Out-Null
    $keptReport = Invoke-Mode ('/kept="' + $keptFolder + '" /LOG="' + $work + '\kept.log"') 'kept-report.txt'
    $keptLog = [IO.File]::ReadAllText((Join-Path $work 'kept.log'))
    Assert ($keptReport -contains 'kept=1' -and $keptLog.Contains('Kept ' + $keptFolder + ' because the governor setup watchdog check did not run: Another account created or can change ' + $helperTemp + ', so setup did not use it for its helpers'' temporary files. Delete that folder, then try again.') -and -not $keptLog.Contains('recovery still runs')) ('With that folder refused, setup keeps its own folder and logs that the watchdog check did not run and why: ' + ($keptReport -join ' ') + ' ' + (@($keptLog -split "`r?`n" | Where-Object { $_ -match 'Kept ' }) -join ' / '))
    $cleanupReport = Invoke-Mode '/cleanup=1' 'cleanup-report.txt'
    Assert ($cleanupReport -contains 'cleanup temp=1 parent=1' -and (Get-Acl -LiteralPath $helperTemp).Sddl -ceq $squatted -and -not @(Get-ChildItem -LiteralPath $helperTemp -Force).Count) ('Setup and uninstall leave that folder as they found it: ' + ($cleanupReport -join ' '))
    Remove-Item -LiteralPath $helperTemp -Recurse -Force
    Set-Folder $helperTemp ($adminOnly + '(A;OICI;0x1200a9;;;BU)')
    $kept = (Get-Acl -LiteralPath $helperTemp).Sddl, (Get-Acl -LiteralPath $helperRoot).Sddl
    $wideReport = Invoke-Wide
    $seen = @(if (Test-Path -LiteralPath (Join-Path $wide 'temp.txt')) { [IO.File]::ReadAllText((Join-Path $wide 'temp.txt')).Split('|') } else { '', '' })
    $empty = (Test-Path -LiteralPath $helperTemp) -and -not @(Get-ChildItem -LiteralPath $helperTemp -Force).Count
    $cleanupReport = Invoke-Mode '/cleanup=1' 'cleanup-report.txt'
    Assert ($wideReport -contains 'wide ran=1 exit=6' -and $seen[0] -ceq $helperTemp -and $empty -and $cleanupReport -contains 'cleanup temp=1 parent=1' -and (Get-Acl -LiteralPath $helperTemp).Sddl -ceq $kept[0] -and (Get-Acl -LiteralPath $helperRoot).Sddl -ceq $kept[1]) ('An empty helper temp folder and parent that setup did not make are used as they are and survive setup and uninstall: ' + ($wideReport -join ' ') + ' ' + ($cleanupReport -join ' ') + ' ' + ($seen -join ' '))
    $process = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"')) -PassThru
    $process.WaitForExit()
    Assert ($process.ExitCode -eq 1) 'The check setup exits without installing anything'
    $report = @(Get-Content -LiteralPath (Join-Path $work 'report.txt'))
    $windows = [Environment]::GetFolderPath('Windows')
    $system = [Environment]::SystemDirectory
    $env = @{}
    foreach ($line in (Get-Content -LiteralPath (Join-Path $work 'env.txt'))) { $index = $line.IndexOf('='); if ($index -gt 0) { $env[$line.Substring(0, $index)] = $line.Substring($index + 1) } }
    Assert ($report -contains 'A ran=1 exit=7' -or @($report | Where-Object { $_ -like 'A ran=1 exit=7 ms=*' }).Count -eq 1) 'A bounded run reports the exit code of a script that finishes'
    Assert ($env['SystemRoot'] -ceq $windows -and $env['windir'] -ceq $windows) 'The script sees the real Windows folder, not the marker'
    Assert ($env['PATH'] -ceq ($system + ';' + $windows + ';' + $system + '\Wbem;' + $system + '\WindowsPowerShell\v1.0')) 'The script sees only the system folders on PATH'
    Assert ($env['TEMP'] -ceq $helperTemp -and $env['TMP'] -ceq $env['TEMP']) 'The script sees the administrator-only ProgramData temp folder as its temp folder, not the folder setup passed'
    Assert ($env['ComSpec'] -ceq (Join-Path $system 'cmd.exe') -and $env['SystemDrive'] -ceq [IO.Path]::GetPathRoot($windows).TrimEnd('\')) 'The script sees the real command interpreter and system drive'
    Assert (-not $env.ContainsKey('DOTNET_gcServer') -and -not $env.ContainsKey('COMPlus_gcServer')) 'The script does not see inherited runtime tuning names'
    Assert (@($env.Values | Where-Object { $_ -like ($work + '\marker*') }).Count -eq 0) 'No marker value reaches the script'
    $names = @([IO.File]::ReadAllText((Join-Path $work 'block.txt')).Split([char]0) | Where-Object { $_ } | ForEach-Object { $_.Split('=')[0] })
    $sorted = [string[]]$names.Clone()
    [Array]::Sort($sorted, [StringComparer]::OrdinalIgnoreCase)
    Assert (($names -join '|') -ceq ($sorted -join '|')) 'The native environment block is sorted by name'
    Assert ((Get-Content -LiteralPath (Join-Path $work 'bits.txt') -Raw).Trim() -eq '64') 'The bounded helper uses native 64-bit PowerShell'
    $profile = [Environment]::GetFolderPath('UserProfile')
    $drive = [IO.Path]::GetPathRoot($profile).TrimEnd('\')
    Assert ($env['USERPROFILE'] -ceq $profile -and $env['HOMEDRIVE'] -ceq $drive -and $env['HOMEPATH'] -ceq $profile.Substring($drive.Length)) 'The helper receives the token profile and home path'
    Assert ($env['USERDOMAIN'] -ceq [Environment]::UserDomainName -and $env['DriverData'] -ceq (Join-Path $system 'Drivers\DriverData') -and $env['PUBLIC'] -ceq [Environment]::ExpandEnvironmentVariables((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList').Public)) 'The helper receives the real domain and system folders'
    $machine = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    foreach ($name in @('NUMBER_OF_PROCESSORS','PROCESSOR_ARCHITECTURE','PROCESSOR_IDENTIFIER','PROCESSOR_LEVEL','PROCESSOR_REVISION')) { Assert ($env[$name] -and $env[$name] -ceq $machine.$name) ('The helper receives the machine value for ' + $name) }
    $timed = @($report | Where-Object { $_ -match '^B ran=0 exit=258 ms=(\d+)$' })
    Assert ($timed.Count -eq 1 -and [int]([regex]::Match($timed[0], '\d+$').Value) -lt 8000) 'A hung script is stopped at the limit with the timed out code'
    Assert ($report -contains 'B finished=0' -and (Test-Path -LiteralPath (Join-Path $work 'started.txt')) -and -not (Test-Path -LiteralPath (Join-Path $work 'finished.txt'))) 'The hung script was running and never finished'
    $childFile = Join-Path $work 'child.txt'
    Assert ((Test-Path -LiteralPath $childFile) -and -not (Get-Process -Id ([int](Get-Content -LiteralPath $childFile -Raw)) -ErrorAction SilentlyContinue)) 'A program the hung script started is stopped with it'
    Assert ($report -contains 'C ran=0 exit=1') 'A missing program reports failure'
    $pinnedNames = @('DOTNET_EnableDiagnostics', 'COMPlus_EnableDiagnostics', 'DOTNET_EnableDiagnostics_IPC', 'COMPlus_EnableDiagnostics_IPC', 'DOTNET_EnableDiagnostics_Debugger', 'COMPlus_EnableDiagnostics_Debugger', 'DOTNET_EnableDiagnostics_Profiler', 'COMPlus_EnableDiagnostics_Profiler')
    Assert (@($pinnedNames | Where-Object { $env[$_] -cne '0' }).Count -eq 0) 'Every bounded helper receives all eight diagnostics switches at 0'
    $left = @($report | Where-Object { $_ -like 'E *' } | ForEach-Object { $_.Substring(2) })
    Assert ((($left | Sort-Object) -join ',') -ceq ((@($pinnedNames | ForEach-Object { $_ + '=0' }) | Sort-Object) -join ',')) 'Setup clears every variable that starts with DOTNET_, COMPlus_, CORECLR_, COR_ or COREHOST_, whatever its name, and leaves only the pinned diagnostics switches at 0'
    Assert ($report -contains 'F unrelated=kept') 'Setup leaves an unrelated variable alone'
    Assert ($report -contains 'G ran=1 exit=0' -and (Get-Content -LiteralPath (Join-Path $work 'governor.log') -Raw) -match 'Suspended 0 governor tasks') 'The real governor setup script completes under the installer environment'
    Assert (-not (Test-Path -LiteralPath (Join-Path $work 'scratch'))) 'No file or folder appeared at a path named by a cleared variable'
    $plain = @($report | Where-Object { $_ -match '^D ran=1 exit=0 ms=(\d+)$' })
    Assert ($plain.Count -eq 1 -and [int]([regex]::Match($plain[0], '\d+$').Value) -ge 11000) 'Setup''s plain wait on the same kind of script has no limit'
} finally {
    foreach ($letter in $letters) { if (Test-Path -LiteralPath ($letter + '\')) { & $subst $letter /D } }
    if (Test-Path -LiteralPath (Join-Path $protected 'trust\linked')) { [IO.Directory]::Delete((Join-Path $protected 'trust\linked')) }
    foreach ($folder in @($work, $protected)) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
    if (Test-Path -LiteralPath $helperTemp) { Remove-Item -LiteralPath $helperTemp -Recurse -Force }
    if ((Test-Path -LiteralPath $helperRoot) -and -not @(Get-ChildItem -LiteralPath $helperRoot -Force).Count) { Remove-Item -LiteralPath $helperRoot -Force }
}
Assert (-not (Test-Path -LiteralPath $work) -and -not (Test-Path -LiteralPath $protected) -and -not (Test-Path -LiteralPath $helperRoot) -and -not @($letters | Where-Object { Test-Path -LiteralPath ($_ + '\') }).Count) 'The setup process check removes its folders and drive letters'
