. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not $global:RooIndustriesValidationGuardChecked) {
    $repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
    $earlier = @(Get-Module | Where-Object { $_.Path -and $_.Path -ne $PSCommandPath -and [IO.Path]::GetFullPath($_.Path).StartsWith($repository, [StringComparison]::OrdinalIgnoreCase) })
    if ($earlier.Count) { throw ('Code ran before the validation guard: ' + (($earlier | ForEach-Object Path) -join ', ') + '. The guard line must come first.') }
    $global:RooIndustriesValidationGuardChecked = $true
}
if ([Environment]::OSVersion.Platform -eq 'Win32NT' -and -not (Test-ThrowawayWindows) -and -not (Test-HardwareRun)) {
    throw 'This validation code runs only inside the throwaway validation VM, never on this PC. From an administrator PowerShell run: tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -Command powershell.exe,-NoProfile,-ExecutionPolicy,Bypass,-File,<this script>,<its arguments>. A suite on tools\validation\SandboxVm\hardware-list.json runs on the PC itself only through tools\validation\SandboxVm\Invoke-HardwareSuite.ps1 while no validation VM is running.'
}
Export-ModuleMember -Function Test-ThrowawayWindows
