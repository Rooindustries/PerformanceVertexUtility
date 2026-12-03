param([string]$IsccPath = '')
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $IsccPath) {
    foreach ($candidate in @((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'), (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'))) { if (Test-Path -LiteralPath $candidate) { $IsccPath = $candidate; break } }
}
if (-not $IsccPath) { throw 'Inno Setup 6 was not found.' }
$failed = [Collections.Generic.List[string]]::new()
function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Output ('PASS ' + $Message); return }
    $failed.Add($Message)
    Write-Output ('FAIL ' + $Message)
}
$work = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-process-' + [Guid]::NewGuid().ToString('N'))
if (@(Get-ScheduledTask -TaskName '*OptimizationSuite.ProcessRules.*', 'RooIndustriesOptimizationSuite.GovernorSetupWatchdog' -ErrorAction SilentlyContinue).Count -gt 0) { throw 'This check needs a PC without existing governor tasks.' }
try {
    [IO.Directory]::CreateDirectory((Join-Path $work 'setup-temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $work 'governor-app')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\scripts\Invoke-GovernorSetup.ps1') -Destination $work
    $stopFolder = Join-Path $work 'stop'
    [IO.Directory]::CreateDirectory($stopFolder) | Out-Null
    $stopFiles = @('backend\scripts\BrandCompatibility.Common.ps1')
    $stopFiles += 'backend\native\ProcessOutput\RooIndustriesProcessStop.cs'
    foreach ($stopFile in $stopFiles) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $stopFile) -Destination $stopFolder
    }
    $standIn = Join-Path $work 'stand-in.exe'
    $spawner = Join-Path $repoRoot 'tools\validation\ProcessOutput\RooIndustriesStandInSpawner.cs'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $standIn -Path $spawner
    & $IsccPath /Q "/DOutputDir=$work" (Join-Path $repoRoot 'tools\release\SetupProcess.Test.iss')
    if ($LASTEXITCODE -ne 0) { throw 'The setup process check did not compile.' }
    $checkArguments = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'))
    $checkArguments += '/LOG="' + $work + '\setup.log"'
    Add-Type -Path (Join-Path $repoRoot 'tools\validation\ProcessOutput\RooIndustriesProcessFixture.cs')
    $debug = [RooIndustriesProcessFixture]::SetDebug($false)
    try {
        $process = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList $checkArguments -PassThru
    } finally { [RooIndustriesProcessFixture]::RestoreDebug($debug) }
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
    Assert ($env['TEMP'] -ceq (Join-Path $work 'setup-temp') -and $env['TMP'] -ceq $env['TEMP']) 'The script sees the setup folder as its temp folder'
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
    $stoppedAfter = if ($timed.Count -eq 1) { [int]([regex]::Match($timed[0], '\d+$').Value) } else { -1 }
    $message = 'A hung script is stopped at the limit with the timed out code (' + $stoppedAfter + ' ms)'
    Assert ($stoppedAfter -ge 0 -and $stoppedAfter -lt 8000) $message
    Assert ($report -contains 'B finished=0' -and (Test-Path -LiteralPath (Join-Path $work 'started.txt')) -and -not (Test-Path -LiteralPath (Join-Path $work 'finished.txt'))) 'The hung script was running and never finished'
    $childFile = Join-Path $work 'child.txt'
    Assert ((Test-Path -LiteralPath $childFile) -and -not (Get-Process -Id ([int](Get-Content -LiteralPath $childFile -Raw)) -ErrorAction SilentlyContinue)) 'A program the hung script started is stopped with it'
    Assert ($report -contains 'C ran=0 exit=1') 'A missing program reports failure'
    $setupLog = Get-Content -LiteralPath (Join-Path $work 'setup.log') -Raw
    $named = $setupLog -match 'stand-in\.exe did not close\.'
    $message = 'A program setup cannot stop under a hung script is named in the setup log'
    Assert ($report -contains 'H ran=0 exit=258' -and $named) $message
    $pinnedNames = @('DOTNET_EnableDiagnostics', 'COMPlus_EnableDiagnostics', 'DOTNET_EnableDiagnostics_IPC', 'COMPlus_EnableDiagnostics_IPC', 'DOTNET_EnableDiagnostics_Debugger', 'COMPlus_EnableDiagnostics_Debugger', 'DOTNET_EnableDiagnostics_Profiler', 'COMPlus_EnableDiagnostics_Profiler')
    Assert (@($pinnedNames | Where-Object { $env[$_] -cne '0' }).Count -eq 0) 'Every bounded helper receives all eight diagnostics switches at 0'
    $left = @($report | Where-Object { $_ -like 'E *' } | ForEach-Object { $_.Substring(2) })
    Assert ((($left | Sort-Object) -join ',') -ceq ((@($pinnedNames | ForEach-Object { $_ + '=0' }) | Sort-Object) -join ',')) 'Setup clears every variable that starts with DOTNET_, COMPlus_, CORECLR_, COR_ or COREHOST_, whatever its name, and leaves only the pinned diagnostics switches at 0'
    Assert ($report -contains 'F unrelated=kept') 'Setup leaves an unrelated variable alone'
    $governorLog = Get-Content -LiteralPath (Join-Path $work 'governor.log') -Raw -ErrorAction SilentlyContinue
    $suspended = $governorLog -match 'Suspended 0 governor tasks'
    Assert ($report -contains 'G ran=1 exit=0' -and $suspended) 'The real governor setup script completes under the installer environment'
    Assert (-not (Test-Path -LiteralPath (Join-Path $work 'scratch'))) 'No file or folder appeared at a path named by a cleared variable'
    $plain = @($report | Where-Object { $_ -match '^D ran=1 exit=0 ms=(\d+)$' })
    Assert ($plain.Count -eq 1 -and [int]([regex]::Match($plain[0], '\d+$').Value) -ge 11000) 'Setup''s plain wait on the same kind of script has no limit'
} finally {
    $deadline = [DateTime]::UtcNow.AddSeconds(40)
    $running = { @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -ieq $standIn }).Count }
    while ((& $running) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
Assert (-not (Test-Path -LiteralPath $work)) 'The setup process check removes its folder'
if ($failed.Count) { throw ('Failed: ' + ($failed -join '; ')) }
