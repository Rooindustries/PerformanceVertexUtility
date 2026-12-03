$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not (Test-ThrowawayWindows)) { throw 'The sweep starts every validation entry point and builds validation programs, so it runs only on a GitHub-hosted runner.' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
. (Join-Path $root 'tools\scripts\Release.Checks.ps1')
$hostTools = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'hardware-list.json') -Raw | ConvertFrom-Json).hostTools | ForEach-Object path)
$validationScripts = @(& git.exe -C $root ls-files 'backend/scripts/*.ps1' | Where-Object { Test-ValidationScript $_ })
$files = @(@(& git.exe -C $root ls-files 'tools/scripts/*.ps1' 'tools/validation/*.ps1' 'tools/validation/*.py' 'tools/validation/*.csproj') + $validationScripts | Where-Object { $_ -notin $hostTools })
$marker = 'only inside the throwaway validation VM'
$failures = New-Object System.Collections.Generic.List[string]
$out = Join-Path ([IO.Path]::GetTempPath()) ('RooIndustriesGuardBuild-' + [Guid]::NewGuid().ToString('N'))
$tracer = Join-Path $out 'guard-first.py'
[void][IO.Directory]::CreateDirectory($out)
Set-Content -LiteralPath $tracer -Encoding UTF8 -Value @'
import ast, os, runpy, sys
path = os.path.abspath(sys.argv[1])
tree = ast.parse(open(path, encoding='utf-8-sig').read())
inert = set()
for index, node in enumerate(tree.body):
    if index == 0 and isinstance(node, ast.Expr) and isinstance(getattr(node, 'value', None), ast.Constant) and isinstance(node.value.value, str):
        inert.update(range(node.lineno, node.end_lineno + 1))
    elif isinstance(node, ast.ImportFrom) and node.module == '__future__':
        inert.update(range(node.lineno, node.end_lineno + 1))
    else:
        break
ran = set()
checked = []
def line(frame, event, arg):
    if event == 'line':
        ran.add(frame.f_lineno)
    return line
def call(frame, event, arg):
    code = frame.f_code
    if code.co_name != '<module>':
        return None
    if os.path.abspath(code.co_filename) == path:
        return line
    if os.path.basename(code.co_filename) == 'vm_guard.py' and path != os.path.abspath(code.co_filename) and not checked:
        checked.append(True)
        caller = frame.f_back
        while caller is not None and os.path.abspath(caller.f_code.co_filename) != path:
            caller = caller.f_back
        above = sorted(ran - inert - {caller.f_lineno if caller else -1})
        if above:
            sys.stderr.write('CODE RAN ABOVE THE VALIDATION GUARD at lines ' + ', '.join(map(str, above)) + '\n')
            sys.stderr.flush()
            os._exit(9)
    return None
sys.argv = [path] + sys.argv[2:]
sys.settrace(call)
runpy.run_path(path, run_name='__main__')
'@
function Start-Check([string]$Relative, [bool]$Pretend, [string]$Job = '', [bool]$Inside = $false) {
    $path = if ([IO.Path]::IsPathRooted($Relative)) { $Relative } else { Join-Path $root $Relative }
    $start = New-Object Diagnostics.ProcessStartInfo
    switch ([IO.Path]::GetExtension($path)) {
        '.ps1' { $start.FileName = 'powershell.exe'; $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $path + '"' }
        '.py' { $start.FileName = 'python.exe'; $start.Arguments = '"' + $tracer + '" "' + $path + '"' }
        '.csproj' { $start.FileName = 'dotnet.exe'; $start.Arguments = 'build "' + $path + '" -nologo -o "' + (Join-Path $out ([IO.Path]::GetFileNameWithoutExtension($path))) + '"' }
        default { $start.FileName = $path }
    }
    if ($Inside) {
        $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ". ''' + (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1') + '''; Join-HardwareRun ''' + $Job + '''; & ''' + $start.FileName + ''' ' + $start.Arguments.Replace('"', '''') + '; exit $LASTEXITCODE"'
        $start.FileName = 'powershell.exe'
    }
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.CreateNoWindow = $true
    if ($Pretend) { $start.EnvironmentVariables['ROO_INDUSTRIES_VALIDATION_PRETEND_HOST'] = '1' } else { [void]$start.EnvironmentVariables.Remove('ROO_INDUSTRIES_VALIDATION_PRETEND_HOST') }
    if ($Job) { $start.EnvironmentVariables['ROO_INDUSTRIES_HARDWARE_JOB'] = $Job } else { [void]$start.EnvironmentVariables.Remove('ROO_INDUSTRIES_HARDWARE_JOB') }
    $process = [Diagnostics.Process]::Start($start)
    [pscustomobject]@{ File = $Relative; Process = $process; Output = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync(); Deadline = (Get-Date).AddMinutes(5) }
}
function Complete-Check($Check) {
    if (-not $Check.Process.WaitForExit([math]::Max(0, ($Check.Deadline - (Get-Date)).TotalMilliseconds))) { & taskkill.exe /PID $Check.Process.Id /T /F | Out-Null; $Check.Process.WaitForExit() }
    $text = $Check.Output.Result + $Check.Error.Result
    $first = @($text -split "`n" | Where-Object { $_.Trim() })[0]
    $refused = $Check.Process.ExitCode -ne 0 -and $(if ($Check.File -like '*.csproj') { $text.Contains($marker) } else { $first -and $first.Contains($marker) })
    return [pscustomobject]@{ File = $Check.File; Code = $Check.Process.ExitCode; Refused = $refused; Text = $text }
}
try {
    $scripts = @($files | Where-Object { $_ -notlike '*.csproj' })
    $projects = @($files | Where-Object { $_ -like '*.csproj' })
    Write-Host "Starting $($scripts.Count) scripts and building $($projects.Count) projects as if on a PC that is not a runner or the validation VM; a script passes only when its guard is the first code it runs"
    $queue = New-Object System.Collections.Generic.Queue[string] (, [string[]]$scripts)
    $running = New-Object System.Collections.Generic.List[object]
    $results = New-Object System.Collections.Generic.List[object]
    while ($queue.Count -or $running.Count) {
        while ($queue.Count -and $running.Count -lt 8) { $running.Add((Start-Check $queue.Dequeue() $true)) }
        foreach ($check in $running.ToArray()) { if ($check.Process.HasExited -or (Get-Date) -gt $check.Deadline) { $results.Add((Complete-Check $check)); [void]$running.Remove($check) } }
        Start-Sleep -Milliseconds 100
    }
    foreach ($project in $projects) { $results.Add((Complete-Check (Start-Check $project $true))) }
    foreach ($result in $results) {
        if (-not $result.Refused) { $failures.Add($result.File); Write-Host "FAIL $($result.File) ran instead of refusing first (exit $($result.Code)): $($result.Text.Trim() -replace '\s+', ' ' | ForEach-Object { $_.Substring(0, [math]::Min(300, $_.Length)) })" }
    }
    Write-Host ("PASS {0} of {1} entry points refused to run on a PC, the guard first" -f ($results.Count - $failures.Count), $results.Count)

    $built = @{}
    foreach ($project in 'tools\validation\OptimizerCore\OptimizerCore.csproj', 'tools\validation\SetupMigration\SetupMigration.Host.csproj') {
        $folder = Join-Path $out ('program-' + [IO.Path]::GetFileNameWithoutExtension($project))
        & dotnet.exe build (Join-Path $root $project) -nologo -v q -o $folder | Out-Host
        if ($LASTEXITCODE -ne 0) { $failures.Add("$project build"); continue }
        $program = @(Get-ChildItem -LiteralPath $folder -Filter '*.exe' | Where-Object { $_.BaseName -in 'OptimizerCore', 'Optimizer.Host' })[0].FullName
        $built[$project] = $program
        $run = Complete-Check (Start-Check $program $true)
        if ($run.Refused -and $run.Code -eq 3) { Write-Host "PASS the built $project refuses at start on a PC, before its own start-up code (exit 3)" } else { $failures.Add($program); Write-Host "FAIL the built $project ran on a PC or ran other code first: exit $($run.Code) $($run.Text.Trim())" }
    }

    Add-HardwareJobType
    $job = 'Global\RooIndustriesHardwareRun-' + [Guid]::NewGuid().ToString('N')
    $held = [RooIndustriesHardwareJob]::Enter($job, $false)
    try {
        $probes = @('tools/validation/vm_guard.py', 'tools/validation/BugReportE2E/phases/Contract.Common.ps1', 'tools/validation/OptimizerCore/OptimizerCore.csproj') + @($built.Values | Select-Object -First 1)
        foreach ($probe in $probes) {
            $outside = Complete-Check (Start-Check $probe $true $job)
            if ($outside.Refused) { Write-Host "PASS $probe refuses while a hardware suite runs when it is not one of that run's processes, even knowing the run's name" } else { $failures.Add($probe + ' outside a hardware run'); Write-Host "FAIL $probe ran on a PC outside the hardware run: exit $($outside.Code) $($outside.Text.Trim())" }
            if ($probe -like '*.exe') { continue }
            $inside = Complete-Check (Start-Check $probe $true $job $true)
            if (-not $inside.Refused -and $inside.Code -eq 0) { Write-Host "PASS $probe runs as one of the hardware run's own processes" } else { $failures.Add($probe + ' in its hardware run'); Write-Host "FAIL $probe refused inside its own hardware run: exit $($inside.Code) $($inside.Text.Trim())" }
        }
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class RooIndustriesJobSecurity { [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetKernelObjectSecurity(IntPtr handle, uint information, byte[] descriptor, uint length, out uint needed); public static string Sddl(IntPtr handle) { uint needed; GetKernelObjectSecurity(handle, 4, null, 0, out needed); byte[] descriptor = new byte[needed]; if (!GetKernelObjectSecurity(handle, 4, descriptor, needed, out needed)) throw new System.ComponentModel.Win32Exception(); return new System.Security.AccessControl.RawSecurityDescriptor(descriptor, 0).GetSddlForm(System.Security.AccessControl.AccessControlSections.Access); } }'
        $sddl = [RooIndustriesJobSecurity]::Sddl($held)
        if ($sddl -cmatch '^D:P\(A;;[^;]+;;;SY\)\(A;;[^;]+;;;BA\)$') { Write-Host "PASS the hardware run's job lets only SYSTEM and Administrators open it: $sddl" } else { $failures.Add('hardware job access'); Write-Host "FAIL the hardware run's job grants more than SYSTEM and Administrators: $sddl" }
    } finally { [void][RooIndustriesHardwareJob]::Close($held) }

    $runner = Join-Path $PSScriptRoot 'Invoke-HardwareSuite.ps1'
    $building = Enter-BuildLock
    try { $during = & { $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -Suite 'backend/scripts/Measure-OptimizerGpu.ps1' -OutRoot (Join-Path $out 'during-build') 2>&1 | Out-String }; $duringCode = $LASTEXITCODE } finally { Exit-BuildLock $building }
    if ($duringCode -ne 0 -and ($during -replace '\s+', '').Contains('Avalidationimagebuildorcacheremovalisrunning') -and -not (Test-Path -LiteralPath (Join-Path $out 'during-build'))) { Write-Host 'PASS a hardware run refuses while an image build holds the machine-wide build lock, whatever cache it builds in' } else { $failures.Add('hardware run during an image build'); Write-Host "FAIL a hardware run started while an image build held the lock: exit $duringCode $during" }
    $elsewhere = Join-Path $out 'elsewhere'
    [void][IO.Directory]::CreateDirectory($elsewhere)
    & cmd.exe /c mklink /J (Join-Path $out 'linked') $elsewhere | Out-Null
    $linked = & { $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -Suite 'backend/scripts/Measure-OptimizerGpu.ps1' -OutRoot (Join-Path $out 'linked\hardware') 2>&1 | Out-String }; $linkedCode = $LASTEXITCODE
    if ($linkedCode -ne 0 -and ($linked -replace '\s+', '').Contains('Refusingapaththroughalinkormount') -and -not @(Get-ChildItem -LiteralPath $elsewhere -Force).Count) { Write-Host 'PASS a hardware run refuses an -OutRoot with a link above it before the suite starts, and writes nothing through the link' } else { $failures.Add('hardware run through a link'); Write-Host "FAIL a hardware run went ahead with an -OutRoot through a link: exit $linkedCode $linked" }
    $copy = Join-Path $out 'copy'
    $tools = Join-Path $copy 'tools\validation\SandboxVm'
    [void][IO.Directory]::CreateDirectory($tools)
    [void][IO.Directory]::CreateDirectory((Join-Path $copy 'backend\scripts'))
    foreach ($name in 'Invoke-HardwareSuite.ps1', 'SandboxVm.Common.ps1') { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $tools }
    Set-Content -LiteralPath (Join-Path $tools 'hardware-list.json') -Value '{"suites":[{"suite":"backend/scripts/Exit-AfterOutput.ps1","hardware":"none"}]}'
    Set-Content -LiteralPath (Join-Path $copy 'backend\scripts\Exit-AfterOutput.ps1') -Value @'
$ProgressPreference = 'SilentlyContinue'
Add-Type -Name Pipes -Namespace RooIndustries -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetFileType(IntPtr handle); [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle); [DllImport("kernel32.dll")] public static extern void ExitProcess(uint code);'
for ($handle = 4; $handle -lt 65536; $handle += 4) { if ([RooIndustries.Pipes]::GetFileType([IntPtr]$handle) -eq 3) { [void][RooIndustries.Pipes]::CloseHandle([IntPtr]$handle) } }
Start-Sleep -Seconds 5
[RooIndustries.Pipes]::ExitProcess(7)
'@
    $late = & { $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tools 'Invoke-HardwareSuite.ps1') -Suite 'backend/scripts/Exit-AfterOutput.ps1' -OutRoot (Join-Path $out 'late') 2>&1 | Out-String }; $lateCode = $LASTEXITCODE
    $recorded = try { (Get-Content -LiteralPath (Join-Path $out 'late\hardware-run.json') -Raw | ConvertFrom-Json).exitCode } catch { $null }
    if ($lateCode -eq 7 -and $recorded -eq 7) { Write-Host 'PASS a hardware suite that closes its output and exits later has its own exit code returned and recorded' } else { $failures.Add('hardware suite exit code after its output closes'); Write-Host "FAIL a hardware suite that closed its output early: exit $lateCode, recorded $recorded $late" }
    $exe = @($built.Values | Select-Object -First 1)[0]
    $log = Join-Path $out 'after-hardware.log'
    $shell = Join-Path $out 'after-hardware.ps1'
    Set-Content -LiteralPath $shell -Encoding UTF8 -Value @"
`$ErrorActionPreference = 'Continue'
function Step([string]`$Kind, [scriptblock]`$Run) { Write-Host "STEP `$Kind started"; `$lines = @(& `$Run 2>&1 | ForEach-Object { "`$Kind `$_" }); `$code = `$LASTEXITCODE; Add-Content -LiteralPath '$log' -Value (@("`$Kind EXIT `$code") + `$lines); Write-Host "STEP `$Kind finished (exit `$code)" }
Step SUITE { & '$runner' -Suite 'backend/scripts/Measure-OptimizerGpu.ps1' -OutRoot '$out\hardware' -Arguments '-OutputPath', '$out\hardware\gpu.json', '-Blocks', '1', '-Seconds', '3' }
Add-Content -LiteralPath '$log' -Value ('JOB ' + [string]`$env:ROO_INDUSTRIES_HARDWARE_JOB)
Step PS { & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File '$root\tools\validation\BugReportE2E\phases\Contract.Common.ps1' }
Step PY { & python.exe '$root\tools\validation\vm_guard.py' }
Step MSBUILD { & dotnet.exe build '$root\tools\validation\OptimizerCore\OptimizerCore.csproj' -nologo -o '$out\after-hardware' }
Step EXE { & '$exe' }
"@
    $start = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $shell + '"')
    $start.UseShellExecute = $false
    $start.EnvironmentVariables['ROO_INDUSTRIES_VALIDATION_PRETEND_HOST'] = '1'
    $process = [Diagnostics.Process]::Start($start)
    if (-not $process.WaitForExit(1200000)) { & taskkill.exe /PID $process.Id /T /F | Out-Host; $failures.Add('hardware run from one shell finished'); Write-Host 'FAIL the shell that ran the hardware suite and then other entry points did not finish within 20 minutes' }
    $after = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
    $after | ForEach-Object { Write-Host "  $_" }
    $suiteRan = @($after -like 'SUITE *').Count -and -not @($after -like 'SUITE *' | Where-Object { $_.Contains($marker) }).Count
    if ($suiteRan) { Write-Host 'PASS the listed hardware suite runs inside its own hardware run' } else { $failures.Add('hardware suite in its run'); Write-Host 'FAIL the listed hardware suite was refused inside its own hardware run' }
    if (@($after -ceq 'JOB ').Count) { Write-Host 'PASS the shell that started the hardware run keeps no hardware job afterwards' } else { $failures.Add('hardware job left in the shell'); Write-Host "FAIL the shell that started the hardware run still names a job: $(@($after -like 'JOB *'))" }
    foreach ($kind in 'PS', 'PY', 'MSBUILD', 'EXE') {
        $refused = @($after -like "$kind EXIT *" | Where-Object { $_ -notmatch ' 0$' }).Count -and @($after -like "$kind *" | Where-Object { $_.Contains($marker) }).Count
        if ($refused) { Write-Host "PASS after a hardware run, $kind validation code started from the same shell still refuses" } else { $failures.Add("$kind after a hardware run"); Write-Host "FAIL after a hardware run, $kind validation code started from the same shell ran on a PC" }
    }
} finally { Remove-OwnedTree $out }
if ($failures.Count) { exit 1 }
exit 0
