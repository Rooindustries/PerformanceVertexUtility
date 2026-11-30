function Test-ThrowawayWindows {
    if ($env:ROO_INDUSTRIES_VALIDATION_PRETEND_HOST -eq '1') { return $false }
    $bios = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue
    if (-not $bios -or $bios.SystemManufacturer -ne 'Microsoft Corporation' -or $bios.SystemProductName -ne 'Virtual Machine') { return $false }
    $guest = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustriesValidationGuest' -ErrorAction SilentlyContinue
    return ($guest -and $guest.Guest -eq 1) -or ([Environment]::GetEnvironmentVariable('ImageOS', 'Machine') -like 'win*')
}

function Test-HardwareRun {
    $token = $env:ROO_INDUSTRIES_HARDWARE_TOKEN
    $lock = Join-Path $env:ProgramData 'RooIndustriesHardwareRun.lock'
    if (-not $token -or -not (Test-Path -LiteralPath $lock)) { return $false }
    try { [IO.File]::Open($lock, 'Open', 'Read', 'None').Dispose(); return $false } catch [IO.IOException] { } catch { return $false }
    try { return [IO.File]::ReadAllText($lock).Trim() -ceq $token } catch { return $false }
}

if ([Environment]::OSVersion.Platform -eq 'Win32NT' -and -not (Test-ThrowawayWindows) -and -not (Test-HardwareRun)) {
    throw 'This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command powershell.exe,-NoProfile,-ExecutionPolicy,Bypass,-File,<this script>,<its arguments>. A suite on tools\validation\SandboxVm\hardware-list.json runs on the PC itself only through tools\validation\SandboxVm\Invoke-HardwareSuite.ps1 after a start with the hypervisor off.'
}
Export-ModuleMember -Function Test-ThrowawayWindows
