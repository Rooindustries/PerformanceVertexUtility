param([switch]$Off, [switch]$Remove)
$ErrorActionPreference = 'Stop'
if ($Off -eq $Remove) { throw 'Use -Off to start once with the hypervisor off, or -Remove to take that start entry away again.' }
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an administrator PowerShell.' }
$mark = Join-Path $env:ProgramData 'RooIndustriesHypervisorOffEntry.json'
$description = 'Roo Industries hardware measurement (hypervisor off)'
$guid = '\{[0-9a-fA-F-]{36}\}'
function Bcd {
    $output = (& bcdedit.exe @args 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "bcdedit $($args -join ' ') failed: $output" }
    return $output
}
Add-Type -TypeDefinition 'using System.Runtime.InteropServices; using System.Text; public static class RooIndustriesDosDevice { [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern int QueryDosDevice(string name, StringBuilder target, int size); }'
$store = [regex]::Match((Bcd /enum '{bootmgr}' /v), '\\Device\\HarddiskVolume\d+').Value
$disk = (Get-Partition -DriveLetter $env:SystemDrive.Substring(0, 1)).DiskNumber
$onBootDisk = $false
foreach ($partition in Get-Partition -DiskNumber $disk) {
    foreach ($path in @($partition.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}\' })) {
        $target = New-Object Text.StringBuilder 1024
        if ([RooIndustriesDosDevice]::QueryDosDevice($path.Substring(4).TrimEnd('\'), $target, 1024) -gt 0 -and $target.ToString() -eq $store) { $onBootDisk = $true }
    }
}
if (-not $store -or -not $onBootDisk) { throw "The boot configuration store this Windows started from ($store) is not on its own boot disk ($disk); nothing was changed." }

$earlier = if (Test-Path -LiteralPath $mark) { (Get-Content -LiteralPath $mark -Raw | ConvertFrom-Json).entry } else { $null }
if ($earlier) {
    $existing = & bcdedit.exe /enum $earlier /v 2>&1
    if ($LASTEXITCODE -eq 0 -and ($existing -join "`n").Contains($description)) { Bcd /delete $earlier | Out-Null; Write-Host "Removed the hypervisor-off start entry $earlier" }
    Remove-Item -LiteralPath $mark -Force
}
if ($Remove) { return }

$current = [regex]::Match((Bcd /enum '{current}' /v), $guid).Value
$before = Bcd /enum '{bootmgr}' /v
$entry = [regex]::Match((Bcd /copy $current /d $description), $guid).Value
if (-not $entry) { throw 'Copying the current start entry did not return its identifier.' }
@{ entry = $entry; copiedFrom = $current } | ConvertTo-Json | Set-Content -LiteralPath $mark
Bcd /displayorder $entry /remove | Out-Null
Bcd /set $entry hypervisorlaunchtype off | Out-Null
Bcd /bootsequence $entry | Out-Null
$copy = Bcd /enum $entry /v
$after = Bcd /enum '{bootmgr}' /v
$unchanged = (@($after -split "`n" | Where-Object { $_ -match '^\s' -or -not $_.Contains($entry) }) -join "`n") -ceq $before
if ($copy -notmatch 'hypervisorlaunchtype\s+Off' -or -not $after.Contains($entry) -or -not $unchanged) { throw 'The hypervisor-off start entry was not set as expected.' }
Write-Host "Created $entry, a copy of $current with the hypervisor off, and picked it for the next start only. Restart now; the start after that returns to the normal entry. Run this script with -Remove afterwards to delete the copy."
