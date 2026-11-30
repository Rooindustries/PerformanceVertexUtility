function Test-ThrowawayWindows {
    $bios = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue
    if (-not $bios -or $bios.SystemManufacturer -ne 'Microsoft Corporation' -or $bios.SystemProductName -ne 'Virtual Machine') { return $false }
    $guest = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustriesValidationGuest' -ErrorAction SilentlyContinue
    return ($guest -and $guest.Guest -eq 1) -or ([Environment]::GetEnvironmentVariable('ImageOS', 'Machine') -like 'win*')
}

if ([Environment]::OSVersion.Platform -eq 'Win32NT' -and -not (Test-ThrowawayWindows)) {
    throw 'This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command powershell.exe,-NoProfile,-ExecutionPolicy,Bypass,-File,<this script>,<its arguments>.'
}
Export-ModuleMember -Function Test-ThrowawayWindows
