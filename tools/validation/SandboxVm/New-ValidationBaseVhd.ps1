param([string]$CacheRoot = '')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PATH = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ';' + $env:PATH
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not $CacheRoot) { $CacheRoot = Join-Path $env:ProgramData 'RooIndustriesValidationVm' }
function Step([string]$Text) { Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Text) }

Assert-ValidationVmHost
$nt = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$requirements = @((Join-Path $PSScriptRoot 'requirements.txt'), (Join-Path $PSScriptRoot '..\requirements.txt') | Where-Object { Test-Path -LiteralPath $_ })[0]
$recipe = (Get-FileHash -LiteralPath $PSCommandPath, (Join-Path $PSScriptRoot 'validation-guest-init.ps1'), (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1'), $requirements -Algorithm SHA256 | ForEach-Object Hash) -join ''
$build = '{0}.{1}-{2}' -f $nt.CurrentBuildNumber, $nt.UBR, [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($recipe))).Replace('-', '').Substring(0, 8).ToLowerInvariant()
$baseRoot = Join-Path $CacheRoot 'base'
$target = Join-Path $baseRoot $build
$building = Enter-BuildLock
try {
$copiesBefore = @(Get-CimInstance Win32_ShadowCopy)
New-ValidationCache $CacheRoot
$built = Test-Path -LiteralPath (Join-Path $target 'ready')
$images = @(if (Test-Path -LiteralPath $baseRoot) { Get-ChildItem -LiteralPath $baseRoot -Directory -Force | Where-Object { -not $built -or $_.Name -ne $build } | ForEach-Object FullName })
$mayDrop = @(Assert-ShadowRoom $CacheRoot (@(Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*' | ForEach-Object FullName) + @((Join-Path $CacheRoot 'runs'), (Join-Path $CacheRoot 'sessions')) + $images) 'The image builder')
$removed = @(Remove-DeadBuilds $CacheRoot)
Remove-DeadRuns $CacheRoot
Remove-IdleValidationSessions $CacheRoot
$copiesBefore = @($copiesBefore | Where-Object { $_.ID -notin $removed -and $_.ID -notin $mayDrop })
New-OwnedFolder $baseRoot
foreach ($old in $images) {
    if (-not (Test-Path -LiteralPath (Join-Path $old 'builder-mark')) -and @(Get-ChildItem -LiteralPath $old -Force).Count) { continue }
    try { Dismount-OwnedDisk (Join-Path $old 'base.vhdx') } catch { Step "Leaving an earlier image in place while a VM uses it; a later build or run start removes it once it is free: $old ($($_.Exception.Message))"; continue }
    Step "Removing an earlier image: $old"
    Remove-OwnedTree $old
}
if ($built) { return $target }
if (Test-Path -LiteralPath $target) { throw "An unfinished image folder is still in use, so it is in the way: $target" }
New-OwnedFolder $target
Set-Content -LiteralPath (Join-Path $target 'builder-mark') -Value $build
$work = Join-Path $CacheRoot ('work-' + [Guid]::NewGuid().ToString('N'))
New-OwnedFolder $work
$buildMark = @{ token = [Guid]::NewGuid().ToString('N'); shadows = @() }
$buildMark | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'build-mark.json')
$h = 'RooIndustriesVm-' + $buildMark.token + '-'
$vhd = Join-Path $target 'base.vhdx'
$snap = Join-Path $work 'snap'
$wim = Join-Path $work 'os.wim'
$hives = Join-Path $work 'hives'
$listing = New-Object System.Collections.Generic.List[string]
$failed = New-Object System.Collections.Generic.List[string]
function Check([string]$Name, [bool]$Pass, [string]$Detail) {
    $listing.Add(('CHECK {0} {1} {2}' -f $(if ($Pass) { 'PASS' } else { 'FAIL' }), $Name, $Detail))
    if (-not $Pass) { $failed.Add($Name) }
}
$unreadable = New-Object System.Collections.Generic.List[string]
function Get-ImageFiles([string]$Root) {
    if (-not (Test-Path -LiteralPath $Root)) { return }
    $stack = New-Object System.Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $Root))
    while ($stack.Count) {
        $folder = $stack.Pop()
        try { $children = $folder.GetFileSystemInfos() } catch { $unreadable.Add($folder.FullName.Substring(2)); continue }
        foreach ($child in $children) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($child -is [IO.DirectoryInfo]) { $stack.Push($child) } else { $child }
        }
    }
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
public static class RooIndustriesOfflineHive {
    [DllImport("ntdll.dll")] static extern int RtlAdjustPrivilege(int privilege, bool enable, bool thread, out bool previous);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegCreateKeyEx(IntPtr key, string subKey, int reserved, string cls, int options, int access, IntPtr security, out IntPtr result, out int disposition);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegQueryValueEx(SafeRegistryHandle key, string name, IntPtr reserved, out int type, IntPtr data, ref int size);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegSaveKeyEx(SafeRegistryHandle key, string file, IntPtr security, int flags);
    [DllImport("ntdll.dll")] static extern int NtDeleteKey(SafeRegistryHandle key);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);
    static readonly int[] HashEntries = { 0x9C, 0xA8, 0xB4, 0xC0 };
    public static void Enable() { bool previous; RtlAdjustPrivilege(17, true, false, out previous); RtlAdjustPrivilege(18, true, false, out previous); }
    public static RegistryKey Open(string path) {
        IntPtr handle; int disposition;
        int code = RegCreateKeyEx(new IntPtr(unchecked((int)0x80000002)), path, 0, null, 12, 0, IntPtr.Zero, out handle, out disposition);
        if (code != 0) throw new System.ComponentModel.Win32Exception(code, path);
        return RegistryKey.FromHandle(new SafeRegistryHandle(handle, true));
    }
    public static void Delete(string path) {
        using (RegistryKey key = Open(path)) {
            foreach (string child in key.GetSubKeyNames()) Delete(path + "\\" + child);
            int status = NtDeleteKey(key.Handle);
            if (status != 0) throw new InvalidOperationException("Could not delete " + path + ": 0x" + status.ToString("X8"));
        }
    }
    public static void Save(string path, string file) {
        using (RegistryKey key = Open(path)) { int code = RegSaveKeyEx(key.Handle, file, IntPtr.Zero, 2); if (code != 0) throw new System.ComponentModel.Win32Exception(code, file); }
    }
    public static int[] Users(string sam) {
        var rids = new List<int>();
        using (RegistryKey users = Open(sam + "\\SAM\\Domains\\Account\\Users"))
            foreach (string name in users.GetSubKeyNames()) if (name != "Names") rids.Add(Convert.ToInt32(name, 16));
        return rids.ToArray();
    }
    public static int HashBytes(string sam, int rid) {
        using (RegistryKey user = Open(sam + "\\SAM\\Domains\\Account\\Users\\" + rid.ToString("X8"))) {
            byte[] v = (byte[])user.GetValue("V");
            int total = 0;
            foreach (int entry in HashEntries) total += BitConverter.ToInt32(v, entry + 4);
            return total;
        }
    }
    public static int ScrubUsers(string sam) {
        string users = sam + "\\SAM\\Domains\\Account\\Users";
        int removed = 0;
        foreach (int rid in Users(sam)) {
            string path = users + "\\" + rid.ToString("X8");
            if (rid >= 1000) { Delete(path); removed++; continue; }
            using (RegistryKey user = Open(path)) {
                foreach (string value in user.GetValueNames()) if (value != "F" && value != "V") user.DeleteValue(value);
                byte[] v = (byte[])user.GetValue("V");
                foreach (int entry in HashEntries) {
                    int offset = BitConverter.ToInt32(v, entry) + 0xCC, length = BitConverter.ToInt32(v, entry + 4);
                    if (length > 0) Array.Clear(v, offset, Math.Min(length, v.Length - offset));
                    Array.Clear(v, entry + 4, 4);
                }
                user.SetValue("V", v, RegistryValueKind.Binary);
                byte[] f = (byte[])user.GetValue("F");
                f[0x38] |= 1;
                user.SetValue("F", f, RegistryValueKind.Binary);
            }
        }
        using (RegistryKey names = Open(users + "\\Names"))
            foreach (string name in names.GetSubKeyNames()) {
                int type, size = 0;
                using (RegistryKey entry = Open(users + "\\Names\\" + name)) RegQueryValueEx(entry.Handle, "", IntPtr.Zero, out type, IntPtr.Zero, ref size);
                if (type >= 1000) Delete(users + "\\Names\\" + name);
            }
        return removed;
    }
    public static int ClearSubKeys(string path) {
        int count = 0;
        using (RegistryKey key = Open(path)) foreach (string child in key.GetSubKeyNames()) { Delete(path + "\\" + child); count++; }
        return count;
    }
    public static int ClearValues(string path, string keep) {
        int count = 0;
        using (RegistryKey key = Open(path)) foreach (string value in key.GetValueNames()) if (value != keep) { key.DeleteValue(value); count++; }
        return count;
    }
    public static void SetOwnerAndAccess(string path, string sddl) {
        var descriptor = new System.Security.AccessControl.RawSecurityDescriptor(sddl);
        byte[] bytes = new byte[descriptor.BinaryLength];
        descriptor.GetBinaryForm(bytes, 0);
        using (SafeFileHandle handle = CreateFileW(path, 0xC0000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            if (handle.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), path);
            if (!SetKernelObjectSecurity(handle, 5, bytes)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), path);
        }
    }
    public static string[] SubKeys(string path) { using (RegistryKey key = Open(path)) return key.GetSubKeyNames(); }
    public static int SubKeyCount(string path) { using (RegistryKey key = Open(path)) return key.SubKeyCount; }
    public static int ValueCount(string path) { using (RegistryKey key = Open(path)) return key.ValueCount; }
    public static object Value(string path, string name) { using (RegistryKey key = Read(path, 4)) return key == null ? null : key.GetValue(name); }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegOpenKeyEx(IntPtr key, string subKey, int options, int access, out IntPtr result);
    static RegistryKey Read(string path, int options) {
        IntPtr handle; int code = RegOpenKeyEx(new IntPtr(unchecked((int)0x80000002)), path, options, 0x20019, out handle);
        if (code != 0 && code != 2) throw new System.ComponentModel.Win32Exception(code, path);
        return code == 2 ? null : RegistryKey.FromHandle(new SafeRegistryHandle(handle, true));
    }
    static RegistryKey Real(string path) {
        string at = null; RegistryKey key = null;
        foreach (string part in path.Split('\\')) {
            if (key != null) key.Dispose();
            at = at == null ? part : at + "\\" + part;
            key = Read(at, 12);
            if (key == null) return null;
            if (Array.IndexOf(key.GetValueNames(), "SymbolicLinkValue") >= 0) { key.Dispose(); return null; }
        }
        return key;
    }
    public static string[] Keys(string path) { using (RegistryKey key = Real(path)) return key == null ? new string[0] : key.GetSubKeyNames(); }
    public static string[] Values(string path) { using (RegistryKey key = Real(path)) return key == null ? new string[0] : key.GetValueNames(); }
    public static bool Exists(string path) { using (RegistryKey key = Real(path)) return key != null; }
    public static void DeleteValue(string path, string name) { using (RegistryKey key = Open(path)) key.DeleteValue(name); }
}
public static class RooIndustriesImageFiles {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle handle, [Out] uint[] info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr FindFirstFileNameW(string path, uint flags, ref uint length, System.Text.StringBuilder name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool FindNextFileNameW(IntPtr find, ref uint length, System.Text.StringBuilder name);
    [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr find);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetFileInformationByHandle(SafeFileHandle handle, int type, ref uint info, int size);
    static bool InStore(string path) {
        uint length = 32768; var name = new System.Text.StringBuilder(32768);
        IntPtr find = FindFirstFileNameW(path, 0, ref length, name);
        if (find == new IntPtr(-1)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), path);
        try {
            do { if (name.ToString().StartsWith(@"\Windows\WinSxS\", StringComparison.OrdinalIgnoreCase)) return true; length = 32768; } while (FindNextFileNameW(find, ref length, name));
            if (Marshal.GetLastWin32Error() != 38) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), path);
        } finally { FindClose(find); }
        return false;
    }
    public static List<string> Scan(string root, string[] skip, Dictionary<string, int> others, List<string> unreadable) {
        var found = new List<string>();
        var skipped = new HashSet<string>(skip, StringComparer.OrdinalIgnoreCase);
        var pending = new Stack<System.IO.DirectoryInfo>();
        pending.Push(new System.IO.DirectoryInfo(root));
        byte[] head = new byte[64]; uint[] info = new uint[13];
        while (pending.Count > 0) {
            System.IO.DirectoryInfo folder = pending.Pop();
            System.IO.FileSystemInfo[] children;
            try { children = folder.GetFileSystemInfos(); } catch (Exception) { unreadable.Add(folder.FullName.Substring(2)); continue; }
            foreach (System.IO.FileSystemInfo child in children) {
                if ((child.Attributes & System.IO.FileAttributes.ReparsePoint) != 0) continue;
                if (child is System.IO.DirectoryInfo) { if (!skipped.Contains(child.FullName)) pending.Push((System.IO.DirectoryInfo)child); continue; }
                string path = @"\\?\" + child.FullName;
                bool pe = false, store;
                using (SafeFileHandle handle = CreateFileW(path, 0x80000000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                    if (handle.IsInvalid || !GetFileInformationByHandle(handle, info)) { unreadable.Add(child.FullName.Substring(2)); continue; }
                    using (var stream = new System.IO.FileStream(handle, System.IO.FileAccess.Read, 1)) {
                        if (stream.Read(head, 0, 64) == 64 && head[0] == 'M' && head[1] == 'Z' && BitConverter.ToUInt32(head, 0x3C) + 4L <= stream.Length) {
                            stream.Position = BitConverter.ToUInt32(head, 0x3C);
                            pe = stream.Read(head, 0, 4) == 4 && head[0] == 'P' && head[1] == 'E' && head[2] == 0 && head[3] == 0;
                        }
                    }
                    store = info[10] > 1 && InStore(path);
                }
                if (pe && !store) found.Add(child.FullName);
                if (!pe && !store && others != null && child.FullName.Substring(3).StartsWith(@"Windows\", StringComparison.OrdinalIgnoreCase)) {
                    string[] parts = folder.FullName.Substring(3).Split('\\');
                    string group = string.Join(@"\", parts, 0, Math.Min(3, parts.Length));
                    int count; others.TryGetValue(group, out count); others[group] = count + 1;
                }
            }
        }
        return found;
    }
    public static void Delete(string path) {
        using (SafeFileHandle handle = CreateFileW(@"\\?\" + path, 0x10000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            uint flags = 0x13;
            if (handle.IsInvalid || !SetFileInformationByHandle(handle, 21, ref flags, 4)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), path);
        }
    }
}
'@

$shadowId = $null
$mounted = $false
$buildVm = $null
$complete = $false
try {
    Step 'Choosing what the image may hold: the operating system only'
    $exclude = New-Object System.Collections.Generic.List[string]
    $keep = @{
        '' = 'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Users'
        'Program Files' = 'dotnet', 'WindowsPowerShell', 'Common Files', 'Windows NT', 'WindowsApps'
        'Program Files (x86)' = 'Common Files', 'WindowsPowerShell', 'Windows NT'
        'Program Files\Common Files' = 'microsoft shared', 'Services', 'SpeechEngines', 'System'
        'Program Files (x86)\Common Files' = 'microsoft shared', 'Services', 'SpeechEngines', 'System'
        'ProgramData' = 'Microsoft'
        'ProgramData\Microsoft' = 'AppV', 'Crypto', 'Device Stage', 'DeviceSync', 'Diagnosis', 'DiagnosticLogCSP', 'DRM', 'MapData', 'MF', 'NetFramework', 'Network', 'PlayReady', 'Provisioning', 'Search', 'Settings', 'SmsRouter', 'Spectrum', 'Speech_OneCore', 'Storage Health', 'UEV', 'User Account Pictures', 'Vault', 'WDF', 'Windows', 'Windows Defender', 'Windows Defender Advanced Threat Protection', 'Windows NT', 'Windows Security Health', 'WinMSIPC', 'Wlansvc', 'WwanSvc'
        'Users' = 'Default', 'Public'
        'Users\Public' = 'AccountPictures', 'Desktop', 'Documents', 'Downloads', 'Libraries', 'Music', 'Pictures', 'Videos'
        'Windows\System32\Tasks' = 'Microsoft'
        'Windows\System32\Tasks\Microsoft' = 'Windows'
    }
    foreach ($folder in $keep.Keys) {
        $path = $env:SystemDrive + '\' + $folder
        if (-not (Test-Path -LiteralPath $path)) { continue }
        foreach ($item in Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop) {
            if ($item.Name -notin $keep[$folder]) { $exclude.Add(('\' + $folder + '\' + $item.Name).Replace('\\', '\')) }
        }
    }
    $windowsApps = Join-Path $env:SystemDrive 'Program Files\WindowsApps'
    $frameworks = @(Get-AppxPackage -AllUsers | Where-Object { $_.IsFramework -and $_.InstallLocation -and (Split-Path -Parent $_.InstallLocation) -eq $windowsApps } | ForEach-Object { Split-Path -Leaf $_.InstallLocation })
    if (Test-Path -LiteralPath $windowsApps) {
        foreach ($item in Get-ChildItem -LiteralPath $windowsApps -Force -ErrorAction Stop) { if ($item.Name -notin $frameworks) { $exclude.Add('\Program Files\WindowsApps\' + $item.Name) } }
    }
    foreach ($item in Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'ServiceProfiles') -Directory -Force -ErrorAction Stop) { $exclude.Add('\Windows\ServiceProfiles\' + $item.Name + '\AppData\*') }
    foreach ($item in Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users\Public') -Directory -Force -ErrorAction Stop) { $exclude.Add('\Users\Public\' + $item.Name + '\*') }
    $drivers = @(Get-WindowsDriver -Online -ErrorAction Stop)
    foreach ($driver in $drivers) { $exclude.Add((Split-Path -Parent $driver.OriginalFileName).Substring(2)); $exclude.Add('\Windows\INF\' + [IO.Path]::GetFileNameWithoutExtension($driver.Driver) + '.*') }
    $exclude.AddRange([string[]]@(
        '\Windows\System32\config\SAM*', '\Windows\System32\config\SECURITY*', '\Windows\System32\config\SOFTWARE*', '\Windows\System32\config\SYSTEM', '\Windows\System32\config\SYSTEM.*', '\Windows\System32\config\SYSTEM{*', '\Windows\System32\config\RegBack\*',
        '\Windows\System32\config\systemprofile\AppData\*', '\Windows\SysWOW64\config\systemprofile\AppData\*', '\Windows\System32\Microsoft\Protect\*',
        '\Windows\Installer\*', '\Windows\Temp\*', '\Windows\Logs\*', '\Windows\Prefetch\*', '\Windows\SoftwareDistribution\*', '\Windows\Panther\*',
        '\Windows\System32\Sysprep\Panther\*', '\Windows\debug\*', '\Windows\CSC\*', '\Windows\System32\spool\PRINTERS\*', '\Windows\System32\sru\*',
        '\Windows\System32\LogFiles\*', '\Windows\System32\winevt\Logs\*', '\Windows\WinSxS\Temp\*', '\Windows\WinSxS\Backup\*', '\Windows\assembly\NativeImages_*',
        '\ProgramData\Microsoft\Crypto\*', '\ProgramData\Microsoft\Vault\*', '\ProgramData\Microsoft\Wlansvc\*', '\ProgramData\Microsoft\Windows\WER\*',
        '\ProgramData\Microsoft\Diagnosis\*', '\ProgramData\Microsoft\Windows Defender\Scans\*', '\ProgramData\Microsoft\Windows Defender\Support\*', '\ProgramData\Microsoft\Windows Defender\Quarantine\*', '\ProgramData\Microsoft\Search\*', '\ProgramData\Microsoft\VisualStudio\*',
        '\ProgramData\Microsoft\Windows\Containers\*', '\ProgramData\Microsoft\Windows\Hyper-V\*',
        '\Windows\Minidump\*', '\Windows\MEMORY.DMP', '\Windows\LiveKernelReports\*', '\Windows\*.log', '\Windows\inf\*.log', '\Windows\System32\wbem\Logs\*',
        '\Windows\System32\Sysprep\unattend.xml', '\Windows\System32\Sysprep\autounattend.xml', '\ProgramData\Microsoft\IdentityCRL\*', '\Windows\Tasks\*'
    ))
    $config = Join-Path $work 'wimscript.ini'
    Set-Content -LiteralPath $config -Value (@('[ExclusionList]') + $exclude.ToArray()) -Encoding Unicode

    Step "Taking a shadow copy of $env:SystemDrive"
    $shadow = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $env:SystemDrive + '\'; Context = 'ClientAccessible' }
    if ($shadow.ReturnValue -ne 0) { throw "The shadow copy failed: $($shadow.ReturnValue)" }
    $shadowId = $shadow.ShadowID
    $buildMark.shadows = @($shadowId)
    $buildMark | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'build-mark.json')
    $device = (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId }).DeviceObject
    & cmd.exe /c mklink /D $snap ($device + '\') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not open the shadow copy.' }

    Step 'Capturing the operating system image'
    & dism.exe /Capture-Image /ImageFile:$wim /CaptureDir:$snap /Name:RooIndustriesValidation /Compress:none /ConfigFile:$config | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "The image capture failed: $LASTEXITCODE" }
    [void][IO.Directory]::CreateDirectory($hives)
    foreach ($hive in 'SAM', 'SECURITY', 'SOFTWARE', 'SYSTEM') {
        & reg.exe save ('HKLM\' + $hive) (Join-Path $hives $hive) /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not save the $hive hive." }
    }
    Remove-OwnedTree $snap
    Remove-BuildShadow $shadowId
    $shadowId = $null

    Step 'Writing the image to a new virtual disk'
    $need = (Get-Item -LiteralPath $wim).Length + 8GB
    Add-OwnedTreeType
    $free = [RooIndustriesOwnedTree]::FreeBytes($target)
    if ($free -lt $need) { throw ('Writing the image needs about {0:N0} GB free on {1}, and {2:N0} GB are free. Free up space there, or pass -CacheRoot on a drive with room, and run this again.' -f ($need / 1GB), [IO.Path]::GetPathRoot($target), ($free / 1GB)) }
    $size =[math]::Max(64GB, [math]::Ceiling(((Get-Item -LiteralPath $wim).Length * 1.2 + 32GB) / 1GB) * 1GB)
    New-VHD -Path $vhd -SizeBytes $size -Dynamic | Out-Null
    $mounted = $true
    $disk = Mount-VHD -Path $vhd -Passthru | Get-Disk
    Initialize-Disk -Number $disk.Number -PartitionStyle GPT
    $efi = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -AssignDriveLetter
    Format-Volume -Partition $efi -FileSystem FAT32 -Confirm:$false | Out-Null
    New-Partition -DiskNumber $disk.Number -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null
    $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
    Format-Volume -Partition $os -FileSystem NTFS -NewFileSystemLabel ValidationGuest -Confirm:$false | Out-Null
    $s = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $efi.PartitionNumber).DriveLetter + ':'
    $v = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter + ':'
    $apply = $v + '\'
    & dism.exe /Apply-Image /ImageFile:$wim /Index:1 /ApplyDir:$apply | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Applying the image failed: $LASTEXITCODE" }
    [RooIndustriesOfflineHive]::Enable()
    [RooIndustriesOfflineHive]::SetOwnerAndAccess($apply, (Get-Acl -LiteralPath ($env:SystemDrive + '\')).GetSecurityDescriptorSddlForm('Owner, Access'))
    foreach ($folder in 'Windows\System32\Microsoft\Protect', 'ProgramData\Microsoft\Crypto', 'ProgramData\Microsoft\Vault', 'ProgramData\Microsoft\Wlansvc', 'Windows\Panther', 'Windows\System32\config\systemprofile\AppData\Local\Microsoft\Credentials') {
        $before = $unreadable.Count
        $count = @(Get-ImageFiles (Join-Path $v $folder)).Count
        Check ('copied-from-pc-' + ($folder -replace '\\', '-')) ($count -eq 0 -and $unreadable.Count -eq $before) "$count files copied from the PC; unreadable: $($unreadable.Count - $before)"
    }
    Remove-OwnedTree $wim
    $public = @(Get-ChildItem -LiteralPath (Join-Path $v 'Users\Public') -Force | Where-Object { $_.Name -notin $keep['Users\Public'] -or -not $_.PSIsContainer }) + @(Get-ImageFiles (Join-Path $v 'Users\Public'))
    Check 'public-folder' ($public.Count -eq 0) ('Users\Public holds only the standard folders, empty; anything else: ' + $(if ($public.Count) { ($public | ForEach-Object Name) -join ', ' } else { 'none' }))
    $tasks = @(Get-ImageFiles (Join-Path $v 'Windows\System32\Tasks') | Where-Object { $_.FullName -notlike ($v + '\Windows\System32\Tasks\Microsoft\Windows\*') })
    Check 'task-files' ($tasks.Count -eq 0) ('only Windows'' own scheduled task files; others: ' + $(if ($tasks.Count) { ($tasks | ForEach-Object Name) -join ', ' } else { 'none' }))
    $driversLeft = @($drivers | Where-Object { (Test-Path -LiteralPath ($v + (Split-Path -Parent $_.OriginalFileName).Substring(2))) -or (Test-Path -LiteralPath ($v + '\Windows\INF\' + $_.Driver)) })
    Check 'driver-packages' ($driversLeft.Count -eq 0) ("left out this PC's $($drivers.Count) driver packages from other publishers; left in: " + $(if ($driversLeft.Count) { ($driversLeft | ForEach-Object Driver) -join ', ' } else { 'none' }))
    $packages = @(Get-ChildItem -LiteralPath (Join-Path $v 'Program Files\WindowsApps') -Force -ErrorAction SilentlyContinue | ForEach-Object Name)
    Check 'framework-packages' ((@($packages | Sort-Object) -join '|') -eq (@($frameworks | Sort-Object) -join '|')) ("$($packages.Count) of this PC's $($frameworks.Count) framework packages, and nothing else, under Program Files\WindowsApps")
    foreach ($folder in 'Windows\Temp', 'Windows\Logs', 'Windows\Installer', 'Windows\System32\winevt\Logs', 'Windows\System32\config\systemprofile\AppData\Local\Temp', 'Windows\System32\config\systemprofile\AppData\Roaming', 'Windows\ServiceProfiles\LocalService\AppData\Local\Temp', 'Windows\ServiceProfiles\NetworkService\AppData\Local\Temp') {
        [void][IO.Directory]::CreateDirectory((Join-Path $v $folder))
    }
    $sdkSkip = 'tools', 'TelemetryStorageService', 'toolResolverCache'
    $dotnet = Split-Path -Parent (Get-Command dotnet.exe -ErrorAction Stop).Source
    if ($dotnet -ne (Join-Path $env:ProgramFiles 'dotnet')) {
        & robocopy.exe $dotnet (Join-Path $v 'Program Files\dotnet') /E /XJ /XD @($sdkSkip | ForEach-Object { Join-Path $dotnet $_ }) /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy dotnet: $LASTEXITCODE" }
    }
    $python = $null
    if (Get-Command python.exe -ErrorAction SilentlyContinue) { $python = & python.exe -c 'import sys; print(sys.base_prefix)' 2>$null }
    if ($python -and (Test-Path -LiteralPath (Join-Path $python 'python.exe'))) {
        & robocopy.exe $python (Join-Path $v 'Python') /E /XJ /XD (Join-Path $python 'Lib\test') (Join-Path $python 'Lib\site-packages') (Join-Path $python 'Scripts') /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy Python: $LASTEXITCODE" }
        Set-Content -LiteralPath (Join-Path $work 'packages.py') -Encoding ASCII -Value @'
import importlib.metadata as m, json, os, re, shutil, sys, sysconfig
site = os.path.join(os.path.realpath(sysconfig.get_paths()['purelib']), '')
name = lambda text: re.match(r'\s*([A-Za-z0-9][A-Za-z0-9._-]*)', text)
inside = lambda path: [os.path.relpath(path, site)] if os.path.isfile(path) and os.path.normcase(path).startswith(os.path.normcase(site)) else []
wanted, found = [line.group(1) for line in map(name, open(sys.argv[1])) if line], {}
while wanted:
    try: dist = m.distribution(wanted.pop())
    except m.PackageNotFoundError: continue
    if dist.metadata['Name'] not in found:
        wanted += [name(need).group(1) for need in dist.requires or [] if not re.search(r'\bextra\s*==', need)]
        found[dist.metadata['Name']] = [part for f in dist.files or [] for part in inside(os.path.realpath(f.locate()))]
for part in [part for files in found.values() for part in files]:
    os.makedirs(os.path.dirname(os.path.join(sys.argv[2], part)), exist_ok=True)
    shutil.copyfile(os.path.join(site, part), os.path.join(sys.argv[2], part))
left = set(os.listdir(site)) - {part.split(os.sep)[0] for files in found.values() for part in files}
print(json.dumps({'packages': sorted(found), 'left': sorted(left)}))
'@
        $packages = (& (Join-Path $python 'python.exe') -I (Join-Path $work 'packages.py') $requirements (Join-Path $v 'Python\Lib\site-packages') | Out-String) | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw 'Could not copy the Python packages requirements.txt needs.' }
    }
    Check 'python' ([bool]$python) $(if ($python) { "copied to C:\Python with only the packages requirements.txt needs: $($packages.packages -join ', '); left out of site-packages: $($packages.left -join ', ')" } else { 'not found on this PC; suites that need Python will fail' })
    $userSdk = Join-Path $env:USERPROFILE '.dotnet'
    if (Test-Path -LiteralPath (Join-Path $userSdk 'dotnet.exe')) {
        & robocopy.exe $userSdk (Join-Path $v 'Users\Default\.dotnet') /E /XJ /XD @($sdkSkip | ForEach-Object { Join-Path $userSdk $_ }) /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy the user's .NET SDK: $LASTEXITCODE" }
    }
    $ffmpeg = Get-Command ffmpeg.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ffmpeg) {
        $ffmpegFile = Get-Item -LiteralPath $ffmpeg.Source
        if ($ffmpegFile.LinkType) { $ffmpegFile = Get-Item -LiteralPath @($ffmpegFile.Target)[0] }
        & robocopy.exe $ffmpegFile.DirectoryName (Join-Path $v 'Program Files\ffmpeg') ffmpeg.exe ffprobe.exe ffplay.exe 'av*.dll' 'sw*.dll' 'postproc*.dll' /XJ /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy ffmpeg: $LASTEXITCODE" }
    }
    $sdks = [ordered]@{}
    if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'dotnet\dotnet.exe')) { $sdks[(Join-Path $env:ProgramFiles 'dotnet')] = 'C:\Program Files\dotnet' }
    $sdks[$dotnet] = 'C:\Program Files\dotnet'
    if (Test-Path -LiteralPath (Join-Path $userSdk 'dotnet.exe')) { $sdks[$userSdk] = 'C:\Users\ValidationGuest\.dotnet' }
    ConvertTo-Json $sdks | Set-Content -LiteralPath (Join-Path $target 'dotnet.json')
    $listing.Add(('Tools from this PC: user .NET SDK {0}, ffmpeg {1}' -f $(if (Test-Path -LiteralPath (Join-Path $userSdk 'dotnet.exe')) { 'copied' } else { 'absent' }), $(if ($ffmpeg) { 'copied' } else { 'absent' })))
    $signers = @{}
    function Get-Signer([string]$Path) {
        if (-not $signers.ContainsKey($Path)) { $signature = if (Test-Path -LiteralPath $Path -PathType Leaf) { Get-AuthenticodeSignature -LiteralPath $Path }; $signers[$Path] = if ($signature.Status -eq 'Valid') { $signature.SignerCertificate.Subject } else { '' } }
        $signers[$Path]
    }
    function Test-WindowsFile([string]$Path) { [bool]$Path -and (Get-Signer $Path) -match '^CN=Microsoft Windows( Publisher)?,' }
    function Test-ToolFile([string]$Path) {
        $relative = $Path.Substring($v.Length + 1)
        if ($relative -like 'Python\Lib\site-packages\*') { return $true }
        if ($relative -like 'Python\*') { return (Get-Signer $Path) -match '^CN=(Python Software Foundation, O=Python Software Foundation|Microsoft Windows Software Compatibility Publisher, O=Microsoft Corporation),' }
        if ($relative -notmatch '^(Program Files\\dotnet|Users\\Default\\\.dotnet)\\') { return $false }
        $relative -match '\\(packs\\Microsoft\.NETCore\.App\.Host\.[^\\]+\\[^\\]+\\runtimes\\[^\\]+\\native|sdk\\[^\\]+\\AppHostTemplate)\\(apphost\.exe|comhost\.dll|singlefilehost\.exe)$' -or (Get-Signer $Path) -match '(^|, )O=(Microsoft Corporation|[^,]+ \(\.NET Foundation\))(,|$)'
    }
    $sweep = [Diagnostics.Stopwatch]::StartNew()
    $tools = @('Windows\WinSxS', 'Program Files\ffmpeg') + @($frameworks | ForEach-Object { 'Program Files\WindowsApps\' + $_ }) | ForEach-Object { Join-Path $v $_ }
    $others = New-Object 'System.Collections.Generic.Dictionary[string,int]'
    $leftOut = @([RooIndustriesImageFiles]::Scan($v + '\', $tools, $others, $unreadable) | Where-Object { -not (Test-WindowsFile $_) -and -not (Test-ToolFile $_) })
    foreach ($file in $leftOut) { [RooIndustriesImageFiles]::Delete($file) }
    $kept = @([RooIndustriesImageFiles]::Scan($v + '\', $tools, $null, $unreadable) | Where-Object { -not (Test-WindowsFile $_) -and -not (Test-ToolFile $_) })
    Check 'executables' ($kept.Count -eq 0) ("every executable is a component store file, signed by Windows, or a named tool's own file; left out $($leftOut.Count) others in $([int]$sweep.Elapsed.TotalSeconds) s; still in: " + $(if ($kept.Count) { ($kept | ForEach-Object { $_.Substring(2) }) -join ', ' } else { 'none' }))
    $listing.AddRange([string[]]@($leftOut | ForEach-Object { 'LEFT OUT ' + $_.Substring(2) }))
    $listing.Add('INFO other-files under Windows that are not executables or component store files, by folder: ' + (@($others.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { '{0} {1}' -f $_.Key, $_.Value }) -join ', '))
    & bcdboot.exe (Join-Path $v 'Windows') /s $s /f UEFI | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Writing the boot files failed.' }
    foreach ($setting in @('recoveryenabled', 'no'), @('bootstatuspolicy', 'ignoreallfailures')) {
        & bcdedit.exe /store (Join-Path $s 'EFI\Microsoft\Boot\BCD') /set '{default}' $setting[0] $setting[1] | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Setting the image boot options failed.' }
    }

    Step 'Removing host accounts, saved secrets and profiles from the image registry'
    [RooIndustriesOfflineHive]::Enable()
    foreach ($hive in 'SAM', 'SECURITY', 'SOFTWARE', 'SYSTEM') {
        & reg.exe load ('HKLM\' + $h + $hive) (Join-Path $hives $hive) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not load the $hive hive copy." }
    }
    $removedUsers = [RooIndustriesOfflineHive]::ScrubUsers($h + 'SAM')
    $rids = [RooIndustriesOfflineHive]::Users($h + 'SAM')
    $hashBytes = ($rids | ForEach-Object { [RooIndustriesOfflineHive]::HashBytes(($h + 'SAM'), $_) } | Measure-Object -Sum).Sum
    Check 'host-accounts' (@($rids | Where-Object { $_ -ge 1000 }).Count -eq 0) ("removed $removedUsers; built-in accounts left: " + ($rids -join ','))
    Check 'account-password-data' ($hashBytes -eq 0) "password data bytes left on built-in accounts: $hashBytes"
    $secrets = [RooIndustriesOfflineHive]::ClearSubKeys($h + 'SECURITY\Policy\Secrets')
    $cached = [RooIndustriesOfflineHive]::ClearValues(($h + 'SECURITY\Cache'), '')
    Check 'saved-secrets' ([RooIndustriesOfflineHive]::SubKeyCount($h + 'SECURITY\Policy\Secrets') -eq 0) "removed $secrets"
    Check 'cached-sign-ins' ([RooIndustriesOfflineHive]::ValueCount($h + 'SECURITY\Cache') -eq 0) "removed $cached"
    $software = 'HKLM:\' + $h + 'SOFTWARE'
    $profiles = @(Get-ChildItem -LiteralPath "$software\Microsoft\Windows NT\CurrentVersion\ProfileList" | Where-Object { $_.PSChildName -like 'S-1-5-21-*' } | ForEach-Object PSChildName)
    foreach ($profile in $profiles) { [RooIndustriesOfflineHive]::Delete($h + 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $profile) }
    Check 'host-profiles' (@(Get-ChildItem -LiteralPath "$software\Microsoft\Windows NT\CurrentVersion\ProfileList" | Where-Object { $_.PSChildName -like 'S-1-5-21-*' }).Count -eq 0) "removed $($profiles.Count) profile entries"
    $identities = @(@('Microsoft\IdentityCRL', 'WOW6432Node\Microsoft\IdentityCRL') | Where-Object { [RooIndustriesOfflineHive]::Exists($h + 'SOFTWARE\' + $_) })
    foreach ($key in $identities) { [RooIndustriesOfflineHive]::Delete($h + 'SOFTWARE\' + $key) }
    Check 'sign-in-state' (-not [RooIndustriesOfflineHive]::Exists($h + 'SOFTWARE\Microsoft\IdentityCRL') -and -not [RooIndustriesOfflineHive]::Exists($h + 'SOFTWARE\WOW6432Node\Microsoft\IdentityCRL')) "removed $($identities.Count) Microsoft account sign-in stores"
    $winlogon = "$software\Microsoft\Windows NT\CurrentVersion\Winlogon"
    foreach ($name in 'DefaultPassword', 'AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'AltDefaultUserName', 'AltDefaultDomainName', 'AutoLogonSID', 'LastUsedUsername') { Remove-ItemProperty -LiteralPath $winlogon -Name $name -ErrorAction SilentlyContinue }
    Check 'saved-sign-in' (-not (Get-ItemProperty -LiteralPath $winlogon).DefaultPassword) 'no saved sign-in password'
    $windowsKeys = @{ '' = 'Classes', 'Clients', 'DefaultUserEnvironment', 'dotnet', 'Microsoft', 'ODBC', 'OEM', 'OpenSSH', 'Partner', 'Policies', 'RegisteredApplications', 'Setup', 'WOW6432Node', 'WowAA32Node'; 'WOW6432Node' = 'Classes', 'Clients', 'dotnet', 'Microsoft', 'ODBC', 'Policies', 'RegisteredApplications' }
    $otherKeys = @(foreach ($parent in $windowsKeys.Keys) { foreach ($name in [RooIndustriesOfflineHive]::SubKeys(($h + 'SOFTWARE\' + $parent).TrimEnd('\'))) { if ($name -notin $windowsKeys[$parent]) { ($parent + '\' + $name).TrimStart('\') } } })
    foreach ($key in $otherKeys) { [RooIndustriesOfflineHive]::Delete($h + 'SOFTWARE\' + $key) }
    $leftKeys = @(foreach ($parent in $windowsKeys.Keys) { [RooIndustriesOfflineHive]::SubKeys(($h + 'SOFTWARE\' + $parent).TrimEnd('\')) | Where-Object { $_ -notin $windowsKeys[$parent] } })
    Check 'other-programs-registry' ($leftKeys.Count -eq 0) ("removed other programs' machine keys: " + $(if ($otherKeys.Count) { $otherKeys -join ', ' } else { 'none' }))
    function Remove-PcKeys([string]$Name, [scriptblock]$Find) {
        $found = @(& $Find)
        foreach ($key in $found) { [RooIndustriesOfflineHive]::Delete($key) }
        $left = @(& $Find)
        Check $Name ($left.Count -eq 0) ('removed {0}: {1}' -f $found.Count, (@($found | ForEach-Object { Split-Path -Leaf $_ } | Where-Object { $_ -notmatch '^\{[0-9A-Fa-f-]{36}\}$' }) -join ', '))
        $found
    }
    $sw = $h + 'SOFTWARE\'
    $windowsEnvironment = @{
        ComSpec = '%SystemRoot%\system32\cmd.exe'; DriverData = 'C:\Windows\System32\Drivers\DriverData'; OS = 'Windows_NT'; PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
        Path = '%SystemRoot%\system32;%SystemRoot%;%SystemRoot%\System32\Wbem;%SYSTEMROOT%\System32\WindowsPowerShell\v1.0\;%SYSTEMROOT%\System32\OpenSSH\;C:\Program Files\dotnet;C:\Python;C:\Python\Scripts;C:\Program Files\ffmpeg'
        PSModulePath = '%ProgramFiles%\WindowsPowerShell\Modules;%SystemRoot%\system32\WindowsPowerShell\v1.0\Modules'; TEMP = '%SystemRoot%\TEMP'; TMP = '%SystemRoot%\TEMP'; USERNAME = 'SYSTEM'; windir = '%SystemRoot%'
        DOTNET_ROOT = 'C:\Program Files\dotnet'; DOTNET_CLI_TELEMETRY_OPTOUT = '1'; DOTNET_NOLOGO = '1'; NuGetAudit = 'false'
    }
    $searchPath = @([Environment]::ExpandEnvironmentVariables($windowsEnvironment.Path).Split(';') | Where-Object { $_ } | ForEach-Object { $v + $_.TrimEnd('\').Substring(2) })
    function Get-ImagePath([string]$Command, [switch]$NoAppPaths) {
        $line = [Environment]::ExpandEnvironmentVariables($Command.Trim()) -replace '^\\SystemRoot\\', ($env:SystemRoot + '\') -replace '^\\\?\?\\', ''
        $names = @(if ($line.StartsWith('"')) { $line.Split('"')[1] } else { [regex]::Matches($line, '[\s,]|$') | ForEach-Object { $line.Substring(0, $_.Index) } })
        if (-not $names[0] -or $names[0].StartsWith('%')) { return }
        if (-not $names[0].Contains('\') -and -not $NoAppPaths) {
            foreach ($key in $names[0], ($names[0] + '.exe')) {
                $registered = [RooIndustriesOfflineHive]::Value($sw + 'Microsoft\Windows\CurrentVersion\App Paths\' + $key, '')
                if ($registered -is [string] -and ($found = Get-ImagePath $registered -NoAppPaths)) { return $found }
            }
        }
        foreach ($name in $names) {
            if ($name -match '^[A-Za-z]:\\' -and -not $name.StartsWith($env:SystemDrive + '\', [StringComparison]::OrdinalIgnoreCase)) { break }
            $paths = if ($name -match '^[A-Za-z]:\\') { $v + $name.Substring(2) } elseif ($name.StartsWith('\')) { $v + $name } elseif ($name.Contains('\')) { $v + $env:SystemRoot.Substring(2) + '\' + $name } else { $searchPath | ForEach-Object { $_ + '\' + $name } }
            foreach ($path in $paths) { foreach ($file in $path, "$path.exe") { if ([IO.File]::Exists($file)) { return $file } } }
        }
        ''
    }
    function Test-GoneFromImage($Command) { $Command -is [string] -and (Get-ImagePath $Command) -eq '' }
    $cache = $h + 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache'
    $null = Remove-PcKeys 'scheduled-tasks' {
        foreach ($name in [RooIndustriesOfflineHive]::SubKeys("$cache\Tree")) { if ($name -ne 'Microsoft') { "$cache\Tree\$name" } }
        foreach ($name in [RooIndustriesOfflineHive]::SubKeys("$cache\Tree\Microsoft")) { if ($name -ne 'Windows') { "$cache\Tree\Microsoft\$name" } }
        $own = @(foreach ($id in [RooIndustriesOfflineHive]::SubKeys("$cache\Tasks")) { if ([string][RooIndustriesOfflineHive]::Value("$cache\Tasks\$id", 'Path') -like '\Microsoft\Windows\*') { $id } })
        foreach ($list in 'Tasks', 'Plain', 'Boot', 'Logon', 'Maintenance') { foreach ($id in [RooIndustriesOfflineHive]::SubKeys("$cache\$list")) { if ($id -notin $own) { "$cache\$list\$id" } } }
    }
    $sets = @([RooIndustriesOfflineHive]::SubKeys($h + 'SYSTEM') -match '^ControlSet\d{3}$')
    $services = @(Remove-PcKeys 'services' {
        foreach ($set in $sets) {
            foreach ($name in [RooIndustriesOfflineHive]::SubKeys("$($h)SYSTEM\$set\Services")) {
                $key = "$($h)SYSTEM\$set\Services\$name"
                $file = @([RooIndustriesOfflineHive]::Value("$key\Parameters", 'ServiceDll'), [RooIndustriesOfflineHive]::Value($key, 'ServiceDll'), [RooIndustriesOfflineHive]::Value($key, 'ImagePath'), "System32\drivers\$name.sys") | Where-Object { $_ -is [string] -and $_ } | Select-Object -First 1
                if ($null -ne [RooIndustriesOfflineHive]::Value($key, 'Type') -and -not (Test-WindowsFile (Get-ImagePath $file))) { $key }
            }
        }
    } | Split-Path -Leaf)
    foreach ($class in @(foreach ($set in $sets) { foreach ($id in [RooIndustriesOfflineHive]::SubKeys("$($h)SYSTEM\$set\Control\Class")) { "$($h)SYSTEM\$set\Control\Class\$id" } })) {
        foreach ($filter in 'UpperFilters', 'LowerFilters') {
            $list = [RooIndustriesOfflineHive]::Value($class, $filter)
            if ($list -is [string[]] -and @($list | Where-Object { $_ -in $services }).Count) { Set-ItemProperty -LiteralPath "HKLM:\$class" -Name $filter -Type MultiString -Value ([string[]]@($list | Where-Object { $_ -notin $services })) }
        }
    }
    $null = Remove-PcKeys 'program-registrations' {
        foreach ($parent in 'Microsoft\Windows\CurrentVersion\Uninstall', 'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'Microsoft\Windows\CurrentVersion\Installer\UserData', 'Classes\Installer') { foreach ($name in [RooIndustriesOfflineHive]::SubKeys($sw + $parent)) { "$sw$parent\$name" } }
        foreach ($parent in 'Microsoft\Windows\CurrentVersion\App Paths', 'WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths') { foreach ($name in [RooIndustriesOfflineHive]::SubKeys($sw + $parent)) { if (Test-GoneFromImage ([RooIndustriesOfflineHive]::Value("$sw$parent\$name", ''))) { "$sw$parent\$name" } } }
        foreach ($parent in 'Classes\CLSID', 'Classes\Wow6432Node\CLSID') { foreach ($id in [RooIndustriesOfflineHive]::SubKeys($sw + $parent)) { if (@('InprocServer32', 'LocalServer32' | Where-Object { Test-GoneFromImage ([RooIndustriesOfflineHive]::Value("$sw$parent\$id\$_", '')) }).Count) { "$sw$parent\$id" } } }
    }
    $classes = $sw + 'Classes'
    $progIds = @(Remove-PcKeys 'progids' {
        foreach ($name in [RooIndustriesOfflineHive]::Keys($classes)) {
            if ($name.StartsWith('.') -or -not [RooIndustriesOfflineHive]::Exists("$classes\$name")) { continue }
            $files = @('shell\open\command', 'DefaultIcon' | ForEach-Object { [RooIndustriesOfflineHive]::Value("$classes\$name\$_", '') } | Where-Object { $_ -is [string] } | ForEach-Object { Get-ImagePath $_ })
            $class = [RooIndustriesOfflineHive]::Value("$classes\$name\CLSID", '')
            $present = @($files | Where-Object { $_ }).Count + @(if ($class -is [string] -and $class) { 'CLSID', 'Wow6432Node\CLSID' | Where-Object { [RooIndustriesOfflineHive]::Exists("$classes\$_\$class") } }).Count
            if (($files.Count -or ($class -is [string] -and $class)) -and -not $present) { "$classes\$name" }
        }
    } | Split-Path -Leaf)
    $null = Remove-PcKeys 'shell-verbs' {
        $owners = @([RooIndustriesOfflineHive]::Keys($classes) | ForEach-Object { "$classes\$_" }) + @(foreach ($parent in 'Applications', 'SystemFileAssociations') { [RooIndustriesOfflineHive]::Keys("$classes\$parent") | ForEach-Object { "$classes\$parent\$_" } }) + "$classes\Directory\Background"
        foreach ($key in $owners) { foreach ($verb in [RooIndustriesOfflineHive]::Keys("$key\shell")) { if (Test-GoneFromImage ([RooIndustriesOfflineHive]::Value("$key\shell\$verb\command", ''))) { "$key\shell\$verb" } } }
    }
    $associations = {
        foreach ($name in [RooIndustriesOfflineHive]::Keys($classes)) {
            if (-not $name.StartsWith('.') -or -not [RooIndustriesOfflineHive]::Exists("$classes\$name")) { continue }
            $id = [string][RooIndustriesOfflineHive]::Value("$classes\$name", '')
            if ($id -in $progIds) { , @("$classes\$name", '', "$name $id") }
            foreach ($id in [RooIndustriesOfflineHive]::Values("$classes\$name\OpenWithProgids")) { if ($id -in $progIds) { , @("$classes\$name\OpenWithProgids", $id, "$name $id") } }
        }
    }
    $links = @(& $associations)
    foreach ($link in $links) { [RooIndustriesOfflineHive]::DeleteValue($link[0], $link[1]) }
    Check 'file-associations' (@(& $associations).Count -eq 0) ('removed {0} links from file types to the removed programs: {1}' -f $links.Count, (@($links | ForEach-Object { $_[2] }) -join ', '))
    $runs = 'Microsoft', 'WOW6432Node\Microsoft' | ForEach-Object { "$sw$_\Windows\CurrentVersion\Run", "$sw$_\Windows\CurrentVersion\RunOnce" }
    $starts = ($runs | ForEach-Object { [RooIndustriesOfflineHive]::ClearValues($_, '') } | Measure-Object -Sum).Sum
    Check 'program-starts' (($runs | ForEach-Object { [RooIndustriesOfflineHive]::ClearValues($_, '') } | Measure-Object -Sum).Sum -eq 0) "removed $starts programs this PC starts at sign-in"
    New-Item -Path "$software\Policies\Microsoft\Windows\OOBE" -Force | Out-Null
    New-ItemProperty -LiteralPath "$software\Policies\Microsoft\Windows\OOBE" -Name DisablePrivacyExperience -Value 1 -PropertyType DWord -Force | Out-Null
    New-Item -Path "$software\RooIndustriesValidationGuest" -Force | Out-Null
    New-ItemProperty -LiteralPath "$software\RooIndustriesValidationGuest" -Name Guest -Value 1 -PropertyType DWord -Force | Out-Null
    $system = 'HKLM:\' + $h + 'SYSTEM'
    $set = 'ControlSet{0:D3}' -f (Get-ItemProperty -LiteralPath "$system\Select").Current
    if ([RooIndustriesOfflineHive]::Exists($h + 'SYSTEM\MountedDevices')) { [RooIndustriesOfflineHive]::Delete($h + 'SYSTEM\MountedDevices') }
    foreach ($service in @{ vmicvmsession = 2; vmicheartbeat = 2; vds = 3; docker = 4; sshd = 4 }.GetEnumerator()) {
        if ([RooIndustriesOfflineHive]::Exists("$($h)SYSTEM\$set\Services\$($service.Key)")) { Set-ItemProperty -LiteralPath "$system\$set\Services\$($service.Key)" -Name Start -Value $service.Value -Type DWord }
    }
    $environment = "$system\$set\Control\Session Manager\Environment"
    $processor = 'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_IDENTIFIER', 'PROCESSOR_LEVEL', 'PROCESSOR_REVISION'
    $hostValues = @((Get-Item -LiteralPath $environment).GetValueNames() | Where-Object { $_ -notin $processor })
    foreach ($name in $hostValues) { Remove-ItemProperty -LiteralPath $environment -Name $name }
    foreach ($value in $windowsEnvironment.GetEnumerator()) { New-ItemProperty -LiteralPath $environment -Name $value.Key -Value $value.Value -PropertyType $(if ($value.Value.Contains('%')) { 'ExpandString' } else { 'String' }) -Force | Out-Null }
    $guestEnvironment = @((Get-Item -LiteralPath $environment).GetValueNames() | Sort-Object)
    Check 'machine-environment' (@($guestEnvironment | Where-Object { $_ -notin $processor -and -not $windowsEnvironment.Contains($_) }).Count -eq 0) ("reset to Windows' own values plus the guest's tools: " + ($guestEnvironment -join ', '))
    $init = "$system\$set\Services\RooIndustriesValidationGuestInit"
    New-Item -Path $init -Force | Out-Null
    foreach ($value in @{ Type = 16; Start = 2; ErrorControl = 0 }.GetEnumerator()) { New-ItemProperty -LiteralPath $init -Name $value.Key -Value $value.Value -PropertyType DWord -Force | Out-Null }
    New-ItemProperty -LiteralPath $init -Name ObjectName -Value LocalSystem -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $init -Name ImagePath -Value 'C:\Windows\System32\cmd.exe /c C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\validation-guest-init.ps1' -PropertyType ExpandString -Force | Out-Null
    foreach ($hive in 'SAM', 'SECURITY', 'SOFTWARE', 'SYSTEM') { [RooIndustriesOfflineHive]::Save($h + $hive, (Join-Path $v ('Windows\System32\config\' + $hive))) }
    Dismount-BuildHives $buildMark.token
    Remove-OwnedTree $hives

    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%*+-=?@'
    $random = New-Object byte[] 28
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($random)
    $password = 'Aa9!' + (-join ($random | ForEach-Object { $alphabet[$_ % $alphabet.Length] }))
    [IO.File]::WriteAllText((Join-Path $v 'Windows\Temp\validation-guest-password'), $password)
    Add-Type -AssemblyName System.Security
    $sealed = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($password), $null, 'LocalMachine')
    Remove-Variable password
    [IO.File]::WriteAllBytes((Join-Path $target 'guest.key'), $sealed)
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'validation-guest-init.ps1') -Destination (Join-Path $v 'Windows\Temp\validation-guest-init.ps1')
    Dismount-OwnedDisk $vhd
    $mounted = $false

    Step 'Starting the image once, without a network, to create the guest administrator'
    $buildVm = New-VM -Name ('RooIndustriesValidationBuild-' + [Guid]::NewGuid().ToString('N')) -Generation 2 -MemoryStartupBytes 4GB -VHDPath $vhd -Path $work
    Get-VMNetworkAdapter -VM $buildVm | Remove-VMNetworkAdapter
    Set-VMFirmware -VM $buildVm -EnableSecureBoot Off
    Set-VM -VM $buildVm -ProcessorCount 2 -AutomaticCheckpointsEnabled $false -Notes $buildMark.token
    if (@(Get-VMNetworkAdapter -VM $buildVm).Count -ne 0) { throw 'The build VM still has a network adapter.' }
    Start-VM -VM $buildVm
    $deadline = (Get-Date).AddMinutes(20)
    while ((Get-VM -Id $buildVm.Id).State -ne 'Off') {
        if ((Get-Date) -gt $deadline) { throw 'The image did not finish its first start within 20 minutes.' }
        Start-Sleep -Seconds 10
    }
    Remove-VM -VM $buildVm -Force
    $buildVm = $null

    Step 'Listing what is in the image'
    $mounted = $true
    $disk = Mount-VHD -Path $vhd -ReadOnly -Passthru | Get-Disk
    $partition = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' }
    if (-not $partition.DriveLetter) { Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber -AssignDriveLetter; $partition = Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber }
    $v = $partition.DriveLetter + ':'
    $guestReport = Join-Path $v 'Windows\Temp\validation-guest-init.txt'
    $guest = if (Test-Path -LiteralPath $guestReport) { @(Get-Content -LiteralPath $guestReport) } else { @() }
    $listing.AddRange([string[]]$guest)
    Check 'guest-first-start' (@($guest | Where-Object { $_ -like 'CHECK PASS guest-account *' -or $_ -like 'CHECK PASS guest-sign-in-password *' -or $_ -like 'CHECK PASS guest-first-sign-in *' }).Count -eq 3 -and @($guest | Where-Object { $_ -like 'CHECK FAIL*' }).Count -eq 0) 'the guest created its administrator, signed in once and checked itself'
    Check 'guest-password-file' (-not (Test-Path -LiteralPath (Join-Path $v 'Windows\Temp\validation-guest-password'))) 'the first start deleted it'
    $imageRoot, $systemRoot = foreach ($root in ($v + '\'), ($env:SystemDrive + '\')) { (Get-Acl -LiteralPath $root).GetSecurityDescriptorSddlForm('Owner, Access') -replace 'D:[A-Z]*\(', 'D:(' }
    Check 'root-permissions' ($imageRoot -ceq $systemRoot) $(if ($imageRoot -ceq $systemRoot) { 'the image root has the owner and access entries of this PC''s system drive root' } else { "image root $imageRoot; system drive root $systemRoot" })
    $users = @(Get-ChildItem -LiteralPath (Join-Path $v 'Users') -Force | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | ForEach-Object Name)
    Check 'user-folders' (@($users | Where-Object { $_ -notin 'Default', 'Public', 'ValidationGuest' }).Count -eq 0) ('Users holds: ' + ($users -join ', '))
    $secretNames = '^(id_rsa|id_dsa|id_ecdsa|id_ed25519|\.git-credentials|\.netrc|_netrc|login data|logins\.json|key4\.db|cookies|web data)$|\.(ppk|kdbx|pfx|p12)$'
    $sizes = @{}
    $found = New-Object System.Collections.Generic.List[string]
    $files = 0
    foreach ($item in Get-ImageFiles ($v + '\')) {
        $files++
        $top = $item.FullName.Substring(3).Split('\')[0]
        $sizes[$top] = [long]$sizes[$top] + $item.Length
        if ($item.FullName -match '\\Windows\\(WinSxS|System32|SysWOW64)\\') { continue }
        $key = $false
        if ($item.Extension -in '.pem', '.key' -and $item.Length -lt 1MB) { try { $key = [IO.File]::ReadAllText($item.FullName).Contains('PRIVATE KEY') } catch { $unreadable.Add($item.FullName.Substring(2)) } }
        if ($key -or $item.Name -match $secretNames) { $found.Add($item.FullName.Substring(2)) }
    }
    $listing.InsertRange(0, [string[]]@($sizes.Keys | Sort-Object | ForEach-Object { 'FOLDER {0,-24} {1,8:N2} GB' -f $_, ($sizes[$_] / 1GB) }))
    Check 'key-and-browser-files' ($found.Count -eq 0) ("$files files scanned; found: " + $(if ($found.Count) { $found -join '; ' } else { 'none' }))
    Check 'readable' ($unreadable.Count -eq 0) ('every folder and key file in the image was read; unreadable: ' + $(if ($unreadable.Count) { $unreadable -join '; ' } else { 'none' }))
    $listing.Insert(0, "IMAGE windows build $build, image file $([math]::Round((Get-Item -LiteralPath $vhd).Length / 1GB, 2)) GB")
    Dismount-OwnedDisk $vhd
    $mounted = $false
    Set-Content -LiteralPath (Join-Path $target 'listing.txt') -Value $listing
    $listing | ForEach-Object { Write-Host $_ }
    if ($failed.Count) { throw ('The image failed its checks: ' + ($failed -join ', ')) }
    $complete = $true
} catch {
    Write-Host ('The image build stopped: ' + ($_ | Out-String).Trim())
    throw
} finally {
    if ($buildVm) { Stop-VM -VM $buildVm -TurnOff -Force -ErrorAction SilentlyContinue; Remove-VM -VM $buildVm -Force -ErrorAction SilentlyContinue }
    if ((Get-MarkedVm $work $buildMark.token).Count) { throw "The build VM could not be removed, so $work is kept for the next build to remove." }
    Dismount-BuildHives $buildMark.token
    if ($mounted) { Dismount-OwnedDisk $vhd }
    if ($shadowId) { Remove-BuildShadow $shadowId }
    Remove-OwnedTree $work
    if (-not $complete) { Remove-OwnedTree $target }
    Assert-ShadowCopiesKept $copiesBefore 'the validation image was built'
}
Set-Content -LiteralPath (Join-Path $target 'ready') -Value $build
} finally { Exit-BuildLock $building }
Step "Base image ready: $target (listing: $(Join-Path $target 'listing.txt'))"
return $target
