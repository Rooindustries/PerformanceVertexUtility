$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$hostTools = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'hardware-list.json') -Raw | ConvertFrom-Json).hostTools | ForEach-Object path)
$files = @(& git.exe -C $root ls-files 'backend/scripts/Test-*.ps1' 'tools/scripts/*.ps1' 'tools/validation/*.ps1' 'tools/validation/*.py' 'tools/validation/*.csproj' | Where-Object { $_ -notin $hostTools })
$marker = 'only inside the throwaway validation VM'
$failures = New-Object System.Collections.Generic.List[string]
function Start-Check([string]$Relative, [bool]$Pretend, [string]$Token = '') {
    $path = if ([IO.Path]::IsPathRooted($Relative)) { $Relative } else { Join-Path $root $Relative }
    $start = New-Object Diagnostics.ProcessStartInfo
    switch ([IO.Path]::GetExtension($path)) {
        '.ps1' { $start.FileName = 'powershell.exe'; $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $path + '"' }
        '.py' { $start.FileName = 'python.exe'; $start.Arguments = '"' + $path + '"' }
        '.csproj' { $start.FileName = 'dotnet.exe'; $start.Arguments = 'build "' + $path + '" -nologo' }
        default { $start.FileName = $path }
    }
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.CreateNoWindow = $true
    if ($Pretend) { $start.EnvironmentVariables['ROO_INDUSTRIES_VALIDATION_PRETEND_HOST'] = '1' } else { [void]$start.EnvironmentVariables.Remove('ROO_INDUSTRIES_VALIDATION_PRETEND_HOST') }
    if ($Token) { $start.EnvironmentVariables['ROO_INDUSTRIES_HARDWARE_TOKEN'] = $Token } else { [void]$start.EnvironmentVariables.Remove('ROO_INDUSTRIES_HARDWARE_TOKEN') }
    $process = [Diagnostics.Process]::Start($start)
    [pscustomobject]@{ File = $Relative; Process = $process; Output = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync(); Deadline = (Get-Date).AddMinutes(3) }
}
function Complete-Check($Check) {
    if (-not $Check.Process.WaitForExit([math]::Max(0, ($Check.Deadline - (Get-Date)).TotalMilliseconds))) { & taskkill.exe /PID $Check.Process.Id /T /F | Out-Null; $Check.Process.WaitForExit() }
    $text = $Check.Output.Result + $Check.Error.Result
    $first = @($text -split "`n" | Where-Object { $_.Trim() })[0]
    $refused = $Check.Process.ExitCode -ne 0 -and $(if ($Check.File -like '*.csproj') { $text.Contains($marker) } else { $first -and $first.Contains($marker) })
    return [pscustomobject]@{ File = $Check.File; Code = $Check.Process.ExitCode; Refused = $refused; Text = $text }
}
$scripts = @($files | Where-Object { $_ -notlike '*.csproj' })
$projects = @($files | Where-Object { $_ -like '*.csproj' })
Write-Host "Starting $($scripts.Count) scripts and building $($projects.Count) projects as if on a PC that is not a runner or the validation VM"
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
    if (-not $result.Refused) { $failures.Add($result.File); Write-Host "FAIL $($result.File) ran instead of refusing (exit $($result.Code)): $($result.Text.Trim() -replace '\s+', ' ' | ForEach-Object { $_.Substring(0, [math]::Min(300, $_.Length)) })" }
}
Write-Host ("PASS {0} of {1} entry points refused to run on a PC" -f ($results.Count - $failures.Count), $results.Count)

$out = Join-Path ([IO.Path]::GetTempPath()) ('RooIndustriesGuardBuild-' + [Guid]::NewGuid().ToString('N'))
& dotnet.exe build (Join-Path $root 'tools\validation\OptimizerCore\OptimizerCore.csproj') -nologo -v q -o $out | Out-Host
if ($LASTEXITCODE -ne 0) { $failures.Add('OptimizerCore build') }
else {
    $run = Complete-Check (Start-Check (Join-Path $out 'OptimizerCore.exe') $true)
    if ($run.Refused -and $run.Code -eq 3) { Write-Host 'PASS a built validation program refuses at start on a PC (exit 3)' } else { $failures.Add('OptimizerCore.exe'); Write-Host "FAIL a built validation program ran on a PC: exit $($run.Code) $($run.Text)" }
}

$lockPath = Join-Path $env:ProgramData 'RooIndustriesHardwareRun.lock'
$token = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
[IO.File]::WriteAllText($lockPath, $token)
$held = [IO.File]::Open($lockPath, 'Open', 'Read', 'Read')
try {
    $probes = @('tools/validation/vm_guard.py', 'tools/validation/BugReportE2E/phases/Contract.Common.ps1') + @(Get-ChildItem -LiteralPath $out -Filter 'OptimizerCore.exe' | ForEach-Object FullName)
    foreach ($probe in $probes) {
        $outside = Complete-Check (Start-Check $probe $true)
        if ($outside.Refused) { Write-Host "PASS $probe refuses while a hardware suite runs, when it was not started by that suite" } else { $failures.Add($probe + ' during a hardware run'); Write-Host "FAIL $probe ran on a PC during another program's hardware run: exit $($outside.Code) $($outside.Text)" }
        if ($probe -like '*.exe') { continue }
        $inside = Complete-Check (Start-Check $probe $true $token)
        if (-not $inside.Refused -and $inside.Code -eq 0) { Write-Host "PASS $probe runs when the hardware suite's own run started it" } else { $failures.Add($probe + ' in its hardware run'); Write-Host "FAIL $probe refused inside its own hardware run: exit $($inside.Code) $($inside.Text)" }
    }
} finally {
    $held.Dispose()
    [IO.File]::WriteAllText($lockPath, '')
}
if ($failures.Count) { exit 1 }
