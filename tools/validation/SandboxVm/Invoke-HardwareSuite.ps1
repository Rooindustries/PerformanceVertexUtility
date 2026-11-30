param(
    [Parameter(Mandatory)][string]$Suite,
    [string[]]$Arguments = @()
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$entry = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'hardware-list.json') -Raw | ConvertFrom-Json).suites | Where-Object { $_.suite -eq $Suite.Replace('\', '/') })
if (-not $entry) { throw "$Suite is not on tools\validation\SandboxVm\hardware-list.json, so it runs only inside the validation VM: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command <program>,<arguments>." }
if ((Get-CimInstance Win32_ComputerSystem).HypervisorPresent) { throw 'A hypervisor is running on this PC, so its timers and scheduling are not the hardware''s own and measurements would be wrong. Run tools\validation\SandboxVm\Switch-HypervisorBoot.ps1 -Off, restart, and run this again; afterwards run Switch-HypervisorBoot.ps1 -On and restart.' }
$lockPath = Join-Path $env:ProgramData 'RooIndustriesHardwareRun.lock'
$token = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
[IO.File]::WriteAllText($lockPath, $token)
$lock = [IO.File]::Open($lockPath, 'Open', 'Read', 'Read')
$env:ROO_INDUSTRIES_HARDWARE_TOKEN = $token
try {
    Write-Host "Hardware run of $Suite, which needs: $($entry[0].hardware)"
    $path = Join-Path $root $entry[0].suite
    switch ([IO.Path]::GetExtension($path)) {
        '.ps1' { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path @Arguments }
        '.py' { & python.exe $path @Arguments }
        '.csproj' { & dotnet.exe run --project $path --configuration Release -- @Arguments }
        default { throw "Unknown suite type: $path" }
    }
    $code = $LASTEXITCODE
} finally {
    $lock.Dispose()
    [IO.File]::WriteAllText($lockPath, '')
}
exit $code
