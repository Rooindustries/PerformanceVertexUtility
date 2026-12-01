. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if ([Environment]::OSVersion.Platform -eq 'Win32NT' -and -not (Test-ThrowawayWindows)) {
    throw 'This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command powershell.exe,-NoProfile,-ExecutionPolicy,Bypass,-File,<this script>,<its arguments>.'
}
Export-ModuleMember -Function Test-ThrowawayWindows
