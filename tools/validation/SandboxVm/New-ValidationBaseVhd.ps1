param([string]$CacheRoot = '')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PATH = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ';' + $env:PATH
. (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1')
if (-not $CacheRoot) { $CacheRoot = Join-Path $env:ProgramData 'RooIndustriesValidationVm' }
function Step([string]$Text) { Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Text) }

Assert-ValidationVmHost
$nt = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$recipe = (Get-FileHash -LiteralPath $PSCommandPath, (Join-Path $PSScriptRoot 'validation-guest-init.ps1'), (Join-Path $PSScriptRoot 'SandboxVm.Common.ps1') -Algorithm SHA256 | ForEach-Object Hash) -join ''
$build = '{0}.{1}-{2}' -f $nt.CurrentBuildNumber, $nt.UBR, [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($recipe))).Replace('-', '').Substring(0, 8).ToLowerInvariant()
$baseRoot = Join-Path $CacheRoot 'base'
$target = Join-Path $baseRoot $build
New-ValidationCache $CacheRoot
try { $building = [IO.File]::Open((Join-Path $CacheRoot 'build.lock'), 'OpenOrCreate', 'ReadWrite', 'None') } catch [IO.IOException] { throw 'Another validation image build is running on this PC.' }
try {
function Dismount-BuildHives {
    $ErrorActionPreference = 'Continue'
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    foreach ($name in @([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -like 'RooIndustriesVm*')) {
        $result = & reg.exe unload ('HKLM\' + $name) 2>&1
        if ([Microsoft.Win32.Registry]::LocalMachine.GetSubKeyNames() -contains $name) { throw "The offline registry hive HKLM\$name is still loaded ($result), so the build's files are kept." }
    }
}
function Get-BuildVm([string]$Folder, [string]$Token) { @(Get-VM | Where-Object { $Token -and $_.Notes -ceq $Token -and $_.Path.StartsWith($Folder, [StringComparison]::OrdinalIgnoreCase) }) }
function Remove-BuildShadow([string]$Id) {
    Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $Id } | Remove-CimInstance
    if (Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $Id }) { throw "The build's shadow copy $Id could not be deleted." }
}
Assert-ShadowRoom $CacheRoot (@(Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*' | ForEach-Object FullName) + @(if (-not (Test-Path -LiteralPath (Join-Path $target 'ready'))) { $baseRoot })) 'The image builder'
Dismount-BuildHives
foreach ($old in Get-ChildItem -LiteralPath $CacheRoot -Directory -Force -Filter 'work-*') {
    $markFile = Join-Path $old.FullName 'build-mark.json'
    if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Path -LiteralPath $markFile)) { Write-Warning "Left a folder the image builder did not mark: $($old.FullName)"; continue }
    $mark = Get-Content -LiteralPath $markFile -Raw | ConvertFrom-Json
    Step "Removing what a build that stopped part-way left: $($old.Name)"
    foreach ($vm in Get-BuildVm $old.FullName $mark.token) { Stop-VM -VM $vm -TurnOff -Force; Remove-VM -VM $vm -Force }
    if ((Get-BuildVm $old.FullName $mark.token).Count) { throw "A build VM in $($old.FullName) could not be removed." }
    foreach ($id in @($mark.shadows)) { if ($id) { Remove-BuildShadow $id } }
    Remove-OwnedTree $old.FullName
}
New-OwnedFolder $baseRoot
if (Test-Path -LiteralPath (Join-Path $target 'ready')) { return $target }
foreach ($old in Get-ChildItem -LiteralPath $baseRoot -Directory -Force) {
    if (Test-Path -LiteralPath (Join-Path $old.FullName 'builder-mark')) { Step "Removing the image for an earlier Windows build: $($old.Name)"; Remove-OwnedTree $old.FullName }
}
if (Test-Path -LiteralPath $target) { throw "An unfinished folder without the builder mark is in the way: $target" }
$copiesBefore = @(Get-CimInstance Win32_ShadowCopy)
New-OwnedFolder $target
Set-Content -LiteralPath (Join-Path $target 'builder-mark') -Value $build
$work = Join-Path $CacheRoot ('work-' + [Guid]::NewGuid().ToString('N'))
New-OwnedFolder $work
$buildMark = @{ token = [Guid]::NewGuid().ToString('N'); shadows = @() }
$buildMark | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'build-mark.json')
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
    $exclude.AddRange([string[]]@(
        '\Windows\System32\config\SAM*', '\Windows\System32\config\SECURITY*', '\Windows\System32\config\SOFTWARE*', '\Windows\System32\config\RegBack\*',
        '\Windows\System32\config\systemprofile\AppData\*', '\Windows\SysWOW64\config\systemprofile\AppData\*', '\Windows\System32\Microsoft\Protect\*',
        '\Windows\Installer\*', '\Windows\Temp\*', '\Windows\Logs\*', '\Windows\Prefetch\*', '\Windows\SoftwareDistribution\*', '\Windows\Panther\*',
        '\Windows\System32\Sysprep\Panther\*', '\Windows\debug\*', '\Windows\CSC\*', '\Windows\System32\spool\PRINTERS\*', '\Windows\System32\sru\*',
        '\Windows\System32\LogFiles\*', '\Windows\System32\winevt\Logs\*', '\Windows\WinSxS\Temp\*', '\Windows\WinSxS\Backup\*', '\Windows\assembly\NativeImages_*',
        '\ProgramData\Microsoft\Crypto\*', '\ProgramData\Microsoft\Vault\*', '\ProgramData\Microsoft\Wlansvc\*', '\ProgramData\Microsoft\Windows\WER\*',
        '\ProgramData\Microsoft\Diagnosis\*', '\ProgramData\Microsoft\Windows Defender\Scans\*', '\ProgramData\Microsoft\Windows Defender\Support\*', '\ProgramData\Microsoft\Windows Defender\Quarantine\*', '\ProgramData\Microsoft\Search\*', '\ProgramData\Microsoft\VisualStudio\*',
        '\ProgramData\Microsoft\Windows\Containers\*', '\ProgramData\Microsoft\Windows\Hyper-V\*',
        '\Windows\Minidump\*', '\Windows\MEMORY.DMP', '\Windows\LiveKernelReports\*', '\Windows\*.log', '\Windows\inf\*.log', '\Windows\System32\wbem\Logs\*',
        '\Windows\System32\Sysprep\unattend.xml', '\Windows\System32\Sysprep\autounattend.xml', '\ProgramData\Microsoft\IdentityCRL\*'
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
    & robocopy.exe (Join-Path $snap 'Windows\System32\config') $hives SAM SAM.LOG1 SAM.LOG2 SECURITY SECURITY.LOG1 SECURITY.LOG2 SOFTWARE SOFTWARE.LOG1 SOFTWARE.LOG2 /B /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
    if ($LASTEXITCODE -ge 8) { throw "Could not copy the registry hives: $LASTEXITCODE" }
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
    $packages = @(Get-ChildItem -LiteralPath (Join-Path $v 'Program Files\WindowsApps') -Force -ErrorAction SilentlyContinue | ForEach-Object Name)
    Check 'framework-packages' ((@($packages | Sort-Object) -join '|') -eq (@($frameworks | Sort-Object) -join '|')) ("$($packages.Count) of this PC's $($frameworks.Count) framework packages, and nothing else, under Program Files\WindowsApps")
    foreach ($folder in 'Windows\Temp', 'Windows\Logs', 'Windows\Installer', 'Windows\System32\winevt\Logs', 'Windows\System32\config\systemprofile\AppData\Local\Temp', 'Windows\System32\config\systemprofile\AppData\Roaming', 'Windows\ServiceProfiles\LocalService\AppData\Local\Temp', 'Windows\ServiceProfiles\NetworkService\AppData\Local\Temp') {
        [void][IO.Directory]::CreateDirectory((Join-Path $v $folder))
    }
    $dotnet = Split-Path -Parent (Get-Command dotnet.exe -ErrorAction Stop).Source
    if ($dotnet -ne (Join-Path $env:ProgramFiles 'dotnet')) {
        & robocopy.exe $dotnet (Join-Path $v 'Program Files\dotnet') /E /XJ /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy dotnet: $LASTEXITCODE" }
    }
    $python = $null
    if (Get-Command python.exe -ErrorAction SilentlyContinue) { $python = & python.exe -c 'import sys; print(sys.base_prefix)' 2>$null }
    if ($python -and (Test-Path -LiteralPath (Join-Path $python 'python.exe'))) {
        & robocopy.exe $python (Join-Path $v 'Python') /E /XJ /XD (Join-Path $python 'Lib\test') /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy Python: $LASTEXITCODE" }
    }
    Check 'python' ([bool]$python) $(if ($python) { 'copied to C:\Python' } else { 'not found on this PC; suites that need Python will fail' })
    $userSdk = Join-Path $env:USERPROFILE '.dotnet'
    if (Test-Path -LiteralPath (Join-Path $userSdk 'dotnet.exe')) {
        & robocopy.exe $userSdk (Join-Path $v 'Users\Default\.dotnet') /E /XJ /XD (Join-Path $userSdk 'tools') (Join-Path $userSdk 'TelemetryStorageService') (Join-Path $userSdk 'toolResolverCache') /MT:16 /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy the user's .NET SDK: $LASTEXITCODE" }
    }
    $ffmpeg = Get-Command ffmpeg.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ffmpeg) {
        $ffmpegFile = Get-Item -LiteralPath $ffmpeg.Source
        if ($ffmpegFile.LinkType) { $ffmpegFile = Get-Item -LiteralPath @($ffmpegFile.Target)[0] }
        & robocopy.exe $ffmpegFile.DirectoryName (Join-Path $v 'Program Files\ffmpeg') ffmpeg.exe ffprobe.exe ffplay.exe 'av*.dll' 'sw*.dll' 'postproc*.dll' /XJ /R:0 /W:0 /NP /NJH /NJS /NFL /NDL | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "Could not copy ffmpeg: $LASTEXITCODE" }
    }
    $listing.Add(('Tools from this PC: user .NET SDK {0}, ffmpeg {1}' -f $(if (Test-Path -LiteralPath (Join-Path $userSdk 'dotnet.exe')) { 'copied' } else { 'absent' }), $(if ($ffmpeg) { 'copied' } else { 'absent' })))
    & bcdboot.exe (Join-Path $v 'Windows') /s $s /f UEFI | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Writing the boot files failed.' }
    foreach ($setting in @('recoveryenabled', 'no'), @('bootstatuspolicy', 'ignoreallfailures')) {
        & bcdedit.exe /store (Join-Path $s 'EFI\Microsoft\Boot\BCD') /set '{default}' $setting[0] $setting[1] | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Setting the image boot options failed.' }
    }

    Step 'Removing host accounts, saved secrets and profiles from the image registry'
    [RooIndustriesOfflineHive]::Enable()
    foreach ($hive in 'SAM', 'SECURITY', 'SOFTWARE') {
        & reg.exe load ('HKLM\RooIndustriesVm' + $hive) (Join-Path $hives $hive) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not load the $hive hive copy." }
    }
    & reg.exe load HKLM\RooIndustriesVmSYSTEM (Join-Path $v 'Windows\System32\config\SYSTEM') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not load the image SYSTEM hive.' }
    $removedUsers = [RooIndustriesOfflineHive]::ScrubUsers('RooIndustriesVmSAM')
    $rids = [RooIndustriesOfflineHive]::Users('RooIndustriesVmSAM')
    $hashBytes = ($rids | ForEach-Object { [RooIndustriesOfflineHive]::HashBytes('RooIndustriesVmSAM', $_) } | Measure-Object -Sum).Sum
    Check 'host-accounts' (@($rids | Where-Object { $_ -ge 1000 }).Count -eq 0) ("removed $removedUsers; built-in accounts left: " + ($rids -join ','))
    Check 'account-password-data' ($hashBytes -eq 0) "password data bytes left on built-in accounts: $hashBytes"
    $secrets = [RooIndustriesOfflineHive]::ClearSubKeys('RooIndustriesVmSECURITY\Policy\Secrets')
    $cached = [RooIndustriesOfflineHive]::ClearValues('RooIndustriesVmSECURITY\Cache', '')
    Check 'saved-secrets' ([RooIndustriesOfflineHive]::SubKeyCount('RooIndustriesVmSECURITY\Policy\Secrets') -eq 0) "removed $secrets"
    Check 'cached-sign-ins' ([RooIndustriesOfflineHive]::ValueCount('RooIndustriesVmSECURITY\Cache') -eq 0) "removed $cached"
    $software = 'HKLM:\RooIndustriesVmSOFTWARE'
    $profiles = @(Get-ChildItem -LiteralPath "$software\Microsoft\Windows NT\CurrentVersion\ProfileList" | Where-Object { $_.PSChildName -like 'S-1-5-21-*' } | ForEach-Object PSChildName)
    foreach ($profile in $profiles) { [RooIndustriesOfflineHive]::Delete('RooIndustriesVmSOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $profile) }
    Check 'host-profiles' (@(Get-ChildItem -LiteralPath "$software\Microsoft\Windows NT\CurrentVersion\ProfileList" | Where-Object { $_.PSChildName -like 'S-1-5-21-*' }).Count -eq 0) "removed $($profiles.Count) profile entries"
    $identities = @(@('Microsoft\IdentityCRL', 'WOW6432Node\Microsoft\IdentityCRL') | Where-Object { Test-Path -LiteralPath "$software\$_" })
    foreach ($key in $identities) { [RooIndustriesOfflineHive]::Delete('RooIndustriesVmSOFTWARE\' + $key) }
    Check 'sign-in-state' (-not (Test-Path -LiteralPath "$software\Microsoft\IdentityCRL") -and -not (Test-Path -LiteralPath "$software\WOW6432Node\Microsoft\IdentityCRL")) "removed $($identities.Count) Microsoft account sign-in stores"
    $winlogon = "$software\Microsoft\Windows NT\CurrentVersion\Winlogon"
    foreach ($name in 'DefaultPassword', 'AutoAdminLogon', 'DefaultUserName', 'DefaultDomainName', 'AltDefaultUserName', 'AltDefaultDomainName', 'AutoLogonSID', 'LastUsedUsername') { Remove-ItemProperty -LiteralPath $winlogon -Name $name -ErrorAction SilentlyContinue }
    Check 'saved-sign-in' (-not (Get-ItemProperty -LiteralPath $winlogon).DefaultPassword) 'no saved sign-in password'
    $windowsKeys = @{ '' = 'Classes', 'Clients', 'DefaultUserEnvironment', 'dotnet', 'Microsoft', 'ODBC', 'OEM', 'OpenSSH', 'Partner', 'Policies', 'RegisteredApplications', 'Setup', 'WOW6432Node', 'WowAA32Node'; 'WOW6432Node' = 'Classes', 'Clients', 'dotnet', 'Microsoft', 'ODBC', 'Policies', 'RegisteredApplications' }
    $otherKeys = @(foreach ($parent in $windowsKeys.Keys) { foreach ($name in [RooIndustriesOfflineHive]::SubKeys(('RooIndustriesVmSOFTWARE\' + $parent).TrimEnd('\'))) { if ($name -notin $windowsKeys[$parent]) { ($parent + '\' + $name).TrimStart('\') } } })
    foreach ($key in $otherKeys) { [RooIndustriesOfflineHive]::Delete('RooIndustriesVmSOFTWARE\' + $key) }
    $leftKeys = @(foreach ($parent in $windowsKeys.Keys) { [RooIndustriesOfflineHive]::SubKeys(('RooIndustriesVmSOFTWARE\' + $parent).TrimEnd('\')) | Where-Object { $_ -notin $windowsKeys[$parent] } })
    Check 'other-programs-registry' ($leftKeys.Count -eq 0) ("removed other programs' machine keys: " + $(if ($otherKeys.Count) { $otherKeys -join ', ' } else { 'none' }))
    New-Item -Path "$software\Policies\Microsoft\Windows\OOBE" -Force | Out-Null
    New-ItemProperty -LiteralPath "$software\Policies\Microsoft\Windows\OOBE" -Name DisablePrivacyExperience -Value 1 -PropertyType DWord -Force | Out-Null
    New-Item -Path "$software\RooIndustriesValidationGuest" -Force | Out-Null
    New-ItemProperty -LiteralPath "$software\RooIndustriesValidationGuest" -Name Guest -Value 1 -PropertyType DWord -Force | Out-Null
    $system = 'HKLM:\RooIndustriesVmSYSTEM'
    $set = 'ControlSet{0:D3}' -f (Get-ItemProperty -LiteralPath "$system\Select").Current
    if (Test-Path -LiteralPath "$system\MountedDevices") { [RooIndustriesOfflineHive]::Delete('RooIndustriesVmSYSTEM\MountedDevices') }
    foreach ($service in @{ vmicvmsession = 2; vmicheartbeat = 2; vds = 3; docker = 4; sshd = 4 }.GetEnumerator()) {
        if (Test-Path -LiteralPath "$system\$set\Services\$($service.Key)") { Set-ItemProperty -LiteralPath "$system\$set\Services\$($service.Key)" -Name Start -Value $service.Value -Type DWord }
    }
    $environment = "$system\$set\Control\Session Manager\Environment"
    $windowsEnvironment = @{
        ComSpec = '%SystemRoot%\system32\cmd.exe'; DriverData = 'C:\Windows\System32\Drivers\DriverData'; OS = 'Windows_NT'; PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
        Path = '%SystemRoot%\system32;%SystemRoot%;%SystemRoot%\System32\Wbem;%SYSTEMROOT%\System32\WindowsPowerShell\v1.0\;%SYSTEMROOT%\System32\OpenSSH\;C:\Program Files\dotnet;C:\Python;C:\Python\Scripts;C:\Program Files\ffmpeg'
        PSModulePath = '%ProgramFiles%\WindowsPowerShell\Modules;%SystemRoot%\system32\WindowsPowerShell\v1.0\Modules'; TEMP = '%SystemRoot%\TEMP'; TMP = '%SystemRoot%\TEMP'; USERNAME = 'SYSTEM'; windir = '%SystemRoot%'
        DOTNET_ROOT = 'C:\Program Files\dotnet'; DOTNET_CLI_TELEMETRY_OPTOUT = '1'; DOTNET_NOLOGO = '1'; NuGetAudit = 'false'
    }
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
    foreach ($hive in 'SAM', 'SECURITY', 'SOFTWARE') { [RooIndustriesOfflineHive]::Save('RooIndustriesVm' + $hive, (Join-Path $v ('Windows\System32\config\' + $hive))) }
    Dismount-BuildHives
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
    Set-Content -LiteralPath (Join-Path $target 'ready') -Value $build
    $complete = $true
} catch {
    Write-Host ('The image build stopped: ' + ($_ | Out-String).Trim())
    throw
} finally {
    if ($buildVm) { Stop-VM -VM $buildVm -TurnOff -Force -ErrorAction SilentlyContinue; Remove-VM -VM $buildVm -Force -ErrorAction SilentlyContinue }
    if ((Get-BuildVm $work $buildMark.token).Count) { throw "The build VM could not be removed, so $work is kept for the next build to remove." }
    Dismount-BuildHives
    if ($mounted) { Dismount-OwnedDisk $vhd }
    if ($shadowId) { Remove-BuildShadow $shadowId }
    Remove-OwnedTree $work
    if (-not $complete) { Remove-OwnedTree $target }
    Assert-ShadowCopiesKept $copiesBefore 'the validation image was built'
}
} finally { $building.Dispose() }
Step "Base image ready: $target (listing: $(Join-Path $target 'listing.txt'))"
return $target
