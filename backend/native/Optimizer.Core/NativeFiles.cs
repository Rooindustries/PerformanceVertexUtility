#nullable enable
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

internal readonly record struct HandleInfo(FileAttributes Attributes, long Length, long LastWriteTicks, uint Links, long CreationTicks)
{
    public bool IsLink => Attributes.HasFlag(FileAttributes.ReparsePoint);
    public bool IsDirectory => Attributes.HasFlag(FileAttributes.Directory);
}

internal static class NativeFiles
{
    private const uint ReadData = 0x1, ReadAttributes = 0x80, WriteAttributes = 0x100, Delete = 0x10000, ReadControl = 0x20000, Synchronize = 0x100000, GenericRead = 0x80000000, GenericWrite = 0x40000000;
    private const uint ShareAll = 0x7, CreateNew = 1, OpenExisting = 3;
    private const int FileExists = 80;
    private const int DeletePending = unchecked((int)0xC0000056), AccessDenied = unchecked((int)0x80070005);
    private const uint BackupSemantics = 0x02000000, OpenReparsePoint = 0x00200000, NoRecallAnonymous = 0x00100000;
    public const FileAttributes Placeholder = (FileAttributes)(0x1000 | 0x40000 | 0x400000);
    public const FileAttributes Preserved = FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.System | FileAttributes.NotContentIndexed | FileAttributes.Archive;

    static NativeFiles() => RtlGetLastNtStatus();

    public static string Extended(string path)
    {
        if (path.Length < 240 || path.StartsWith(@"\\?\", StringComparison.Ordinal)) return path;
        var full = Path.GetFullPath(path);
        return full.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\UNC\" + full[2..] : @"\\?\" + full;
    }

    private static SafeFileHandle Open(string path, uint access, uint share, uint flags)
    {
        var handle = CreateFile(Extended(path), access, share, IntPtr.Zero, OpenExisting, flags, IntPtr.Zero);
        if (!handle.IsInvalid) return handle;
        var error = Marshal.GetLastWin32Error();
        handle.Dispose();
        throw Fail(error, path);
    }

    private static Exception Fail(int error, string path) => error switch
    {
        2 => new FileNotFoundException(new Win32Exception(error).Message, path),
        3 => new DirectoryNotFoundException(new Win32Exception(error).Message),
        5 => new UnauthorizedAccessException(new Win32Exception(error).Message),
        206 => new PathTooLongException(new Win32Exception(error).Message),
        _ => new IOException(new Win32Exception(error).Message, unchecked((int)(0x80070000 | (uint)error))),
    };

    public enum Presence { Present, Missing, DeletePending }

    public static bool Missing(Win32Exception error) => error.NativeErrorCode is 2 or 3;
    public static bool Pending(Exception error) => error is Win32Exception && error.Message.EndsWith("NTSTATUS 0xC0000056", StringComparison.Ordinal);

    internal static bool Gone(SafeFileHandle volume, string parentId, string id)
    {
        SafeFileHandle OpenId(string value) => OpenFileById(volume, new FileIdDescriptor(value), ReadAttributes, ShareAll, IntPtr.Zero, BackupSemantics | OpenReparsePoint);
        using var handle = OpenId(id);
        if (!handle.IsInvalid) return false;
        var status = RtlGetLastNtStatus();
        var error = Marshal.GetLastWin32Error();
        if (status == DeletePending) return false;
        if (error is 2 or 3) return true;
        if (error == 87 && status == unchecked((int)0xC000000D))
        {
            using var parent = OpenId(parentId);
            if (!parent.IsInvalid) return true;
        }
        throw new Win32Exception(error);
    }

    public static Presence Probe(string path)
    {
        using var handle = CreateFile(Extended(path), ReadAttributes, ShareAll, IntPtr.Zero, OpenExisting, BackupSemantics | OpenReparsePoint, IntPtr.Zero);
        if (!handle.IsInvalid) return Presence.Present;
        var status = RtlGetLastNtStatus();
        if (Marshal.GetLastWin32Error() is 2 or 3) return Presence.Missing;
        return status == DeletePending ? Presence.DeletePending : Presence.Present;
    }

#if GOVERNOR_TEST_HOOKS
    internal static Action<SafeFileHandle>? ReadOnlyCleared { get; set; }

    public static uint? Names(string path)
    {
        using var publication = new RooIndustries.Storage.Publication(path);
        var flags = BackupSemantics | OpenReparsePoint;
        using var handle = CreateFile(Extended(path), ReadAttributes, ShareAll, IntPtr.Zero, OpenExisting, flags, IntPtr.Zero);
        if (!handle.IsInvalid) return Info(handle).Links;
        return RtlGetLastNtStatus() == DeletePending || Marshal.GetLastWin32Error() is 2 or 3 ? null : 0;
    }

#endif
    public static FileStream OpenOrCreate(string path, FileAccess access, FileShare share, out bool created)
    {
        var rights = (access.HasFlag(FileAccess.Read) ? GenericRead : 0) | (access.HasFlag(FileAccess.Write) ? GenericWrite : 0);
        var handle = CreateFile(Extended(path), rights | Delete, (uint)share, IntPtr.Zero, CreateNew, 0, IntPtr.Zero);
        var error = Marshal.GetLastWin32Error();
        created = !handle.IsInvalid;
        if (!created && error == FileExists)
        {
            handle.Dispose();
            handle = CreateFile(Extended(path), rights, (uint)share, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero);
            error = Marshal.GetLastWin32Error();
        }
        if (!handle.IsInvalid) return new FileStream(handle, access, 0);
        handle.Dispose();
        throw Fail(error, path);
    }

    public static bool OpenedAt(FileStream file, bool created, string expected)
    {
        var at = false;
        try { at = RooIndustries.Storage.Publication.OpenedAt(file.SafeFileHandle, expected); }
        finally { if (!at && created) DeleteHandle(file.SafeFileHandle); }
        return at;
    }

    public static SafeFileHandle OpenDirectory(string path, bool forDelete = false)
        => Open(path, ReadAttributes | ReadControl | Synchronize | 0x1 | (forDelete ? Delete | WriteAttributes : 0), ShareAll, BackupSemantics | OpenReparsePoint);

    public static SafeFileHandle OpenFile(string path, bool forDelete = false)
        => Open(path, ReadData | ReadAttributes | ReadControl | Synchronize | (forDelete ? Delete | WriteAttributes : 0), ShareAll, OpenReparsePoint | NoRecallAnonymous);

    public static SafeFileHandle OpenEntry(string path, bool forDelete)
        => Open(path, ReadAttributes | ReadControl | Synchronize | (forDelete ? Delete | WriteAttributes : 0), ShareAll, BackupSemantics | OpenReparsePoint | NoRecallAnonymous);

    // Follows links, and asks only for what naming the file needs, so a share that refuses reading still answers.
    public static SafeFileHandle OpenTarget(string path) => Open(path, ReadAttributes | Synchronize, ShareAll, BackupSemantics);

    // A share that won't name a file still opened it by its network path, the path Windows reports for a program started from there.
    public static string? NetworkPath(SafeFileHandle handle, string path)
    {
        if (GetFileType(handle) != 1) return null;
        path = Plain(path);
        return path.StartsWith(@"\\", StringComparison.Ordinal) && !path.StartsWith(@"\\.\", StringComparison.Ordinal) && !path.StartsWith(@"\\?\", StringComparison.Ordinal) ? Path.GetFullPath(path) : UniversalPath(path);
    }

    public static string? UniversalPath(string path)
    {
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\' || GetDriveType(path[..3]) != 4) return null;
        var size = 1024u;
        for (var attempt = 0; attempt < 2; attempt++)
        {
            var buffer = Marshal.AllocHGlobal((int)size);
            try
            {
                var result = WNetGetUniversalName(path, 1, buffer, ref size);
                if (result == 0) return Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer));
                if (result != 234) return null;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        return null;
    }

    public static HandleInfo Info(SafeFileHandle handle)
    {
        if (!GetFileInformationByHandle(handle, out var information)) throw Fail(Marshal.GetLastWin32Error(), "");
        return new((FileAttributes)information.Attributes, ((long)information.SizeHigh << 32) | information.SizeLow, information.Write, information.Links, information.Creation);
    }

    public static string? Identity(SafeFileHandle handle)
    {
        var information = new byte[24];
        if (!GetFileInformationByHandleEx(handle, 18, information, 24)) return null;
        var id = information.AsSpan(8);
        return id.IndexOfAnyExcept((byte)0) < 0 || id.IndexOfAnyExcept((byte)0xFF) < 0 ? null : Convert.ToHexString(information);
    }

    public static string? FinalPath(SafeFileHandle handle, uint flags = 0) => RooIndustries.Storage.Publication.FinalPath(handle, flags);

    public static bool Inside(string? path, string folder)
        => path is not null && path.Length > folder.Length + 1 && path.StartsWith(folder, StringComparison.OrdinalIgnoreCase) && path[folder.Length] == Path.DirectorySeparatorChar;

    public static bool SameFinalPath(string? left, string? right)
        => left is not null && right is not null && string.Equals(left.TrimEnd(Path.DirectorySeparatorChar), right.TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase);

    public static SecurityIdentifier? Owner(SafeFileHandle handle)
    {
        if (GetSecurityInfo(handle, 1, 1, out var owner, out _, out _, out _, out var descriptor) != 0) return null;
        try { return owner == IntPtr.Zero ? null : new SecurityIdentifier(owner); }
        finally { LocalFree(descriptor); }
    }

    public static byte[]? SecurityDescriptor(SafeFileHandle handle)
    {
        GetKernelObjectSecurity(handle, 7, null, 0, out var needed);
        if (needed == 0 || needed > 1 << 20) return null;
        var buffer = new byte[needed];
        return GetKernelObjectSecurity(handle, 7, buffer, needed, out _) ? buffer : null;
    }

    internal static bool HasExtraData(SafeFileHandle handle) => HasExtraStreams(handle) || HasExtendedAttributes(handle);

    public static bool HasExtraStreams(SafeFileHandle handle)
    {
        var size = 4096;
        while (true)
        {
            var buffer = Marshal.AllocHGlobal(size);
            try
            {
                if (!GetFileInformationByHandleEx(handle, 7, buffer, (uint)size))
                {
                    var error = Marshal.GetLastWin32Error();
                    if (error == 234) { size *= 4; if (size > 1 << 24) return true; continue; }
                    if (error == 38) return false;
                    throw Fail(error, "");
                }
                var offset = 0; var count = 0;
                while (true)
                {
                    var next = Marshal.ReadInt32(buffer, offset);
                    var nameLength = Marshal.ReadInt32(buffer, offset + 4);
                    var name = Marshal.PtrToStringUni(buffer + offset + 24, nameLength / 2);
                    if (!string.Equals(name, "::$DATA", StringComparison.OrdinalIgnoreCase)) count++;
                    if (next == 0) break;
                    offset += next;
                }
                return count > 0;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
    }

    public static bool HasExtendedAttributes(SafeFileHandle handle)
    {
        const int easNotSupported = unchecked((int)0xC000004F);
        var status = NtQueryInformationFile(handle, out var result, out var size, sizeof(uint), 7);
        if (status == easNotSupported) return false;
        if (status != 0 || result.Information != sizeof(uint))
            throw new IOException("Windows could not check the file's extended attributes.");
        return size != 0;
    }

    public static bool DeleteHandle(SafeFileHandle handle)
    {
        var flags = 0x11u;
        return SetFileInformationByHandle(handle, 21, ref flags, 4) || DispositionRefused() && ClassicDelete(handle) is null;
    }

    public static Exception? ClassicDelete(SafeFileHandle handle)
    {
        var size = (uint)Marshal.SizeOf<BasicInformation>();
        if (!GetFileInformationByHandleEx(handle, 0, out BasicInformation original, size)) return Win32Error("GetFileInformationByHandleEx(FileBasicInfo)");
        if ((original.Attributes & 1) == 0) return Disposition(handle);
        SafeFileHandle reopened;
        try { reopened = FileLease.Reopen(handle, WriteAttributes | Synchronize); }
        catch (Win32Exception error) { return error; }
        using var attributes = reopened;
        var cleared = new BasicInformation { Attributes = WithoutReadOnly(original.Attributes) };
        if (!SetFileInformationByHandle(attributes, 0, ref cleared, size)) return Win32Error("SetFileInformationByHandle(FileBasicInfo) clearing read-only");
#if GOVERNOR_TEST_HOOKS
        ReadOnlyCleared?.Invoke(handle);
#endif
        var deleted = Disposition(handle);
        if (deleted is null && DeletePendingOn(handle)) return null;
        var back = new BasicInformation { Attributes = Settable(original.Attributes) };
        if (SetFileInformationByHandle(attributes, 0, ref back, size)) return deleted;
        var restore = Win32Error("SetFileInformationByHandle(FileBasicInfo) putting the original attributes back");
        return new IOException((deleted is null ? "" : new Win32Exception(deleted.NativeErrorCode).Message + " ") + "The original attributes could not be put back: " + new Win32Exception(restore.NativeErrorCode).Message,
            (Exception?)deleted ?? restore);
    }

    internal static uint WithoutReadOnly(uint attributes) => Settable(attributes & ~(uint)FileAttributes.ReadOnly);
    private static uint Settable(uint attributes) => attributes is 0 ? (uint)FileAttributes.Normal : attributes;

    private static Win32Exception? Disposition(SafeFileHandle handle)
    {
        var disposition = 1u;
        return SetFileInformationByHandle(handle, 4, ref disposition, 4) ? null : Win32Error("SetFileInformationByHandle(FileDispositionInfo)");
    }

    private static Win32Exception Win32Error(string api)
    {
        var error = Marshal.GetLastWin32Error();
        return new Win32Exception(error, api + " failed with Win32 " + error + ": " + new Win32Exception(error).Message);
    }

    private static bool DeletePendingOn(SafeFileHandle handle)
    {
        var standard = new byte[24];
        return GetFileInformationByHandleEx(handle, 1, standard, 24) && standard[20] != 0;
    }

    public static bool DispositionRefused() => Marshal.GetLastWin32Error() is 1 or 50 or 87;

    public static FileStream OpenLock(string path)
    {
        for (var attempt = 0; ; attempt++)
        {
            try { return TryOpenLock(path); }
            catch (Exception error) when (error.HResult == AccessDenied)
            {
                if (attempt >= 40)
                {
                    if (Probe(path) == Presence.DeletePending) throw Fail(32, path);
                    throw;
                }
            }
            Thread.Sleep(25);
        }
    }

    private static FileStream TryOpenLock(string path)
    {
        using var publication = new RooIndustries.Storage.Publication(path);
        using var directory = OpenDirectory(Path.GetDirectoryName(path)!);
        var directoryInfo = Info(directory);
        if (directoryInfo.IsLink || !directoryInfo.IsDirectory) throw new UnauthorizedAccessException("The folder for " + Path.GetFileName(path) + " is a link, so it is not trusted.");
        var directoryFinal = FinalPath(directory);
        var handle = CreateFile(Extended(path), GenericRead | 0x40000000 | Delete, 0, IntPtr.Zero, 4, OpenReparsePoint, IntPtr.Zero);
        if (handle.IsInvalid)
        {
            var error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw Fail(error, path);
        }
        try
        {
            var info = Info(handle);
            var final = FinalPath(handle);
            if (info.IsLink || info.IsDirectory || info.Links != 1 || final is null || !SameFinalPath(Path.GetDirectoryName(final), directoryFinal) || !string.Equals(Path.GetFileName(final), Path.GetFileName(path), StringComparison.OrdinalIgnoreCase))
                throw new UnauthorizedAccessException(Path.GetFileName(path) + " is not a plain file inside its folder, so it is not trusted.");
            return new LockStream(handle);
        }
        catch { handle.Dispose(); throw; }
    }

    private sealed class LockStream : FileStream
    {
        private readonly SafeFileHandle _handle;
        public LockStream(SafeFileHandle handle) : base(handle, FileAccess.ReadWrite, 4096) { _handle = handle; }
        protected override void Dispose(bool disposing)
        {
            if (disposing && !_handle.IsClosed) DeleteHandle(_handle);
            base.Dispose(disposing);
        }
    }

    // The same path without its \\?\ prefix, so \\?\C:\... and \\?\UNC\server\share\... compare equal to C:\... and \\server\share\.... Links aren't followed.
    public static string Plain(string path)
        => path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase) ? @"\\" + path[8..]
            : path.Length >= 7 && path.StartsWith(@"\\?\", StringComparison.Ordinal) && char.IsAsciiLetter(path[4]) && path[5] == ':' && path[6] == '\\' ? path[4..] : path;

    public static string Normalize(string path) => path.StartsWith(@"\\?\", StringComparison.Ordinal) && !path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase) ? path[4..] : path;

    internal enum PathWalk { Local, Absent, OffComputer, Unknown }

    public static (PathWalk Walk, string? Path, FileAttributes Attributes, bool Pending) ResolvedPath(string path)
    {
        var links = 0;
        try
        {
            var (walk, handle) = Walk(path, ref links);
            using (handle)
            {
                if (handle is null) return (walk == PathWalk.Absent && links != 0 ? PathWalk.Unknown : walk, null, 0, false);
                return FinalPath(handle) is { } final ? (PathWalk.Local, Normalize(final), Info(handle).Attributes | (links == 0 ? 0 : FileAttributes.ReparsePoint), false) : (PathWalk.Unknown, null, 0, false);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or Win32Exception or InvalidDataException) { return (PathWalk.Unknown, null, 0, Pending(error)); }
    }

    public static (string Name, FileAttributes Attributes)[] ReadDirectory(string path)
    {
        var links = 0;
        var (walk, handle) = Walk(path, ref links, true);
        using (handle)
        {
            if (handle is not null && Info(handle).IsDirectory) return FileLease.DirectoryEntries(handle);
            if (walk == PathWalk.Absent && links == 0) return [];
            throw new InvalidDataException("This directory could not be opened safely on a local fixed drive.");
        }
    }

    private static (PathWalk Walk, SafeFileHandle? Handle) Walk(string path, ref int links, bool directory = false)
    {
        path = path.Replace('/', '\\');
        if (path.StartsWith(@"\\?\", StringComparison.Ordinal) || path.StartsWith(@"\??\", StringComparison.Ordinal)) path = path[4..];
        if (path.Contains('\0')) return (PathWalk.Unknown, null);
        var (state, root) = LocalRoot(path);
        if (root is null) return (state, null);
        path = Path.GetFullPath(path);
        return WalkLocal(root, path[3..], ref links, directory);
    }

    private static (PathWalk Walk, SafeFileHandle? Handle) WalkLocal(string root, string relative, ref int links, bool directory)
    {
#pragma warning disable CA2000
        SafeFileHandle? current = Open(root, ReadAttributes | Synchronize | (directory ? ReadData : 0), ShareAll, BackupSemantics | OpenReparsePoint | NoRecallAnonymous);
#pragma warning restore CA2000
        try
        {
            foreach (var part in relative.Split('\\', StringSplitOptions.RemoveEmptyEntries))
            {
                SafeFileHandle? child;
                try { child = directory ? FileLease.OpenDirectoryChild(current, part) : FileLease.OpenMetadataChild(current, part); }
                catch (Win32Exception error) when (Missing(error)) { return (PathWalk.Absent, null); }
                try
                {
                    if (Info(child).IsLink)
                    {
                        if (++links > 16 || LinkTarget(child) is not { } link) return (PathWalk.Unknown, null);
                        var resolved = link.Relative ? WalkRelative(current, link.Target, ref links, directory) : Walk(link.Target, ref links, directory);
                        if (resolved.Handle is null) return resolved;
                        child.Dispose(); child = resolved.Handle;
                    }
                    current.Dispose(); current = child; child = null;
                }
                finally { child?.Dispose(); }
            }
            var result = current; current = null;
            return (PathWalk.Local, result);
        }
        finally { current?.Dispose(); }
    }

    private static (PathWalk Walk, SafeFileHandle? Handle) WalkRelative(SafeFileHandle parent, string target, ref int links, bool directory)
    {
        if (Path.IsPathRooted(target)) return (PathWalk.Unknown, null);
        var native = FinalPath(parent, 2);
        const string prefix = @"\Device\HarddiskVolume";
        if (native is null || !native.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return (PathWalk.Unknown, null);
        var separator = native.IndexOf('\\', prefix.Length);
        if (separator <= prefix.Length || !native[prefix.Length..separator].All(char.IsAsciiDigit)) return (PathWalk.Unknown, null);
        var relative = Path.GetFullPath(@"C:\" + native[(separator + 1)..] + "\\" + target)[3..];
        return WalkLocal(@"\\?\GLOBALROOT" + native[..(separator + 1)], relative, ref links, directory);
    }

    private static (string Target, bool Relative)? LinkTarget(SafeFileHandle handle)
    {
        var data = new byte[16384];
        if (!DeviceIoControl(handle, 0x900A8, IntPtr.Zero, 0, data, (uint)data.Length, out var length, IntPtr.Zero) || length < 16) return null;
        var tag = BitConverter.ToUInt32(data, 0);
        var start = tag == 0xA0000003 ? 16 : tag == 0xA000000C ? 20 : 0;
        var size = BitConverter.ToUInt16(data, 4) + 8;
        if (start == 0 || size < start || size > length) return null;
        var offset = BitConverter.ToUInt16(data, 8);
        var count = BitConverter.ToUInt16(data, 10);
        var flags = tag == 0xA000000C ? BitConverter.ToUInt32(data, 16) : 0;
        if ((offset & 1) != 0 || count == 0 || (count & 1) != 0 || start + offset + count > size || flags > 1) return null;
        return (new string(MemoryMarshal.Cast<byte, char>(data.AsSpan(start + offset, count))), flags == 1);
    }

    private static (PathWalk Walk, string? Root) LocalRoot(string path)
    {
        if (path.StartsWith(@"\\", StringComparison.Ordinal) || path.StartsWith(@"UNC\", StringComparison.OrdinalIgnoreCase)) return (PathWalk.OffComputer, null);
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\') return (PathWalk.Unknown, null);
        var device = new StringBuilder(32768);
        if (QueryDosDevice(path[..2], device, (uint)device.Capacity) == 0) return (PathWalk.Unknown, null);
        var mapping = device.ToString();
        const string local = @"\Device\HarddiskVolume";
        if (!mapping.StartsWith(local, StringComparison.OrdinalIgnoreCase) || mapping.Length == local.Length || !mapping[local.Length..].All(char.IsAsciiDigit)) return (PathWalk.Unknown, null);
        var root = @"\\?\GLOBALROOT" + mapping + "\\";
        try
        {
            return GetDriveType(root) switch
            {
                3 => (PathWalk.Local, root),
                2 or 4 or 5 or 6 => (PathWalk.OffComputer, null),
                _ => (PathWalk.Unknown, null),
            };
        }
        catch (Exception error) when (error is IOException or ArgumentException or UnauthorizedAccessException) { return (PathWalk.Unknown, null); }
    }

    public static byte[]? ReadBounded(string folder, string name, int limit, out string? refusal)
    {
        refusal = null;
        folder = PolicyRootSecurity.Normalize(folder);
        SafeFileHandle directory;
        try { directory = OpenDirectory(folder); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { refusal = error is DirectoryNotFoundException or FileNotFoundException ? null : error.Message; return null; }
        using (directory)
        {
            var directoryInfo = Info(directory);
            if (directoryInfo.IsLink || !directoryInfo.IsDirectory) { refusal = "The folder is a link, so it is not trusted."; return null; }
            var final = FinalPath(directory);
            if (final is null || !SameFinalPath(Normalize(final), PolicyRootSecurity.CanonicalPath(folder))) { refusal = "The folder resolves somewhere else, so it is not trusted."; return null; }
            SafeFileHandle file;
            try { file = OpenFile(Path.Combine(folder, name)); }
            catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { return null; }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { refusal = error.Message; return null; }
            using (file)
            {
                var info = Info(file);
                var path = FinalPath(file);
                if (info.IsLink || info.IsDirectory || info.Attributes.HasFlag(FileAttributes.Device) || info.Attributes.HasFlag(Placeholder) || !Inside(path, final.TrimEnd(Path.DirectorySeparatorChar)) || !string.Equals(Path.GetFileName(path), name, StringComparison.OrdinalIgnoreCase))
                { refusal = "The file is not a plain file inside its folder, so it is not trusted."; return null; }
                if (info.Length > limit) { refusal = "The file is larger than " + limit + " bytes, so it is not trusted."; return null; }
                var bytes = new byte[info.Length];
                using var stream = new FileStream(new SafeFileHandle(file.DangerousGetHandle(), false), FileAccess.Read, 1, false);
                var read = 0;
                while (read < bytes.Length) { var count = stream.Read(bytes, read, bytes.Length - read); if (count == 0) break; read += count; }
                return read == bytes.Length ? bytes : bytes[..read];
            }
        }
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct ByHandle
    {
        public uint Attributes;
        public long Creation, Access, Write;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BasicInformation { public long Creation, Access, Write, Change; public uint Attributes; }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoStatus { public IntPtr Status, Information; }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct FileIdDescriptor(string id)
    {
        public readonly uint Size = 24, Type = 2;
        public readonly Guid Id = new(Convert.FromHexString(id));
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeFileHandle OpenFileById(SafeFileHandle volume, in FileIdDescriptor id, uint access, uint share, IntPtr security, uint flags);
    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out ByHandle information);
    [DllImport("kernel32.dll", EntryPoint = "QueryDosDeviceW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint QueryDosDevice(string name, StringBuilder target, uint length);
    [DllImport("kernel32.dll")]
    private static extern uint GetFileType(SafeFileHandle handle);
    [DllImport("kernel32.dll", EntryPoint = "GetDriveTypeW", CharSet = CharSet.Unicode)]
    private static extern uint GetDriveType(string root);
    [DllImport("mpr.dll", EntryPoint = "WNetGetUniversalNameW", CharSet = CharSet.Unicode)]
    private static extern uint WNetGetUniversalName(string path, uint level, IntPtr buffer, ref uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(SafeFileHandle handle, uint control, IntPtr input, uint inputLength, byte[] output, uint outputLength, out uint returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, IntPtr buffer, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, byte[] buffer, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, out BasicInformation value, uint size);
    [DllImport("kernel32.dll", EntryPoint = "SetFileInformationByHandle", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, ref uint value, uint size);
    [DllImport("kernel32.dll", EntryPoint = "SetFileInformationByHandle", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, ref BasicInformation value, uint size);
    [DllImport("advapi32.dll")]
    private static extern uint GetSecurityInfo(SafeFileHandle handle, int objectType, uint information, out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr descriptor);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[]? descriptor, uint length, out uint needed);
    [DllImport("ntdll.dll")]
    private static extern int RtlGetLastNtStatus();
    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationFile(SafeFileHandle handle, out IoStatus status, out uint information, uint length, int kind);
}
