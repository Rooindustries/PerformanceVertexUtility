param([string]$IsccPath = '')
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $IsccPath) {
    foreach ($candidate in @((Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'), (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'))) { if (Test-Path -LiteralPath $candidate) { $IsccPath = $candidate; break } }
}
if (-not $IsccPath) { throw 'Inno Setup 6 was not found.' }
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message }; Write-Output ('PASS ' + $Message) }
$closeFailures = [Collections.Generic.List[string]]::new()
function Check([bool]$Condition, [string]$Message) { if ($Condition) { Write-Output ('PASS ' + $Message) } else { Write-Output ('FAIL ' + $Message); $closeFailures.Add($Message) } }
& (Join-Path $repoRoot 'tools\validation\Shared\Initialize-SetupModuleCache.ps1') -IsccPath $IsccPath
$cacheFile = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\Windows\PowerShell\ModuleAnalysisCache'
function Get-CacheSize { $file = Get-Item -LiteralPath $cacheFile -Force -ErrorAction SilentlyContinue; if ($file) { $file.Length } else { 0 } }
$work = Join-Path ([IO.Path]::GetTempPath()) ('roo-industries-setup-process-' + [Guid]::NewGuid().ToString('N'))
$folderRoot = Join-Path ($env:SystemDrive + '\') ('roo-industries-app-folder-' + [Guid]::NewGuid().ToString('N'))
$deepLevels = 400
try { $governorTasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like '*OptimizationSuite.ProcessRules.*' -or $_.TaskName -eq 'RooIndustriesOptimizationSuite.GovernorSetupWatchdog' }) } catch { throw ('This check could not list the scheduled tasks, so it cannot rule out existing governor tasks: ' + $_.Exception.Message) }
if ($governorTasks.Count -gt 0) { throw 'This check needs a PC without existing governor tasks.' }
try {
    [IO.Directory]::CreateDirectory((Join-Path $work 'setup-temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $work 'governor-app')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $repoRoot 'backend\scripts\Invoke-GovernorSetup.ps1') -Destination $work
    & $IsccPath /Q "/DOutputDir=$work" (Join-Path $repoRoot 'tools\release\SetupProcess.Test.iss')
    if ($LASTEXITCODE -ne 0) { throw 'The setup process check did not compile.' }
    $named = Join-Path $work ('O' + [char]0x2019 + 'Neil caf' + [char]0xe9)
    $exe = 'RooIndustriesSetupCloseFixture.exe'
    $copy = Join-Path $named ('app\' + $exe)
    $twin = Join-Path $work ('O' + [char]0x2019 + 'Neil cafe' + [char]0x301 + '\app\' + $exe)
    $linked = Join-Path $work ('linked\' + $exe)
    foreach ($folder in (Split-Path $copy), (Split-Path $twin), (Split-Path $linked), (Join-Path $named 'temp')) { [IO.Directory]::CreateDirectory($folder) | Out-Null }
    Add-Type -TypeDefinition 'public static class RooIndustriesSetupCloseFixture { public static void Main(string[] args) { if (args.Length > 0) System.Windows.Forms.Application.Run(new System.Windows.Forms.Form()); else System.Threading.Thread.Sleep(600000); } }' -ReferencedAssemblies System.Windows.Forms -OutputAssembly $copy -OutputType WindowsApplication
    Copy-Item -LiteralPath $copy -Destination $twin
    & fsutil.exe hardlink create $linked $copy | Out-Null
    if (-not ('RooIndustriesProcessFixture' -as [type])) { Add-Type -Path (Join-Path $repoRoot 'tools\validation\ProcessOutput\RooIndustriesProcessFixture.cs') }
    $drive = @([char[]]'RSTUVWXYZ' | Where-Object { -not (Test-Path -LiteralPath ($_ + ':\')) })[0]
    $debug = [RooIndustriesProcessFixture]::SetDebug($false)
    & subst.exe ($drive + ':') (Split-Path $copy) | Out-Null
    try {
        Assert ((Test-Path -LiteralPath $linked) -and (Test-Path -LiteralPath ($drive + ':\' + $exe)) -and [string]::CompareOrdinal($twin, $copy) -ne 0 -and [string]::Compare($twin, $copy, [StringComparison]::InvariantCulture) -eq 0) 'The close fixtures exist, and the separate copy differs from the installed path only in how one letter is encoded'
        $cases = @(
            @(1, 'a windowless copy of the app installed under a typographic apostrophe, with its own temp folder under one too', $copy, '', 0),
            @(1, 'a windowless copy started through its path in other letter case', $copy.ToUpperInvariant(), '', 0),
            @(1, 'a windowless copy started through a hard link to the installed file', $linked, '', 0),
            @(1, 'a windowless copy started through a substituted drive', ($drive + ':\' + $exe), '', 0),
            @(1, 'a windowless copy that grants only the rights setup asks for', $copy, '', 0x101001),
            @(0, 'a separate copy whose path compares equal to the installed one only linguistically', $twin, '', 0),
            @(0, 'a copy with a visible window', $copy, 'window', 0),
            @(0, 'a windowless copy that does not grant the right to stop it', $copy, '', 0x101000),
            @(0, 'nothing when the copy ended before setup opened it', $copy, '', 0, 'ended'),
            @(1, 'a windowless copy that ends only after setup has started waiting for it', $copy, '', 0, 'held')
        )
        foreach ($case in $cases) {
            $start = [Diagnostics.ProcessStartInfo]::new($case[2], $case[3])
            $start.UseShellExecute = $false
            $held = [Diagnostics.Process]::Start($start)
            $image = [RooIndustriesProcessFixture]::ImageName($held.Id)
            try {
                $deadline = [DateTime]::UtcNow.AddSeconds(30)
                while ($case[3] -and $held.MainWindowHandle -eq 0 -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50; $held.Refresh() }
                if ($case[4]) { [RooIndustriesProcessFixture]::Allow($held.Handle, $case[4]) }
                if ($case[5] -eq 'ended') { $held.Kill(); [void]$held.WaitForExit(15000) }
                if ($case[5] -eq 'held') { [RooIndustriesProcessFixture]::Attach($held.Id) }
                Remove-Item -LiteralPath (Join-Path $work 'close-report.txt') -ErrorAction SilentlyContinue
                $savedTemp = $env:TEMP, $env:TMP
                try {
                    $env:TEMP = Join-Path $named 'temp'
                    $env:TMP = $env:TEMP
                    $close = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), ('/close="' + $copy + '"')) -PassThru
                } finally { $env:TEMP, $env:TMP = $savedTemp }
                if ($case[5] -eq 'held') {
                    $exitHeld = [RooIndustriesProcessFixture]::HoldExit($held.Id, 15000)
                    $seen = 'debug events ' + [RooIndustriesProcessFixture]::Events + ', exit held ' + $exitHeld + ', setup ended ' + $close.HasExited + ', copy signaled ' + $held.WaitForExit(0)
                    $waiting = $exitHeld -and -not $close.HasExited
                    Start-Sleep -Seconds 2
                    $seen += '; 2 s later setup ended ' + $close.HasExited + ', copy signaled ' + $held.WaitForExit(0)
                    $waiting = $waiting -and -not $close.HasExited -and -not $held.WaitForExit(0)
                    [RooIndustriesProcessFixture]::ReleaseExit($held.Id)
                    Check $waiting ('Setup is still waiting while the copy it stopped has not yet ended: ' + $seen)
                }
                $close.WaitForExit()
                $closeReport = @(Get-Content -LiteralPath (Join-Path $work 'close-report.txt'))
                $ended = $held.WaitForExit($(if ($case[0]) { 15000 } else { 1000 }))
                Check ($closeReport -contains ('close=' + $case[0]) -and $close.ExitCode -eq 1 -and $ended -eq ([bool]$case[0] -or $case[5] -eq 'ended')) ('Setup ' + $(if ($case[0]) { 'closes ' } else { 'leaves running ' }) + $case[1] + ': ' + ($closeReport -join ' ') + '; Windows reports the started copy as ' + $image)
            } finally { if ($case[5] -eq 'held') { [RooIndustriesProcessFixture]::Detach($held.Id) }; if (-not $held.HasExited) { $held.Kill(); [void]$held.WaitForExit(15000) } }
        }
    } finally {
        [RooIndustriesProcessFixture]::RestoreDebug($debug)
        & subst.exe ($drive + ':') /d | Out-Null
    }
    [IO.Directory]::CreateDirectory($folderRoot) | Out-Null
    icacls.exe $folderRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    $limited = $LASTEXITCODE
    icacls.exe $folderRoot /setowner '*S-1-5-32-544' | Out-Null
    Assert ($limited -eq 0 -and $LASTEXITCODE -eq 0) 'The app folder fixtures sit in a folder only administrators can change'
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $missing = @([char[]]'RSTUVWXYZ' | Where-Object { -not (Test-Path -LiteralPath ($_ + ':\')) })[0]
    if (-not ('RooIndustriesDeepFolder' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class RooIndustriesDeepFolder {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateDirectoryW(string path, IntPtr security);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool RemoveDirectoryW(string path);
    public static void Make(string root, int levels) {
        var path = @"\\?\" + root;
        for (var level = 0; level < levels; level++) { path += @"\d"; if (!CreateDirectoryW(path, IntPtr.Zero)) throw new Win32Exception(); }
    }
    public static void Clear(string root, int levels) {
        for (var level = levels; level > 0; level--) {
            var path = @"\\?\" + root + new System.Text.StringBuilder().Insert(0, @"\d", level);
            if (RemoveDirectoryW(path)) continue;
            var code = Marshal.GetLastWin32Error();
            if (code != 2 && code != 3) throw new Win32Exception(code);
        }
    }
}
'@
    }
    foreach ($kind in 'passes', 'link', 'hard link', 'owner', 'writer on the folder', 'writer on an entry', 'writer on an ancestor', 'drive', 'listing error', 'deep folder') {
        $caseRoot = Join-Path $folderRoot ($kind -replace ' ', '-')
        $app = Join-Path $caseRoot 'app'
        $entry = Join-Path $app 'keep.txt'
        [IO.Directory]::CreateDirectory($(if ($kind -eq 'link') { Join-Path $caseRoot 'target' } else { $app })) | Out-Null
        [IO.File]::WriteAllText($(if ($kind -eq 'link') { Join-Path $caseRoot 'target\keep.txt' } else { $entry }), 'canary')
        $expected = switch ($kind) {
            'passes' { '' }
            'link' { cmd.exe /d /c ('mklink /J "' + $app + '" "' + (Join-Path $caseRoot 'target') + '"') | Out-Null; $app + ' is a link' }
            'hard link' { & fsutil.exe hardlink create (Join-Path $caseRoot 'other.txt') $entry | Out-Null; $entry + ' has another hard link' }
            'owner' { icacls.exe $app /setowner ('*' + $me) | Out-Null; $app + ' is owned by ' + $me }
            'writer on the folder' { icacls.exe $app /grant '*S-1-5-32-545:(M)' | Out-Null; 'S-1-5-32-545 can change ' + $app }
            'writer on an entry' { icacls.exe $entry /grant '*S-1-5-32-545:(M)' | Out-Null; 'S-1-5-32-545 can change ' + $entry }
            'writer on an ancestor' { icacls.exe $caseRoot /grant '*S-1-5-32-545:(D)' | Out-Null; 'S-1-5-32-545 can change ' + $caseRoot }
            'drive' { $app = $missing + ':\' + (Split-Path $folderRoot -Leaf) + '\app'; $app + ' is not on a local fixed drive' }
            'listing error' { $app + ' could not be listed' }
            'deep folder' { [RooIndustriesDeepFolder]::Make($app, $deepLevels); '' }
        }
        Assert ($LASTEXITCODE -eq 0 -and ($kind -ne 'link' -or ((Get-Item -LiteralPath $app -Force).Attributes -band [IO.FileAttributes]::ReparsePoint))) ('The ' + $kind + ' app folder fixture is in place')
        Remove-Item -LiteralPath (Join-Path $work 'app-folder-report.txt') -ErrorAction SilentlyContinue
        $checked = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList (@('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"'), ('/appfolder="' + $app + '"')) + @(if ($kind -eq 'listing error') { '/listfault=1' })) -PassThru -Wait
        $folderReport = @(Get-Content -LiteralPath (Join-Path $work 'app-folder-report.txt'))
        Check ($checked.ExitCode -eq 1 -and $folderReport -ccontains ('problem=' + $expected)) ('The app folder check ' + $(if ($expected) { 'refuses the ' + $kind + ' by name' } elseif ($kind -eq 'deep folder') { 'passes a folder nested ' + $deepLevels + ' levels deep, past the plain path length limit' } else { 'passes a folder only administrators can change' }) + ': ' + ($folderReport -join ' '))
    }
    $cacheBefore = Get-CacheSize
    $process = Start-Process -FilePath (Join-Path $work 'SetupProcessCheck.exe') -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/work="' + $work + '"')) -PassThru
    $process.WaitForExit()
    $cacheAfter = Get-CacheSize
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
    $limitMs = if ($timed.Count -eq 1) { [int64][regex]::Match($timed[0], '\d+$').Value } else { -1 }
    $startedFile = Join-Path $work 'started.txt'
    $bStart = [int64][regex]::Match(($report -join "`n"), '(?m)^B start=(\d+)$').Groups[1].Value
    $split = if (Test-Path -LiteralPath $startedFile) { $toFirst = ([int64](Get-Content -LiteralPath $startedFile -Raw).Trim() - $bStart + 4294967296) % 4294967296; 'start to first statement ' + $toFirst + ' ms, first statement to the limit ' + ($limitMs - $toFirst) + ' ms' } else { 'no first statement within ' + $limitMs + ' ms' }
    $split += '; module cache ' + $cacheFile + ' ' + $cacheBefore + ' -> ' + $cacheAfter + ' bytes'
    Assert ($timed.Count -eq 1 -and $limitMs -lt 8000) ('A hung script is stopped at the limit with the timed out code (' + $split + ')')
    Assert ($report -contains 'B finished=0' -and (Test-Path -LiteralPath $startedFile) -and -not (Test-Path -LiteralPath (Join-Path $work 'finished.txt'))) ('The hung script was running and never finished (' + $split + '): ' + (@($report | Where-Object { $_ -like 'A *' -or $_ -like 'B *' }) -join ', ') + '; started.txt ' + (Test-Path -LiteralPath (Join-Path $work 'started.txt')) + ', child.txt ' + (Test-Path -LiteralPath (Join-Path $work 'child.txt')) + ', finished.txt ' + (Test-Path -LiteralPath (Join-Path $work 'finished.txt')))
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
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    if ([IO.Directory]::Exists((Join-Path $folderRoot 'link\app'))) { [IO.Directory]::Delete((Join-Path $folderRoot 'link\app')) }
    if ('RooIndustriesDeepFolder' -as [type]) { [RooIndustriesDeepFolder]::Clear((Join-Path $folderRoot 'deep-folder\app'), $deepLevels) }
    if (Test-Path -LiteralPath $folderRoot) { Remove-Item -LiteralPath $folderRoot -Recurse -Force }
}
Assert (-not (Test-Path -LiteralPath $work) -and -not (Test-Path -LiteralPath $folderRoot)) 'The setup process check removes its folders'
if ($closeFailures.Count) { throw ('Setup close and app folder cases failed: ' + ($closeFailures -join '; ')) }
