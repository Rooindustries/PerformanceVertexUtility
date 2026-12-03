param(
    [Parameter(Mandatory)][string]$Suite,
    [Parameter(Mandatory)][string]$OutRoot,
    [string[]]$Arguments = @()
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
Assert-NoLinkAbove $OutRoot
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$entry = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'hardware-list.json') -Raw | ConvertFrom-Json).suites | Where-Object { $_.suite -eq $Suite.Replace('\', '/') })
if (-not $entry) { throw "$Suite is not on tools\validation\SandboxVm\hardware-list.json, so it runs only inside the validation VM: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command <program>,<arguments>." }
$job = 'Global\RooIndustriesHardwareRun-' + [Guid]::NewGuid().ToString('N')
Enter-HardwareRun -Name $job

$guard = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue
$hyperV = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction SilentlyContinue
$state = [ordered]@{
    suite = $entry[0].suite; arguments = $Arguments; startedUtc = [DateTime]::UtcNow.ToString('o')
    virtualizationBasedSecurity = [ordered]@{ status = $guard.VirtualizationBasedSecurityStatus; servicesConfigured = @($guard.SecurityServicesConfigured); servicesRunning = @($guard.SecurityServicesRunning) }
    hyperV = [ordered]@{ feature = $(if ($hyperV) { [string]$hyperV.State } else { 'absent' }); hypervisorPresent = (Get-CimInstance Win32_ComputerSystem).HypervisorPresent; vmms = [string](Get-Service vmms -ErrorAction SilentlyContinue).Status }
}
$code = $null
try {
    Write-Host "Hardware run of $Suite, which needs: $($entry[0].hardware)"
    $path = Join-Path $root $entry[0].suite
    $run = switch ([IO.Path]::GetExtension($path)) {
        '.ps1' { $path }
        '.py' { 'python.exe', $path }
        '.csproj' { 'dotnet.exe', 'run', '--project', $path, '--configuration', 'Release', '--' }
        default { throw "Unknown suite type: $path" }
    }
    $literal = @(@((Join-Path $PSScriptRoot 'SandboxVm.Common.ps1'), $job) + @($run) + $Arguments | ForEach-Object { if ($_ -match '^-[A-Za-z][A-Za-z0-9]*$') { $_ } else { "'" + ([string]$_).Replace("'", "''") + "'" } })
    $child = '. ' + $literal[0] + '; Join-HardwareRun ' + $literal[1] + '; & ' + ($literal[2..($literal.Count - 1)] -join ' ') + '; exit $LASTEXITCODE'
    $start = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child)))
    $start.UseShellExecute = $false; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $pending = @{}; foreach ($stream in $process.StandardOutput, $process.StandardError) { $pending[$stream] = $stream.ReadLineAsync() }
    while ($pending.Count) {
        foreach ($stream in @($pending.Keys)) { $read = $pending[$stream]; if (-not $read.IsCompleted) { continue }; if ($null -eq $read.Result) { $pending.Remove($stream) } else { Write-Host $read.Result; $pending[$stream] = $stream.ReadLineAsync() } }
        if ($process.HasExited -and $script:HardwareJob) { [void][RooIndustriesHardwareJob]::Close($script:HardwareJob); $script:HardwareJob = $null }
        Start-Sleep -Milliseconds 20
    }
    $process.WaitForExit()
    $code = $process.ExitCode
} finally {
    if ($script:HardwareJob) { [void][RooIndustriesHardwareJob]::Close($script:HardwareJob) }
    $state.exitCode = $code
    $state.finishedUtc = [DateTime]::UtcNow.ToString('o')
    Assert-NoLinkAbove $OutRoot
    [void](New-Item -ItemType Directory -Force -Path $OutRoot)
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutRoot 'hardware-run.json')
    Write-Host "PC state for this run: $(Join-Path $OutRoot 'hardware-run.json')"
}
exit $code
