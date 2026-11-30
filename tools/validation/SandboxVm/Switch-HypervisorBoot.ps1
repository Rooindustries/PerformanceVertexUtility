param([switch]$Off, [switch]$On)
$ErrorActionPreference = 'Stop'
if ($Off -eq $On) { throw 'Use -Off to start this Windows with the hypervisor off from the next restart, or -On to put its earlier setting back.' }
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an administrator PowerShell.' }
$mark = Join-Path $env:ProgramData 'RooIndustriesHypervisorOff.json'
Add-Type -TypeDefinition 'using System.Runtime.InteropServices; using System.Text; public static class RooIndustriesDosDevice { [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern int QueryDosDevice(string name, StringBuilder target, int size); }'
$store = [regex]::Match([string](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\hivelist').'\REGISTRY\MACHINE\BCD00000000', '^\\Device\\HarddiskVolume\d+(?=\\)').Value
$started = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\Setup').SystemPartition
if (-not $store -or $store -ne $started) { throw "The boot configuration store this script would change ($store) is not the one Windows started from ($started); nothing was changed." }
$disk = (Get-Partition -DriveLetter $env:SystemDrive.Substring(0, 1)).DiskNumber
$onBootDisk = $false
foreach ($partition in Get-Partition -DiskNumber $disk) {
    foreach ($path in @($partition.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}\' })) {
        $target = New-Object Text.StringBuilder 1024
        if ([RooIndustriesDosDevice]::QueryDosDevice($path.Substring(4).TrimEnd('\'), $target, 1024) -gt 0 -and $target.ToString() -eq $store) { $onBootDisk = $true }
    }
}
if (-not $onBootDisk) { throw "The boot configuration store this Windows started from ($store) is not on its own boot disk ($disk); nothing was changed." }

$bcd = (Invoke-CimMethod -Namespace root\WMI -ClassName BcdStore -MethodName OpenStore -Arguments @{ File = '' }).Store
$current = (Invoke-CimMethod -InputObject $bcd -MethodName OpenObject -Arguments @{ Id = '{fa926493-6f1c-4193-a414-58f0b2456d1e}' }).Object
$hypervisor = [uint32]0x250000F0
function Get-LaunchType { $result = Invoke-CimMethod -InputObject $current -MethodName GetElement -Arguments @{ Type = $hypervisor } -ErrorAction SilentlyContinue; if ($result.ReturnValue) { [long]$result.Element.Integer } }
function Set-LaunchType($Value) {
    $result = if ($null -eq $Value) { Invoke-CimMethod -InputObject $current -MethodName DeleteElement -Arguments @{ Type = $hypervisor } } else { Invoke-CimMethod -InputObject $current -MethodName SetIntegerElement -Arguments @{ Type = $hypervisor; Integer = [uint64]$Value } }
    if (-not $result.ReturnValue -or (Get-LaunchType) -ne $Value) { throw "Setting hypervisorlaunchtype on $($current.Id) did not take." }
}

if ($Off) {
    if (Test-Path -LiteralPath $mark) { throw "The hypervisor is already switched off for the next start ($mark); run this script with -On to put it back." }
    $earlier = Get-LaunchType
    @{ entry = $current.Id; hypervisorlaunchtype = $earlier } | ConvertTo-Json | Set-Content -LiteralPath $mark
    Set-LaunchType 0
    Write-Host "Set hypervisorlaunchtype Off on $($current.Id), the entry this Windows started from (it was $(if ($null -eq $earlier) { 'not set' } else { $earlier })). Restart now. Afterwards run this script with -On and restart again; until then validation VMs refuse to start."
    return
}
if (-not (Test-Path -LiteralPath $mark)) { throw "Nothing to put back: $mark is missing." }
$saved = Get-Content -LiteralPath $mark -Raw | ConvertFrom-Json
if ($saved.entry -ne $current.Id) { throw "The hypervisor was switched off on $($saved.entry), but this Windows started from $($current.Id); nothing was changed." }
Set-LaunchType $saved.hypervisorlaunchtype
Remove-Item -LiteralPath $mark -Force
Write-Host "Put hypervisorlaunchtype back on $($current.Id) ($(if ($null -eq $saved.hypervisorlaunchtype) { 'not set' } else { $saved.hypervisorlaunchtype })). Restart to start with the hypervisor on."
