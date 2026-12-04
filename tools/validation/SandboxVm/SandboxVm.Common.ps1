function Test-ThrowawayWindows {
    if ($env:ROO_INDUSTRIES_VALIDATION_PRETEND_HOST -eq '1') { return $false }
    $bios = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue
    if (-not $bios -or $bios.SystemManufacturer -ne 'Microsoft Corporation' -or $bios.SystemProductName -ne 'Virtual Machine') { return $false }
    $guest = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\RooIndustriesValidationGuest' -ErrorAction SilentlyContinue
    return ($guest -and $guest.Guest -eq 1) -or ([Environment]::GetEnvironmentVariable('ImageOS', 'Machine') -like 'win*')
}

function Assert-ValidationVmHost {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an administrator PowerShell.' }
    $service = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue) -or -not $service -or $service.Status -ne 'Running') {
        throw 'Hyper-V is not available on this PC, so validation cannot run in its VM. Windows Home has no Hyper-V. On Pro, Enterprise, Education or Server run Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All as administrator and restart.'
    }
    if (-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent) {
        throw 'This PC was started with the hypervisor off, so the validation VM cannot start. Start it with the hypervisor on.'
    }
}

function Test-Link([string]$Path, [IO.FileAttributes]$Attributes) { if (-not ($Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }; Add-OwnedTreeType; try { [bool]([BitConverter]::ToUInt32([RooIndustriesOwnedTree]::Reparse($Path), 0) -band 0x20000000) } catch [ComponentModel.Win32Exception] { $true } }

function Assert-NoLinkAbove([string]$Path) {
    for ($at = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path); $at; $at = Split-Path -Parent $at) {
        try { $attributes = [IO.File]::GetAttributes($at) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue }
        if (Test-Link $at $attributes) { throw "Refusing a path through a link or mount: $at" }
    }
}

function New-OwnedFolder([string]$Path) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    Assert-NoLinkAbove $full
    if (-not (Test-Path -LiteralPath $full)) {
        $security = New-Object Security.AccessControl.DirectorySecurity
        $security.SetSecurityDescriptorSddlForm('O:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
        [void][IO.Directory]::CreateDirectory($full, $security)
    }
    Assert-NoLinkAbove $full
    $acl = Get-Acl -LiteralPath $full
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    $writers = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin 'S-1-5-18', 'S-1-5-32-544' -and ([long]$_.FileSystemRights -band 0x500D0156) })
    if ($owner -notin 'S-1-5-18', 'S-1-5-32-544' -or $writers.Count) { throw "Refusing a folder that another account owns or can write to: $full" }
}

function Set-CacheSnapshotExclusion([string]$CacheRoot, [switch]$Remove) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CacheRoot).TrimEnd('\')
    $prefix = 'RooIndustriesValidationVm '
    $list = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SYSTEM\CurrentControlSet\Control\BackupRestore\FilesNotToSnapshot')
    try {
        foreach ($name in $list.GetValueNames()) {
            if ($name.StartsWith($prefix) -and (($Remove -and $name -eq $prefix + $full) -or -not (Test-Path -LiteralPath $name.Substring($prefix.Length) -PathType Container))) { $list.DeleteValue($name) }
        }
        if (-not $Remove) { $list.SetValue($prefix + $full, [string[]]@($full + '\* /s'), [Microsoft.Win32.RegistryValueKind]::MultiString) }
    } finally { $list.Dispose() }
}

function Get-ForeignCacheEntries([string]$CacheRoot) {
    $tree = Get-OwnedTree $CacheRoot
    $at = $tree.Root.TrimEnd('\').Length + 1
    $relative = { param($List) @($List | Where-Object Length -gt $at | ForEach-Object { $_.Substring($at) }) }
    $marked = @(& $relative $tree.Files | Where-Object { $_ -match '^(base\\[^\\]+\\builder-mark|(runs|sessions|transfer)\\[^\\]+\\mark\.json|work-[0-9a-f]{32}\\build-mark\.json)$' } | ForEach-Object { (Split-Path -Parent $_) + '\' })
    $folders = '^(base|runs|sessions|transfer|host-tools|work-[0-9a-f]{32}|(base|runs|sessions|transfer)\\[^\\]+)$'
    $files = '^(build\.lock|runs\\[^\\]+\\lock|host-tools\\(Invoke-IsolatedValidation\.ps1|New-ValidationBaseVhd\.ps1|SandboxVm\.Common\.ps1|validation-guest-init\.ps1|requirements\.txt))$'
    foreach ($entry in @(& $relative $tree.Folders | Where-Object { $_ -notmatch $folders }) + @(& $relative $tree.Files | Where-Object { $_ -notmatch $files }) + @(& $relative $tree.Links)) {
        if (-not @($marked | Where-Object { $entry.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count) { $tree.Root.Substring(4).TrimEnd('\') + '\' + $entry }
    }
}

function New-ValidationCache([string]$CacheRoot, [switch]$CheckOnly) {
    New-OwnedFolder $CacheRoot
    $foreign = @(Get-ForeignCacheEntries $CacheRoot)
    if ($foreign.Count) { throw ("$CacheRoot holds what this tool did not make, so it is not used or removed as a validation VM cache: " + ($foreign -join '; ')) }
    if (-not $CheckOnly) { Set-CacheSnapshotExclusion $CacheRoot }
}

function Enter-BuildLock {
    $security = New-Object Security.AccessControl.MutexSecurity
    $security.SetSecurityDescriptorSddlForm('D:P(A;;GA;;;SY)(A;;GA;;;BA)')
    $created = $false
    $lock = [Threading.Mutex]::new($false, 'Global\RooIndustriesValidationImageBuild', [ref]$created, $security)
    try { $owned = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { $lock.Dispose(); throw 'A validation image build or cache removal is running on this PC, so nothing was changed. Run this again once it has finished.' }
    $lock
}

function Exit-BuildLock($Lock) { $Lock.ReleaseMutex(); $Lock.Dispose() }

function Test-FileHeld([string]$Path) {
    try { [IO.File]::Open($Path, 'Open', 'Read', 'None').Dispose(); $false } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $false } catch { $true }
}

function Get-MarkedVm([string]$Folder, [string]$Token) {
    @(Get-VM | Where-Object { $Token -and $_.Notes -ceq $Token -and ($_.Path.TrimEnd('\') + '\').StartsWith($Folder.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })
}

function Dismount-BuildHives([string]$Token) {
    $ErrorActionPreference = 'Continue'
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    foreach ($name in @([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -like "RooIndustriesVm-$Token-*")) {
        $result = & reg.exe unload ('HKLM\' + $name) 2>&1
        if ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains $name) { throw "The offline registry hive HKLM\$name is still loaded ($result), so the build's files are kept." }
    }
}

function Remove-BuildShadow([string]$Id) {
    Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $Id } | Remove-CimInstance
    if (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $Id }) { throw "The build's shadow copy $Id could not be deleted." }
}

function Remove-DeadBuilds([string]$CacheRoot) {
    foreach ($old in @(Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*')) {
        $markFile = Join-Path $old.FullName 'build-mark.json'
        if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $markFile)) { Write-Warning "Left a folder the image builder did not mark: $($old.FullName)"; continue }
        $mark = Get-Content -LiteralPath $markFile -Raw | ConvertFrom-Json
        Write-Host "Removing what a build that stopped part-way left: $($old.Name)"
        foreach ($vm in Get-MarkedVm $old.FullName $mark.token) { Stop-VM -VM $vm -TurnOff -Force; Remove-VM -VM $vm -Force }
        if ((Get-MarkedVm $old.FullName $mark.token).Count) { throw "A build VM in $($old.FullName) could not be removed." }
        if ($mark.token -match '^[0-9a-f]{32}$') { Dismount-BuildHives $mark.token }
        foreach ($id in @($mark.shadows)) { if ($id) { Remove-BuildShadow $id; $id } }
        Remove-OwnedTree $old.FullName
    }
}

function Remove-DeadRuns([string]$CacheRoot) {
    $runs = Join-Path $CacheRoot 'runs'
    foreach ($old in @(if (Test-Path -LiteralPath $runs) { Get-ChildItem -LiteralPath $runs -Directory -Force })) {
        $mark = Join-Path $old.FullName 'mark.json'
        if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $mark)) { continue }
        try { $held = [IO.File]::Open((Join-Path $old.FullName 'lock'), 'OpenOrCreate', 'ReadWrite', 'None') } catch { continue }
        try {
            $token = (Get-Content -LiteralPath $mark -Raw | ConvertFrom-Json).token
            foreach ($vm in Get-MarkedVm $old.FullName $token) {
                Write-Host "Removing a VM an earlier run left behind: $($vm.Name)"
                Stop-VM -VM $vm -TurnOff -Force
                Remove-VM -VM $vm -Force
            }
            if ((Get-MarkedVm $old.FullName $token).Count) { throw "A VM an earlier run left behind could not be removed, so its folder is kept: $($old.FullName)" }
        } finally { $held.Dispose() }
        Remove-OwnedTree $old.FullName
    }
}

function Get-ValidationCacheUse([string]$CacheRoot) {
    foreach ($run in @(if (Test-Path -LiteralPath (Join-Path $CacheRoot 'runs')) { Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'runs') -Directory -Force })) {
        if (Test-FileHeld (Join-Path $run.FullName 'lock')) { "validation run $($run.Name) is running" }
    }
    foreach ($session in @(if (Test-Path -LiteralPath (Join-Path $CacheRoot 'sessions')) { Get-ChildItem -LiteralPath (Join-Path $CacheRoot 'sessions') -Directory -Force })) {
        if (-not (Test-Path -LiteralPath (Join-Path $session.FullName 'mark.json'))) { continue }
        if ((Test-FileHeld (Join-Path $session.FullName 'use.lock')) -or @((Get-ValidationSessionVm $CacheRoot $session.Name).Vm | Where-Object State -ne 'Off').Count) { "validation VM session $($session.Name) is running; stop it with tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -StopSession $($session.Name)" }
    }
}

function Add-OwnedTreeType {
    if ('RooIndustriesOwnedTree' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public static class RooIndustriesOwnedTree {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputLength, byte[] output, uint outputLength, out uint returned, IntPtr overlapped);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool DeleteVolumeMountPointW(string mount);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool GetVolumePathNamesForVolumeNameW(string volume, char[] names, uint length, out uint returned);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool GetDiskFreeSpaceExW(string path, out ulong available, out ulong total, out ulong free);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(SafeFileHandle handle, uint code, ref long input, uint inputLength, byte[] output, uint outputLength, out uint returned, IntPtr overlapped);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool GetVolumePathNameW(string path, StringBuilder volume, uint length);
    public static string VolumePath(string path) {
        StringBuilder volume = new StringBuilder(32768);
        if (!GetVolumePathNameW(path, volume, (uint)volume.Capacity)) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
        return volume.ToString();
    }
    static byte[] Bitmap(string volume) {
        using (SafeFileHandle handle = CreateFileW(volume, 0x80000000, 7, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), volume);
            long start = 0; uint returned; byte[] head = new byte[24];
            DeviceIoControl(handle, 0x9006F, ref start, 8, head, (uint)head.Length, out returned, IntPtr.Zero);
            byte[] map = new byte[16 + (BitConverter.ToInt64(head, 8) + 7) / 8];
            if (!DeviceIoControl(handle, 0x9006F, ref start, 8, map, (uint)map.Length, out returned, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error(), volume);
            return map;
        }
    }
    public static long HeldBlocks(string[] copies, string[] files, int clusterBytes) {
        List<long[]> extents = new List<long[]>();
        foreach (string file in files)
            using (SafeFileHandle handle = CreateFileW(file, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), file);
                long vcn = 0; uint returned; byte[] buffer = new byte[65536];
                while (true) {
                    bool done = DeviceIoControl(handle, 0x90073, ref vcn, 8, buffer, (uint)buffer.Length, out returned, IntPtr.Zero);
                    int error = Marshal.GetLastWin32Error();
                    if (!done && error == 38) break;
                    if (!done && error != 234) throw new Win32Exception(error, file);
                    long previous = BitConverter.ToInt64(buffer, 8);
                    for (int index = 0; index < BitConverter.ToInt32(buffer, 0); index++) {
                        long next = BitConverter.ToInt64(buffer, 16 + index * 16), lcn = BitConverter.ToInt64(buffer, 24 + index * 16);
                        if (lcn >= 0) extents.Add(new long[] { lcn, next - previous });
                        previous = next;
                    }
                    if (done) break;
                    vcn = previous;
                }
            }
        extents.Sort((a, b) => a[0].CompareTo(b[0]));
        List<byte[]> maps = new List<byte[]>();
        foreach (string copy in copies) maps.Add(Bitmap(copy));
        int perBlock = Math.Max(1, 16384 / clusterBytes);
        long held = 0, last = -1;
        foreach (long[] extent in extents)
            for (long block = Math.Max(extent[0] / perBlock, last + 1); block <= (extent[0] + extent[1] - 1) / perBlock; block++) {
                last = block;
                foreach (byte[] map in maps) {
                    bool used = false;
                    for (long cluster = block * perBlock; cluster < (block + 1) * perBlock && cluster < BitConverter.ToInt64(map, 8); cluster++) used |= (map[16 + cluster / 8] & (1 << (int)(cluster % 8))) != 0;
                    if (used) { held++; break; }
                }
            }
        return held * Math.Max(16384, clusterBytes);
    }
    public static long FreeBytes(string folder) {
        ulong available, total, free;
        if (!GetDiskFreeSpaceExW(folder.TrimEnd('\\') + @"\", out available, out total, out free)) throw new Win32Exception(Marshal.GetLastWin32Error(), folder);
        return (long)available;
    }
    public static byte[] Reparse(string link) {
        using (SafeFileHandle handle = CreateFileW(link, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            byte[] data = new byte[16384];
            uint length;
            if (handle.IsInvalid || !DeviceIoControl(handle, 0x900A8, IntPtr.Zero, 0, data, (uint)data.Length, out length, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error(), link);
            return data;
        }
    }
    public static string MountedVolume(string link) {
        byte[] data = Reparse(link);
        string target = BitConverter.ToUInt32(data, 0) == 0xA0000003 ? Encoding.Unicode.GetString(data, 16 + BitConverter.ToUInt16(data, 8), BitConverter.ToUInt16(data, 10)) : "";
        return target.StartsWith(@"\??\Volume{", StringComparison.OrdinalIgnoreCase) ? @"\\?\" + target.Substring(4).TrimEnd('\\') + @"\" : null;
    }
    public static bool Lists(string volume, string path) {
        char[] names = new char[32768];
        uint returned;
        if (!GetVolumePathNamesForVolumeNameW(volume, names, (uint)names.Length, out returned)) {
            int code = Marshal.GetLastWin32Error();
            if (code == 2 || code == 3 || code == 87 || code == 1168) return false;
            throw new Win32Exception(code, volume);
        }
        foreach (string name in new string(names).Split('\0')) if (name.Length > 0 && string.Equals(name, path.TrimEnd('\\') + @"\", StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }
}
'@
}

function Dismount-OwnedVolume([string]$Link) {
    $plain = $Link.Substring(4)
    $volume = [RooIndustriesOwnedTree]::MountedVolume($Link)
    if ($volume -and (-not [RooIndustriesOwnedTree]::DeleteVolumeMountPointW($plain + '\') -or [RooIndustriesOwnedTree]::Lists($volume, $plain))) {
        throw "A volume mounted at $plain could not be unmounted, or the volume still lists it, so cleanup stopped before deleting anything."
    }
}

function Dismount-OwnedDisk([string]$Disk) {
    $plain = if ($Disk.StartsWith('\\?\')) { $Disk.Substring(4) } else { $Disk }
    if (@(Get-DiskImage -ImagePath $plain -ErrorAction SilentlyContinue | Where-Object Attached).Count) { Dismount-DiskImage -ImagePath $plain | Out-Null }
    if (Test-FileHeld $Disk) { throw "A virtual disk is still attached or in use, so cleanup stopped before deleting anything: $plain" }
}

function Get-OwnedTree([string]$Path) {
    $root = if ($Path.StartsWith('\\?\')) { $Path } else { '\\?\' + $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    $tree = [pscustomobject]@{ Root = $root; Links = New-Object System.Collections.Generic.List[string]; Files = New-Object System.Collections.Generic.List[string]; Folders = New-Object System.Collections.Generic.List[string] }
    try { $attributes = [IO.File]::GetAttributes($root) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $tree }
    $pending = New-Object System.Collections.Generic.Stack[object]
    $pending.Push(@($root, $attributes))
    while ($pending.Count) {
        $entry, $attributes = $pending.Pop()
        if (Test-Link $entry $attributes) { $tree.Links.Add($entry); continue }
        if (-not ($attributes -band [IO.FileAttributes]::Directory)) { $tree.Files.Add($entry); continue }
        $tree.Folders.Add($entry)
        foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($entry)) { $pending.Push(@($child, [IO.File]::GetAttributes($child))) }
    }
    return $tree
}

function Remove-OwnedTree([string]$Path) {
    Add-OwnedTreeType
    $tree = Get-OwnedTree $Path
    foreach ($link in $tree.Links) { Dismount-OwnedVolume $link }
    foreach ($file in $tree.Files) { if ($file -match '\.vhdx?$') { Dismount-OwnedDisk $file } }
    foreach ($link in $tree.Links) { if ([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($link, $false) } else { [IO.File]::Delete($link) } }
    $order = { $name = [IO.Path]::GetFileName($_); if ($name -eq 'ready') { 0 } elseif ($name -match '^(mark\.json|build-mark\.json|builder-mark|canary-mark\.json)$') { 3 } elseif ($name -match '^(use\.)?lock$') { 2 } else { 1 } }
    foreach ($file in @($tree.Files | Sort-Object $order)) { [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal); [IO.File]::Delete($file) }
    for ($index = $tree.Folders.Count - 1; $index -ge 0; $index--) { [IO.File]::SetAttributes($tree.Folders[$index], [IO.FileAttributes]::Directory); [IO.Directory]::Delete($tree.Folders[$index], $false) }
    if ([IO.Directory]::Exists($tree.Root) -or [IO.File]::Exists($tree.Root)) { throw "Cleanup left $Path on disk." }
}

function Expand-PlainArchive([string]$Archive, [string]$Destination) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
    Assert-NoLinkAbove $Destination
    if (Test-Path -LiteralPath $Destination) { throw "The results folder already exists: $Destination" }
    $device = '^(con|prn|aux|nul|com[0-9\u00b9\u00b2\u00b3]|lpt[0-9\u00b9\u00b2\u00b3]|conin\$|conout\$|clock\$)$'
    $budget = 2GB
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        if ($zip.Entries.Count -gt 65536) { throw 'Refusing results with more than 65,536 entries.' }
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $parents = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $plan = foreach ($entry in $zip.Entries) {
            $parts = $entry.FullName -split '[\\/]'
            $folder = $entry.FullName -match '[\\/]$'
            if ($folder) { $parts = $parts[0..($parts.Count - 2)] }
            $kind = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if (($entry.ExternalAttributes -band 0x400) -or $kind -notin 0, 0x4000, 0x8000) { throw "Refusing a link in the results: $($entry.FullName)" }
            foreach ($part in $parts) {
                if ($part -in '', '.', '..' -or $part -match '[\x00-\x1f<>:"|?*]' -or $part -match '[. ]$' -or ($part -split '\.')[0].TrimEnd(' ') -match $device) { throw "Refusing an unsafe name in the results: $($entry.FullName)" }
            }
            $relative = $parts -join '\'
            if (-not $seen.Add($relative)) { throw "Refusing a repeated name in the results: $($entry.FullName)" }
            for ($index = 1; $index -lt $parts.Count; $index++) { [void]$parents.Add($parts[0..($index - 1)] -join '\') }
            $budget -= $entry.Length
            if ($budget -lt 0) { throw 'Refusing results larger than the size limit.' }
            [pscustomobject]@{ Entry = $entry; Relative = $relative; Folder = $folder }
        }
        foreach ($item in @($plan)) { if (-not $item.Folder -and $parents.Contains($item.Relative)) { throw "Refusing a name that is both a file and a folder in the results: $($item.Relative)" } }
        [void][IO.Directory]::CreateDirectory('\\?\' + $Destination)
        try {
            foreach ($item in @($plan)) {
                $target = '\\?\' + (Join-Path $Destination $item.Relative)
                if ($item.Folder) { [void][IO.Directory]::CreateDirectory($target); continue }
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                $output = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                $source = $item.Entry.Open()
                try {
                    $buffer = New-Object byte[] 81920
                    $left = $item.Entry.Length
                    while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $left -= $read
                        if ($left -lt 0) { throw "Refusing an entry longer than it declares: $($item.Relative)" }
                        $output.Write($buffer, 0, $read)
                    }
                } finally { $source.Dispose(); $output.Dispose() }
            }
        } catch { Remove-OwnedTree $Destination; throw }
    } finally { $zip.Dispose() }
}

function Copy-BoundedFromSession($Session, [string]$Remote, [string]$Local, [long]$Limit = 2GB) {
    $length = [long](Invoke-Command -Session $Session -ArgumentList $Remote -ScriptBlock { param($Remote) ([IO.FileInfo]$Remote).Length })
    if ($length -gt $Limit) { throw "Refusing $length bytes from the VM; the limit is $Limit." }
    $output = [IO.File]::Open($Local, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $offset = 0L
        while ($offset -lt $length) {
            $chunk = [byte[]](Invoke-Command -Session $Session -ArgumentList $Remote, $offset, ([math]::Min(4MB, $length - $offset)) -ScriptBlock {
                param($Remote, [long]$Offset, [int]$Count)
                $file = [IO.File]::OpenRead($Remote)
                try { [void]$file.Seek($Offset, 'Begin'); $bytes = New-Object byte[] $Count; $read = $file.Read($bytes, 0, $Count); [Array]::Resize([ref]$bytes, $read); , $bytes } finally { $file.Dispose() }
            })
            if (-not $chunk.Length -or $offset + $chunk.Length -gt $length) { throw "The VM's file changed size while it was copied: $Remote" }
            $output.Write($chunk, 0, $chunk.Length)
            $offset += $chunk.Length
        }
    } finally { $output.Dispose() }
}

function Get-GuestCredential([string]$Base) {
    Add-Type -AssemblyName System.Security
    $secret = New-Object Security.SecureString
    foreach ($character in [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes((Join-Path $Base 'guest.key')), $null, 'LocalMachine')).ToCharArray()) { $secret.AppendChar($character) }
    New-Object Management.Automation.PSCredential('ValidationGuest', $secret)
}

function Get-ValidationSessionVm([string]$CacheRoot, [string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9-]{1,40}$') { throw "Not a validation VM session name: $Name" }
    $folder = Join-Path $CacheRoot "sessions\$Name"
    $mark = Get-Content -LiteralPath (Join-Path $folder 'mark.json') -Raw | ConvertFrom-Json
    [pscustomobject]@{ Folder = $folder; Base = $mark.base; Vm = Get-MarkedVm $folder $mark.token }
}

function Stop-ValidationSession([string]$CacheRoot, [string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9-]{1,40}$') { throw "Not a validation VM session name: $Name" }
    $folder = Join-Path $CacheRoot "sessions\$Name"
    if (-not (Test-Path -LiteralPath (Join-Path $folder 'mark.json'))) { return }
    $null = Assert-ShadowRoom $folder @($folder) "Stopping validation VM session $Name"
    foreach ($vm in (Get-ValidationSessionVm $CacheRoot $Name).Vm) { Stop-VM -VM $vm -TurnOff -Force; Remove-VM -VM $vm -Force }
    if ((Get-ValidationSessionVm $CacheRoot $Name).Vm.Count) { throw "The validation VM of session $Name is still there, so its folder is kept." }
    Remove-OwnedTree $folder
    Write-Host "Validation VM session removed: $Name"
}

function Remove-IdleValidationSessions([string]$CacheRoot) {
    $sessions = Join-Path $CacheRoot 'sessions'
    if (-not (Test-Path -LiteralPath $sessions)) { return }
    foreach ($old in Get-ChildItem -LiteralPath $sessions -Directory -Force) {
        $mark = Join-Path $old.FullName 'mark.json'
        if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $mark) -or (Get-Item -LiteralPath $mark).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddMinutes(-60) -or (Test-FileHeld (Join-Path $old.FullName 'use.lock'))) { continue }
        Write-Host "Removing validation VM session $($old.Name): unused for more than an hour and no command is using it"
        Stop-ValidationSession $CacheRoot $old.Name
    }
}

function Enter-ValidationSession([string]$Name) {
    $found = Get-ValidationSessionVm (Join-Path $env:ProgramData 'RooIndustriesValidationVm') $Name
    if ($found.Vm.Count -ne 1 -or $found.Vm[0].State -ne 'Running') { throw "No running validation VM session named $Name; start one with windows_ssh.py vm-start." }
    $null = Assert-ShadowRoom $found.Folder @($found.Folder) 'This command in the validation VM session'
    $script:SessionUse = [IO.File]::Open((Join-Path $found.Folder 'use.lock'), 'OpenOrCreate', 'ReadWrite', 'ReadWrite')
    [IO.File]::SetLastWriteTimeUtc((Join-Path $found.Folder 'mark.json'), [DateTime]::UtcNow)
    New-PSSession -VMId $found.Vm[0].Id -Credential (Get-GuestCredential $found.Base)
}

function Exit-ValidationSession($Session) {
    Remove-PSSession -Session $Session
    if ($script:SessionUse) { [IO.File]::SetLastWriteTimeUtc((Join-Path (Split-Path -Parent $script:SessionUse.Name) 'mark.json'), [DateTime]::UtcNow); $script:SessionUse.Dispose(); $script:SessionUse = $null }
}

function Invoke-InValidationSession([string]$Name, [string]$Packed) {
    $session = Enter-ValidationSession $Name
    try {
        $stream = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(, [Convert]::FromBase64String($Packed))), [IO.Compression.CompressionMode]::Decompress)
        $text = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd()
        $code = 1
        Invoke-Command -Session $session -ArgumentList $text -ScriptBlock {
            param([string]$Text)
            $file = Join-Path ([IO.Path]::GetTempPath()) ('relay-' + [Guid]::NewGuid().ToString('N') + '.ps1')
            [IO.File]::WriteAllText($file, $Text, (New-Object Text.UTF8Encoding($true)))
            try { & powershell.exe -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { [string]$_ }; 'RooIndustriesRelayExit=' + $LASTEXITCODE } finally { [IO.File]::Delete($file) }
        } | ForEach-Object { if ($_ -match '^RooIndustriesRelayExit=(-?\d+)$') { $code = [int]$Matches[1] } else { $_ } }
        exit $code
    } finally { Exit-ValidationSession $session }
}

function Copy-IntoValidationSession([string]$Name, [string]$Transfer, [string]$Remote) {
    $session = Enter-ValidationSession $Name
    try {
        if ((Get-OwnedTree $Transfer).Links.Count) { throw "Refusing to copy a folder that holds a link into the validation VM: $Transfer" }
        $item = @(Get-ChildItem -LiteralPath $Transfer -Force)[0]
        Invoke-Command -Session $session -ArgumentList $Remote -ScriptBlock { param($Remote) [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Remote.Replace('/', '\'))) }
        Copy-Item -ToSession $session -LiteralPath $item.FullName -Destination $Remote.Replace('/', '\') -Recurse
    } finally { Exit-ValidationSession $session }
}

function Copy-FromValidationSession([string]$Name, [string]$Remote, [string]$Transfer) {
    $session = Enter-ValidationSession $Name
    try {
        $packed = Invoke-Command -Session $session -ArgumentList $Remote -ScriptBlock {
            param($Remote)
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            $path = $Remote.Replace('/', '\').TrimEnd('\')
            $zip = Join-Path ([IO.Path]::GetTempPath()) ('relay-' + [Guid]::NewGuid().ToString('N') + '.zip')
            if (Test-Path -LiteralPath $path -PathType Container) { [IO.Compression.ZipFile]::CreateFromDirectory($path, $zip, [IO.Compression.CompressionLevel]::Fastest, $true) }
            else { $archive = [IO.Compression.ZipFile]::Open($zip, 'Create'); try { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $path, [IO.Path]::GetFileName($path)) } finally { $archive.Dispose() } }
            $zip
        }
        [void][IO.Directory]::CreateDirectory($Transfer)
        try { Copy-BoundedFromSession $session $packed (Join-Path $Transfer 'relay.zip') }
        finally { Invoke-Command -Session $session -ArgumentList $packed -ScriptBlock { param($Packed) [IO.File]::Delete($Packed) } }
        Expand-PlainArchive (Join-Path $Transfer 'relay.zip') (Join-Path $Transfer 'out')
    } finally { Exit-ValidationSession $session }
}

function Assert-RoomForVm([string]$Folder, [string]$Base) {
    Add-OwnedTreeType
    $need = (Get-VHD -Path (Join-Path $Base 'base.vhdx')).Size
    $free = [RooIndustriesOwnedTree]::FreeBytes($Folder)
    if ($free -lt $need) { throw ('A validation VM''s disk can grow to {0:N0} GB and the drive of {1} has {2:N0} GB free, so the VM does not start. Free up space there, or pass -CacheRoot on a drive with room.' -f ($need / 1GB), $Folder, ($free / 1GB)) }
}

function Add-HardwareJobType {
    if ('RooIndustriesHardwareJob' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class RooIndustriesHardwareJob {
    [StructLayout(LayoutKind.Sequential)] struct SecurityAttributes { public int Length; public IntPtr Descriptor; public bool Inherit; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObjectW(ref SecurityAttributes security, string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenJobObjectW(uint access, bool inherit, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int kind, byte[] information, int length);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    public static IntPtr Enter(string name, bool join) {
        var owners = new System.Security.AccessControl.RawSecurityDescriptor("D:P(A;;GA;;;SY)(A;;GA;;;BA)");
        byte[] descriptor = new byte[owners.BinaryLength];
        owners.GetBinaryForm(descriptor, 0);
        GCHandle pinned = GCHandle.Alloc(descriptor, GCHandleType.Pinned);
        IntPtr job; int code;
        try {
            var security = new SecurityAttributes { Length = Marshal.SizeOf(typeof(SecurityAttributes)), Descriptor = pinned.AddrOfPinnedObject() };
            job = CreateJobObjectW(ref security, name);
            code = Marshal.GetLastWin32Error();
        } finally { pinned.Free(); }
        if (job == IntPtr.Zero) throw new Win32Exception(code);
        if (code == 183) { CloseHandle(job); throw new InvalidOperationException("Another object already has the hardware run's name."); }
        byte[] limits = new byte[IntPtr.Size == 8 ? 144 : 112];
        BitConverter.GetBytes(0x2000).CopyTo(limits, 16);
        if (!SetInformationJobObject(job, 9, limits, limits.Length) || join && !AssignProcessToJobObject(job, GetCurrentProcess())) { code = Marshal.GetLastWin32Error(); CloseHandle(job); throw new Win32Exception(code); }
        return job;
    }
    public static void Join(string name) {
        IntPtr job = OpenJobObjectW(0x5, false, name);
        if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), name);
        try { if (!AssignProcessToJobObject(job, GetCurrentProcess())) throw new Win32Exception(Marshal.GetLastWin32Error(), name); } finally { CloseHandle(job); }
    }
    public static bool Close(IntPtr job) { return CloseHandle(job); }
    public static bool Holds(string name) {
        IntPtr job = OpenJobObjectW(0x4, false, name);
        if (job == IntPtr.Zero) return false;
        try { bool inside; return IsProcessInJob(GetCurrentProcess(), job, out inside) && inside; } finally { CloseHandle(job); }
    }
}
'@
}

function Test-HardwareRun {
    if ($env:ROO_INDUSTRIES_HARDWARE_JOB -notmatch '^Global\\RooIndustriesHardwareRun-[0-9a-f]{32}$') { return $false }
    Add-HardwareJobType
    return [RooIndustriesHardwareJob]::Holds($env:ROO_INDUSTRIES_HARDWARE_JOB)
}

function Assert-HardwareReady {
    $vms = @(if (Get-Command Get-VM -ErrorAction SilentlyContinue) { Get-VM -Name 'RooIndustriesValidation*' | Where-Object State -ne 'Off' })
    if ($vms.Count) {
        $how = foreach ($vm in $vms) {
            if ($vm.Name -match '^RooIndustriesValidation-(session-[0-9a-f]{12})$') { "$($vm.Name): a windows_ssh.py session; remove it with tools\validation\SandboxVm\Invoke-IsolatedValidation.ps1 -StopSession $($Matches[1]), or the next validation run or image build removes it after an hour unused" }
            elseif ($vm.Name -like 'RooIndustriesValidationBuild-*') { "$($vm.Name): the image builder's; the next validation run or image build removes it once that build is gone" }
            else { "$($vm.Name): a validation run's; the next validation run or image build removes it once that run is gone" }
        }
        throw ("A validation VM is running, so this PC is not as its users have it. " + ($how -join '; '))
    }
    Exit-BuildLock (Enter-BuildLock)
}

function Enter-HardwareRun([ValidatePattern('^Global\\RooIndustriesHardwareRun-[0-9a-f]{32}$')][string]$Name = ('Global\RooIndustriesHardwareRun-' + [Guid]::NewGuid().ToString('N')), [switch]$Join) {
    Assert-HardwareReady
    Add-HardwareJobType
    $script:HardwareJob = [RooIndustriesHardwareJob]::Enter($Name, $Join)
    if ($Join) { $env:ROO_INDUSTRIES_HARDWARE_JOB = $Name; $env:MSBUILDDISABLENODEREUSE = '1' }
}

function Join-HardwareRun([string]$Name) {
    Add-HardwareJobType
    [RooIndustriesHardwareJob]::Join($Name)
    $env:ROO_INDUSTRIES_HARDWARE_JOB = $Name
    $env:MSBUILDDISABLENODEREUSE = '1'
}

function Get-ShadowCopyNames($Copies) {
    $points = @(Get-CimInstance -Namespace root/default -ClassName SystemRestore -ErrorAction SilentlyContinue)
    foreach ($copy in @($Copies | Sort-Object InstallDate)) {
        $point = @($points | Where-Object { [math]::Abs(([Management.ManagementDateTimeConverter]::ToDateTime($_.CreationTime) - $copy.InstallDate).TotalMinutes) -lt 5 })
        '{0} of {1:yyyy-MM-dd HH:mm}{2}' -f $copy.ID, $copy.InstallDate, $(if ($point.Count) { " (restore point $($point[0].SequenceNumber), $($point[0].Description))" })
    }
}

function Get-PointInTimeCopyIds {
    try {
        $list = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR\Snapshots')
        if (-not $list) { return }
        try { $entries = @(foreach ($name in $list.GetSubKeyNames()) { $entry = $list.OpenSubKey($name); try { [pscustomobject]@{ Name = $name; Kind = $entry.GetValueKind('Id'); Id = $entry.GetValue('Id') } } finally { $entry.Dispose() } }) } finally { $list.Dispose() }
    } catch { return }
    if (@($entries | Where-Object { $_.Name -notmatch '^\{[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}\}$' -or $_.Kind -ne 'String' -or $_.Id -ne $_.Name }).Count) { return }
    $entries.Name
}

function Assert-ShadowRoom([string]$OnVolume, [string[]]$Folders, [string]$Doing) {
    Add-OwnedTreeType
    $files = @(foreach ($folder in $Folders) { (Get-OwnedTree $folder).Files })
    if (-not $files.Count) { return }
    $mount = [RooIndustriesOwnedTree]::VolumePath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OnVolume))
    $volume = Get-CimInstance Win32_Volume | Where-Object Name -eq $mount
    $copies = @(Get-CimInstance Win32_ShadowCopy | Where-Object VolumeName -eq $volume.DeviceID)
    if (-not $copies.Count) { return }
    $held = [RooIndustriesOwnedTree]::HeldBlocks([string[]]@($copies | ForEach-Object DeviceObject), [string[]]$files, [int]$volume.BlockSize)
    $storage = Get-CimInstance Win32_ShadowStorage | Where-Object { $_.Volume.DeviceID -eq $volume.DeviceID }
    $room = [math]::Min([decimal]$storage.MaxSpace - $storage.UsedSpace, [decimal][RooIndustriesOwnedTree]::FreeBytes($storage.DiffVolume.DeviceID) + $storage.AllocatedSpace - $storage.UsedSpace)
    if ($held -gt 0 -and $held -gt $room) {
        $listed = @(Get-PointInTimeCopyIds)
        if (-not @($copies | Where-Object { $_.ID -notin $listed }).Count) {
            Write-Host ('{0} goes ahead: the shadow copies of {1} that hold {2:N2} GB of the validation files it deletes or rewrites are all point-in-time restore copies, and its shadow storage has {3:N2} GB of room, so Windows may drop these copies, oldest first: {4}.' -f $Doing, $mount, ($held / 1GB), ($room / 1GB), ((Get-ShadowCopyNames $copies) -join '; '))
            return $copies.ID
        }
        throw ('{0} would delete or rewrite {1:N2} GB of validation files that shadow copies of {2} still hold, and its shadow storage has {3:N2} GB of room, so Windows could delete these shadow copies, oldest first: {4}. Nothing was changed. Run it again once they are gone, or pass -CacheRoot on a drive without shadow copies.' -f $Doing, ($held / 1GB), $mount, ($room / 1GB), ((Get-ShadowCopyNames $copies) -join '; '))
    }
}

function Assert-ShadowCopiesKept($Before, [string]$Doing) {
    $now = @(Get-CimInstance Win32_ShadowCopy | ForEach-Object ID)
    $gone = @($Before | Where-Object { $_.ID -notin $now })
    if ($gone.Count) { throw ('Shadow copies were deleted while {0}: {1}.' -f $Doing, ((Get-ShadowCopyNames $gone) -join '; ')) }
}
