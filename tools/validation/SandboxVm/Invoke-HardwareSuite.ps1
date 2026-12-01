param(
    [Parameter(Mandatory)][string]$Suite,
    [Parameter(Mandatory)][string]$OutRoot,
    [string[]]$Arguments = @()
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$entry = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'hardware-list.json') -Raw | ConvertFrom-Json).suites | Where-Object { $_.suite -eq $Suite.Replace('\', '/') })
if (-not $entry) { throw "$Suite is not on tools\validation\SandboxVm\hardware-list.json, so it runs only inside the validation VM: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command <program>,<arguments>." }
$null = Enter-HardwareRun -Join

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
    $ErrorActionPreference = 'Continue'
    switch ([IO.Path]::GetExtension($path)) {
        '.ps1' { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path @Arguments }
        '.py' { & python.exe $path @Arguments }
        '.csproj' { & dotnet.exe run --project $path --configuration Release -- @Arguments }
        default { throw "Unknown suite type: $path" }
    }
    $code = $LASTEXITCODE
} finally {
    $state.exitCode = $code
    $state.finishedUtc = [DateTime]::UtcNow.ToString('o')
    [void](New-Item -ItemType Directory -Force -Path $OutRoot)
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutRoot 'hardware-run.json')
    Write-Host "PC state for this run: $(Join-Path $OutRoot 'hardware-run.json')"
}
exit $code
