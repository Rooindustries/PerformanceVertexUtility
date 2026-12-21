#nullable enable
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

public sealed class FileLease : IDisposable
{
    private const uint ReadData = 1, ReadAttributes = 0x80, WriteAttributes = 0x100, Delete = 0x10000,
        ReadControl = 0x20000, WriteDacl = 0x40000, WriteOwner = 0x80000, Synchronize = 0x100000;
    private const string Reservation = "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)";
    private static readonly GCHandle AdminsOnly = GCHandle.Alloc(Descriptor(Reservation), GCHandleType.Pinned);
    private readonly List<SafeFileHandle> _ancestors = new();
    private readonly Dictionary<string, SafeFileHandle> _streams = new(StringComparer.OrdinalIgnoreCase);
    private readonly SafeFileHandle _handle;
    private readonly bool _writable;
    public string Path { get; }

    private FileLease(string path, bool writable, bool create, bool directory, bool restore, bool shareDelete = false, bool policy = false, bool content = false, bool owner = false, bool attributes = false, bool protect = false, FileIdentity? expectedParent = null)
    {
        Path = NormalizePath(path);
        _writable = writable;
        try
        {
            var root = System.IO.Path.GetPathRoot(Path)!;
            if (GetDriveType(root) == 4) throw new InvalidDataException("Network drives are outside this file recovery contract.");
            var parent = CreateFile("\\\\?\\" + root, ReadData | ReadAttributes | Synchronize, shareDelete ? 7u : 3u, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            if (parent.IsInvalid) { parent.Dispose(); Fail("CreateFile(root)"); }
            _ancestors.Add(parent);
            var parts = Path[root.Length..].Split('\\');
            for (var index = 0; index < parts.Length; index++)
            {
                var final = index == parts.Length - 1;
                if (final && expectedParent is not null && Identity(parent) != expectedParent)
                    throw new InvalidDataException(FileCleanupEngine.KeptAtRestore + System.IO.Path.GetDirectoryName(Path) + " was kept, and its backup stays for recovery.");
                var access = ReadData | ReadAttributes | Synchronize;
                if (final) access |= ReadControl | (writable ? Delete : 0);
                if (final && restore) access |= (create ? 2u : 0u) | WriteAttributes | WriteDacl | WriteOwner;
                if (final && policy) access = ReadAttributes | ReadControl | Synchronize | (writable ? WriteDacl : 0);
                if (final && owner) access |= WriteOwner;
                if (final && content) access = ReadData | ReadAttributes | ReadControl | Synchronize | (writable ? 2u | WriteAttributes : 0u);
                if (final && attributes) access = ReadAttributes | WriteAttributes | Synchronize;
                var handle = OpenRelative(parent, parts[index], access, shareDelete ? 7u : final ? 1u : 3u, final && create ? 2u : 1u,
                    0x00200020 | (policy || restore && !create ? 0x4000u : 0u) | (final && create ? directory ? 1u : 0x40u : 0u), final && protect);
                try { RequireOrdinary(handle); } catch { handle.Dispose(); throw; }
                if (final) { _handle = handle; return; }
                if ((Basic(handle).FileAttributes & 0x10) == 0) { handle.Dispose(); throw new InvalidDataException("A file replaced a path ancestor."); }
                _ancestors.Add(handle);
                parent = handle;
            }
            throw new InvalidDataException("A volume root cannot be a cleanup target.");
        }
        catch { foreach (var handle in _ancestors.AsEnumerable().Reverse()) handle.Dispose(); throw; }
    }

    public static FileLease Open(string path, bool writable = false) => new(path, writable, false, false, false);
    public static FileLease Create(string path, bool directory, FileIdentity? expectedParent = null) => new(path, true, true, directory, true, expectedParent: expectedParent);
    public static FileLease CreateProtected(string path, bool directory, FileIdentity? expectedParent = null) =>
        new(path, true, true, directory, true, protect: true, expectedParent: expectedParent);
    public void Protect() { if (!SetKernelObjectSecurity(_handle, 5, (byte[])AdminsOnly.Target!)) Fail("SetKernelObjectSecurity(protect)"); }
    public static FileLease OpenForRestore(string path, FileIdentity? expectedParent = null) => WithBackupRights(() => new FileLease(path, true, false, false, true, expectedParent: expectedParent));
    public static FileLease OpenAttributes(string path) => new(path, false, false, false, false, shareDelete: true, policy: true, attributes: true);
    public static FileLease OpenPolicy(string path, bool writable = false, bool owner = false) => new(path, writable, false, false, false, policy: true, owner: owner);
    public void SetOwner(byte[] sid)
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot change ownership.");
        var pin = GCHandle.Alloc(sid, GCHandleType.Pinned);
        try
        {
            var status = SetSecurityInfo(_handle, 1, 1, pin.AddrOfPinnedObject(), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            if (status != 0) throw new Win32Exception((int)status, "SetSecurityInfo(owner) failed: " + status);
        }
        finally { pin.Free(); }
    }
    public static FileLease OpenContent(string path, bool writable = false) => new(path, writable, false, false, false, content: true);
    public byte[] ReadContent()
    {
        var size = Standard(_handle);
        if (size.Directory || size.EndOfFile > 262144) throw new InvalidDataException("This file control requires a regular file no larger than 256 KiB.");
        using var borrowed = new SafeFileHandle(_handle.DangerousGetHandle(), ownsHandle: false);
        using var input = new FileStream(borrowed, FileAccess.Read);
        input.Position = 0;
        var data = new byte[checked((int)size.EndOfFile)]; input.ReadExactly(data); return data;
    }
    public void WriteContent(byte[] data)
    {
        if (!_writable || data.Length > 262144) throw new InvalidDataException("A reviewed writable file of at most 256 KiB is required.");
        var attributes = Basic(_handle).FileAttributes;
        using var borrowed = new SafeFileHandle(_handle.DangerousGetHandle(), ownsHandle: false);
        using var output = new FileStream(borrowed, FileAccess.Write);
        output.Position = 0; output.Write(data); output.SetLength(data.Length); output.Flush(flushToDisk: true);
        if (Basic(_handle).FileAttributes != attributes)
        {
            var metadata = new FileBasicInfo { FileAttributes = attributes };
            if (!SetBasicInformation(_handle, 0, ref metadata, Marshal.SizeOf<FileBasicInfo>())) Fail("SetFileInformationByHandle(content attributes)");
        }
    }

    public (FileIdentity Identity, long CreationTime, byte[] Security, uint Attributes) ReadPolicy()
    {
        RequireOrdinary(_handle);
        using var publication = new RooIndustries.Storage.Publication(Path);
        if (!Standard(_handle).Directory && Standard(_handle).NumberOfLinks != 1) throw new InvalidDataException("Hard-linked file permissions require a separate review.");
        var basic = Basic(_handle);
        return (Identity(_handle), basic.CreationTime, ReadSecurity(_handle), basic.FileAttributes);
    }
    public void SetDacl(byte[] dacl)
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot change permissions.");
        var current = new RawSecurityDescriptor(ReadSecurity(_handle), 0);
        var inheritance = current.ControlFlags & (ControlFlags.DiscretionaryAclAutoInheritRequired | ControlFlags.DiscretionaryAclAutoInherited | ControlFlags.DiscretionaryAclProtected);
        if ((inheritance & ControlFlags.DiscretionaryAclAutoInherited) != 0) inheritance |= ControlFlags.DiscretionaryAclAutoInheritRequired;
        var descriptor = new RawSecurityDescriptor(inheritance | ControlFlags.DiscretionaryAclPresent, null, null, null, new RawAcl(dacl, 0));
        var bytes = new byte[descriptor.BinaryLength]; descriptor.GetBinaryForm(bytes, 0);
        if (!SetKernelObjectSecurity(_handle, 4, bytes)) Fail("SetKernelObjectSecurity(DACL)");
    }

    public static string ResolveExclusionPath(string path)
    {
        if (!System.IO.Path.IsPathFullyQualified(path)) throw new InvalidDataException("An exclusion needs an absolute local path.");
        var full = NormalizePath(path);
        var current = full;
        while (current.Length > 3)
        {
            try
            {
                using var lease = new FileLease(current, false, false, false, false, shareDelete: true);
                return CanonicalName(lease._handle).TrimEnd('\\') + full[current.Length..];
            }
            catch (Win32Exception error) when (error.NativeErrorCode is 2 or 3) { current = System.IO.Path.GetDirectoryName(current)!; }
        }
        using var root = CreateFile("\\\\?\\" + current, ReadAttributes | Synchronize, 3, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (root.IsInvalid) Fail("CreateFile(exclusion volume)");
        return CanonicalName(root).TrimEnd('\\') + "\\" + full[3..];
    }

    public FileSnapshot Capture()
    {
        RequireOrdinary(_handle);
        var basic = Basic(_handle);
        using var publication = new RooIndustries.Storage.Publication(Path);
        var standard = Standard(_handle);
        if (!standard.Directory && standard.NumberOfLinks != 1) throw new InvalidDataException("Hard-linked files require a separate ownership review.");
        var canonical = CanonicalName(_handle);
        return new()
        {
            Path = Path, CanonicalPath = canonical, Identity = Identity(_handle), Directory = standard.Directory,
            Attributes = basic.FileAttributes, Links = standard.NumberOfLinks, Length = standard.Directory ? 0 : standard.EndOfFile,
            CreationTime = basic.CreationTime, LastWriteTime = basic.LastWriteTime, LastAccessTime = basic.LastAccessTime,
            Security = ReadSecurity(_handle), SecurityCoverage = 7, Streams = ReadStreams(canonical, standard.Directory),
        };
    }

    public string[] Children()
    {
        if (!Standard(_handle).Directory) return [];
        return DirectoryEntries(_handle).Select(entry => { RequireComponent(entry.Name); return System.IO.Path.Combine(Path, entry.Name); }).ToArray();
    }

    internal static (string Name, FileAttributes Attributes)[] DirectoryEntries(SafeFileHandle directory)
    {
        var names = new List<(string Name, FileAttributes Attributes)>();
        for (var restart = true; ReadBatch(directory, restart, names); restart = false)
            if (names.Count > 100000) throw new InvalidDataException("Directory exceeds the cleanup enumeration limit.");
        return names.OrderBy(entry => entry.Name, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private static bool ReadBatch(SafeFileHandle directory, bool restart, List<(string Name, FileAttributes Attributes)> names)
    {
        const int capacity = 65536;
        var buffer = Marshal.AllocHGlobal(capacity);
        try
        {
            if (!GetFileInformationByHandleEx(directory, restart ? 20 : 19, buffer, capacity))
            {
                var error = Marshal.GetLastWin32Error();
                if (error == 18) return false;
                throw new Win32Exception(error, "Directory-handle enumeration failed: " + error);
            }
            var offset = 0;
            while (true)
            {
                if (offset < 0 || offset > capacity - 88) throw new InvalidDataException("Invalid directory record boundary.");
                var entry = buffer + offset;
                var next = Marshal.ReadInt32(entry);
                var length = Marshal.ReadInt32(entry, 60);
                if (length < 0 || length % 2 != 0 || length > capacity - offset - 88) throw new InvalidDataException("Invalid directory filename length.");
                var name = Marshal.PtrToStringUni(entry + 88, length / 2)!;
                if (name is not ("." or "..")) names.Add((name, (FileAttributes)Marshal.ReadInt32(entry, 56)));
                if (next == 0) return true;
                if (next < 88) throw new InvalidDataException("Invalid directory record offset.");
                offset = checked(offset + next);
            }
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

#if GOVERNOR_TEST_HOOKS
    internal static Action<string>? ReadingBackup { get; set; }
    internal static string? ClassicDeletePath { get; set; }
#endif
    internal void Backup(string destination, Action<FileIdentity> created)
    {
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(destination);
#endif
        using var handle = Walk(destination, (parent, name) => OpenRelative(parent, name, 0xc0000000 | Synchronize, 0, 2, 0x00200060, protect: true));
        using var output = new FileStream(handle, FileAccess.ReadWrite);
        created(Identity(output.SafeFileHandle));
#if GOVERNOR_TEST_HOOKS
        ReadingBackup?.Invoke(Path);
#endif
        var bytes = new byte[65536];
        IntPtr context = IntPtr.Zero;
        try
        {
            while (true)
            {
                if (!BackupRead(_handle, bytes, (uint)bytes.Length, out var read, false, false, ref context)) Fail("BackupRead");
                if (read == 0) break;
                output.Write(bytes, 0, (int)read);
            }
            output.Flush(flushToDisk: true);
        }
        finally { if (context != IntPtr.Zero) BackupRead(_handle, null, 0, out _, true, false, ref context); }
    }

    public void RestoreData(string backup, FileSnapshot original)
    {
        RestoreStreams(backup);
        RestoreMetadata(original);
    }

    public void RestoreStreams(string backup)
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot restore files.");
        using var input = new FileStream(backup, FileMode.Open, FileAccess.Read, FileShare.Read);
        var bytes = new byte[65536];
        IntPtr context = IntPtr.Zero;
        try
        {
            int read;
            while ((read = input.Read(bytes, 0, bytes.Length)) > 0)
            {
                if (!BackupWrite(_handle, bytes, (uint)read, out var written, false, false, ref context)) Fail("BackupWrite");
                if (written != read) throw new IOException("BackupWrite did not consume the complete backup stream.");
            }
        }
        finally { if (context != IntPtr.Zero) BackupWrite(_handle, null, 0, out _, true, false, ref context); }
    }

    public void RestoreMetadata(FileSnapshot original)
    {
        if (!_writable || original.SecurityCoverage != 7 || original.Security is not { Length: > 0 })
            throw new InvalidDataException("File permissions were not captured for restoration.");
        WindowsPermissions.Restore(_handle, 1, original.Security);
        RestoreAttributes(original);
    }

    public void RestoreAttributes(FileSnapshot original)
    {
        var basic = new FileBasicInfo
        {
            CreationTime = original.CreationTime, LastAccessTime = original.LastAccessTime, LastWriteTime = original.LastWriteTime,
            FileAttributes = original.Attributes,
        };
        if (!SetBasicInformation(_handle, 0, ref basic, Marshal.SizeOf<FileBasicInfo>())) Fail("SetFileInformationByHandle(FileBasicInfo)");
    }

    public FileIdentity Identity() => Identity(_handle);
    internal bool MatchesChild(string name, FileIdentity expected)
    {
        using var child = OpenMetadataChild(_handle, name);
        return Identity(child) == expected;
    }
    internal uint Attributes => Basic(_handle).FileAttributes;
    internal bool HasExtraData => NativeFiles.HasExtraData(_handle);

    internal bool Gone(FileIdentity original)
    {
        var parent = Identity();
        return parent.Volume == original.Volume && NativeFiles.Gone(_handle, parent.Id, original.Id);
    }

    internal void RestoreAttributeFlags(FileSnapshot original)
    {
        using var attributes = Reopen(_handle, WriteAttributes | Synchronize);
        var basic = new FileBasicInfo { FileAttributes = original.Attributes };
        if (!SetBasicInformation(attributes, 0, ref basic, Marshal.SizeOf<FileBasicInfo>())) Fail("SetFileInformationByHandle(FileBasicInfo)");
    }

    public bool MarkDelete()
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot delete a file.");
#if GOVERNOR_TEST_HOOKS
        if (Path == ClassicDeletePath)
        {
            if (NativeFiles.ClassicDelete(_handle) is { } error) throw error;
            return false;
        }
#endif
        return MarkDeleted(_handle);
    }

    private static bool MarkDeleted(SafeFileHandle handle)
    {
        var readOnly = (Basic(handle).FileAttributes & 1) != 0;
        uint flags = 1 | 2 | 0x10;
        var immediate = SetDispositionInformation(handle, 21, ref flags, 4);
        flags = 1 | 0x10;
        var marked = immediate || SetDispositionInformation(handle, 21, ref flags, 4);
        if (!marked && !NativeFiles.DispositionRefused() && !(readOnly && Marshal.GetLastWin32Error() == 5)) Fail("SetFileInformationByHandle(FileDispositionInfoEx)");
        if (!marked && NativeFiles.ClassicDelete(handle) is { } failure) throw failure;
        if (!Standard(handle).DeletePending) throw new IOException("Windows did not report the reviewed object as pending deletion.");
        return immediate;
    }

    private static void RequireGone(SafeFileHandle parent, string name)
    {
        try { OpenRelative(parent, name, ReadAttributes | Synchronize, 7, 1, 0x00200020).Dispose(); }
        catch (Win32Exception error) when (error.NativeErrorCode == 2) { return; }
        catch (Win32Exception error) { throw new IOException("Windows still lists " + name + " after deleting it: " + error.Message, error); }
        throw new IOException("Windows still lists " + name + " after deleting it.");
    }

    public static FileIdentity IdentityOf(string path) => Walk(path, (parent, name) =>
    {
        using var entry = OpenRelative(parent, name, ReadAttributes | Synchronize, 7, 1, 0x00200020);
        return Identity(entry);
    });

    internal static bool DeleteBackup(string path, FileIdentity? expected, string? hash) => Walk(path, (parent, name) =>
    {
        var access = ReadAttributes | Synchronize | Delete;
        if (expected is null) access |= hash is null ? ReadControl : ReadData;
        SafeFileHandle file;
        try { file = OpenRelative(parent, name, access, 1, 1, 0x00200060); }
        catch (Win32Exception error) when (error.NativeErrorCode == 2) { return true; }
        using (file)
        {
            var owned = expected is not null ? Identity(file) == expected :
                hash is not null ? !NativeFiles.HasExtraData(file) && MatchesPlainFile(file, hash) : EmptyReservation(file, false);
            if (!owned)
                throw new InvalidDataException("Another file occupies the backup path. It was left untouched.");
            if (expected is not null && NativeFiles.HasExtraData(file)) return false;
            MarkDeleted(file);
        }
        RequireGone(parent, name);
        return true;
    });

    internal bool EmptyReservation(bool allowDirectory) => EmptyReservation(_handle, allowDirectory);
    internal bool ProtectedFileReservation => IsReservation(_handle, false);

    internal static bool ReservationPolicy(RawSecurityDescriptor descriptor) =>
        descriptor.GetSddlForm(AccessControlSections.Owner | AccessControlSections.Access) == Reservation;

    internal void SetReservationPolicy(RawSecurityDescriptor descriptor)
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot change permissions.");
        var security = new byte[descriptor.BinaryLength];
        descriptor.GetBinaryForm(security, 0);
        WindowsPermissions.Restore(_handle, 1, security);
    }

    private static bool EmptyReservation(SafeFileHandle handle, bool allowDirectory) =>
        IsReservation(handle, allowDirectory) && !NativeFiles.HasExtraData(handle);

    private static bool IsReservation(SafeFileHandle handle, bool allowDirectory)
    {
        RequireOrdinary(handle);
        var size = Standard(handle);
        if (size.Directory ? !allowDirectory || DirectoryEntries(handle).Length != 0 : size.NumberOfLinks != 1 || size.EndOfFile != 0) return false;
        return ReservationPolicy(new RawSecurityDescriptor(ReadSecurity(handle), 0));
    }

    internal bool MatchesPlainFile(string hash) => MatchesPlainFile(_handle, hash);

    private static bool MatchesPlainFile(SafeFileHandle file, string hash)
    {
        RequireOrdinary(file);
        return Standard(file).NumberOfLinks == 1 && StreamHash(file) == hash;
    }

    public static void DeleteTree(string path, FileIdentity? expected = null, Func<string, bool>? keep = null) => Walk(path, (parent, name) =>
    {
        using var entry = OpenRelative(parent, name, ReadAttributes | Synchronize | (keep is null ? Delete : 0), 3, 1, 0x00200020);
        if (expected is not null && Identity(entry) != expected) throw new InvalidDataException("The folder was replaced before it could be removed.");
        Remove(parent, name, entry, keep);
        return true;
    });

    public void DeleteTree()
    {
        foreach (var stream in _streams.Values) stream.Dispose();
        try { using (PrivilegeScope.FilePolicy()) Remove(_ancestors[^1], System.IO.Path.GetFileName(Path), _handle, null); }
        catch (Exception error) when (error is Win32Exception or IOException or InvalidDataException) { throw new IOException("Windows could not remove " + Path + ": " + error.Message, error); }
    }

    public static bool DeleteEmptyFolder(string path) => Walk(path, (parent, name) =>
    {
        using (var entry = OpenRelative(parent, name, ReadAttributes | Synchronize | Delete, 3, 1, 0x00200021))
        {
            if ((Basic(entry).FileAttributes & 0x410) != 0x10) throw new InvalidDataException("The folder was replaced before it could be removed.");
            try { MarkDeleted(entry); }
            catch (Win32Exception error) when (error.NativeErrorCode == 145) { return false; }
        }
        RequireGone(parent, name);
        return true;
    });

    public static List<TreeEntry> Entries(string path) => Listing(path).Where(item => item.Entry is not null).Select(item => item.Entry!).ToList();

    public static List<string> DeleteMatching(string path, IEnumerable<TreeEntry> expected)
    {
        var entries = expected.ToArray();
        foreach (var entry in entries.Where(item => item.Relative.Length > 0)) foreach (var part in entry.Relative.Split('\\')) RequireComponent(part);
        foreach (var entry in entries.OrderByDescending(item => item.Relative.Length == 0 ? 0 : item.Relative.Count(c => c == '\\') + 1))
        {
            try { DeleteMatch(Under(path, entry.Relative), entry); }
            catch (Exception error) when (error is Win32Exception or IOException) { }
        }
        return Listing(path).Select(item => item.Relative).ToList();
    }

    private static List<(string Relative, TreeEntry? Entry)> Listing(string path)
    {
        var found = new List<(string Relative, TreeEntry? Entry)>();
        try { found.Add(("", Walk(path, (parent, name) => Describe(parent, name, "")))); }
        catch (Win32Exception error) when (error.NativeErrorCode is 2 or 3) { return found; }
        var gone = new HashSet<int>();
        var folders = new Stack<int>();
        if (found[0].Entry is { Folder: true }) folders.Push(0);
        while (folders.TryPop(out var index))
        {
            var relative = found[index].Relative;
            try
            {
                Walk(Under(path, relative), (parent, name) =>
                {
                    using var folder = OpenRelative(parent, name, ReadData | Synchronize, 7, 1, 0x00200021);
                    var names = new List<(string Name, FileAttributes Attributes)>();
                    for (var restart = true; ReadBatch(folder, restart, names); restart = false)
                    {
                        foreach (var child in names)
                        {
                            TreeEntry? entry;
                            try { entry = Describe(folder, child.Name, Under(relative, child.Name)); }
                            catch (Win32Exception error) when (error.NativeErrorCode is 2 or 3) { continue; }
                            found.Add((Under(relative, child.Name), entry));
                            if (entry is { Folder: true }) folders.Push(found.Count - 1);
                        }
                        names.Clear();
                    }
                    return true;
                });
            }
            catch (Win32Exception error) when (error.NativeErrorCode is 2 or 3) { gone.Add(index); }
            catch (Win32Exception) { found[index] = (relative, null); }
        }
        return found.Where((_, index) => !gone.Contains(index)).ToList();
    }

    private static string Under(string path, string relative) => relative.Length == 0 ? path : System.IO.Path.Combine(path, relative);

    private static TreeEntry? Describe(SafeFileHandle parent, string name, string relative)
    {
        try
        {
            using var entry = OpenRelative(parent, name, ReadAttributes | Synchronize, 7, 1, 0x00200020);
            var basic = Basic(entry);
            if ((basic.FileAttributes & 0x400) != 0) return null;
            var folder = (basic.FileAttributes & 0x10) != 0;
            return new TreeEntry(relative, Identity(entry), folder ? 0 : Standard(entry).EndOfFile, folder ? 0 : basic.LastWriteTime, folder);
        }
        catch (Win32Exception error) when (error.NativeErrorCode is not (2 or 3)) { return null; }
    }

    private static bool DeleteMatch(string path, TreeEntry expected) => Walk(path, (parent, name) =>
    {
        using (var entry = OpenRelative(parent, name, ReadAttributes | Synchronize | Delete, 1, 1, 0x00200020))
        {
            var basic = Basic(entry);
            var folder = (basic.FileAttributes & 0x10) != 0;
            if ((basic.FileAttributes & 0x400) != 0 || folder != expected.Folder || Identity(entry) != expected.Identity
                || !folder && (basic.LastWriteTime != expected.LastWriteTime || Standard(entry).EndOfFile != expected.Length)) return false;
            try { if (MarkDeleted(entry)) return true; }
            catch (Win32Exception error) when (error.NativeErrorCode == 145) { return false; }
        }
        RequireGone(parent, name);
        return true;
    });

    public static void Move(string path, FileIdentity expected, string destination) => Walk(path, (parent, name) =>
    {
        try
        {
            using var entry = OpenRelative(parent, name, ReadAttributes | Synchronize | Delete, 7, 1, 0x00200020);
            if ((Basic(entry).FileAttributes & 0x400) != 0 || Identity(entry) != expected) throw new InvalidDataException("The folder was replaced before it could be moved.");
            Rename(entry, NormalizePath(destination));
        }
        catch (Win32Exception error) { throw new IOException(error.Message, error); }
        return true;
    });

    public static IDisposable Hold(string path, FileIdentity expected)
    {
        var held = new List<SafeFileHandle>();
        try
        {
            Walk(path, (parent, name) =>
            {
                var entry = OpenRelative(parent, name, ReadData | ReadAttributes | Synchronize, 3, 1, 0x00200021);
                held.Add(entry);
                if ((Basic(entry).FileAttributes & 0x400) != 0 || Identity(entry) != expected) throw new InvalidDataException("The folder was replaced before it could be used.");
                return true;
            }, held);
            return new Held(held);
        }
        catch { foreach (var handle in held.AsEnumerable().Reverse()) handle.Dispose(); throw; }
    }

    private sealed class Held(List<SafeFileHandle> handles) : IDisposable
    {
        public void Dispose() { foreach (var handle in handles.AsEnumerable().Reverse()) handle.Dispose(); }
    }

    private static T Walk<T>(string path, Func<SafeFileHandle, string, T> final, List<SafeFileHandle>? hold = null)
    {
        path = NormalizePath(path);
        var root = System.IO.Path.GetPathRoot(path)!;
        if (GetDriveType(root) == 4) throw new InvalidDataException("Network drives are outside this file recovery contract.");
        var held = hold ?? new List<SafeFileHandle>();
        try
        {
            var parent = CreateFile("\\\\?\\" + root, ReadData | ReadAttributes | Synchronize, 3, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            held.Add(parent);
            if (parent.IsInvalid) Fail("CreateFile(root)");
            var parts = path[root.Length..].Split('\\');
            foreach (var part in parts[..^1])
            {
                parent = OpenRelative(parent, part, ReadData | ReadAttributes | Synchronize, 3, 1, 0x00200021);
                held.Add(parent);
                if ((Basic(parent).FileAttributes & 0x400) != 0) throw new InvalidDataException("A link replaced a path ancestor.");
            }
            return final(parent, parts[^1]);
        }
        finally { if (hold is null) foreach (var handle in held.AsEnumerable().Reverse()) handle.Dispose(); }
    }

    private sealed class RemoveStep(SafeFileHandle entry, string name, string relative, Func<string, bool>? keep, bool owned)
    {
        public readonly SafeFileHandle Entry = entry;
        public readonly string Name = name;
        public readonly string Relative = relative;
        public readonly Func<string, bool>? Keep = keep;
        public readonly bool Owned = owned;
        public SafeFileHandle? Folder;
        public readonly List<(string Name, FileAttributes Attributes)> Children = new();
        public int Next;
        public bool Started, Ended;

        public void Close()
        {
            Folder?.Dispose();
            if (Owned) Entry.Dispose();
        }
    }

    private static void Remove(SafeFileHandle parent, string name, SafeFileHandle entry, Func<string, bool>? keep)
    {
        var steps = new Stack<RemoveStep>();
        try
        {
            Enter(steps, parent, name, new RemoveStep(entry, name, "", keep, true));
            while (steps.Count > 0)
            {
                var step = steps.Peek();
                if (step.Next == step.Children.Count && step.Folder is not null && !step.Ended)
                {
                    step.Children.Clear();
                    step.Next = 0;
                    step.Ended = !ReadBatch(step.Folder, !step.Started, step.Children);
                    step.Started = true;
                    continue;
                }
                if (step.Next < step.Children.Count)
                {
                    var child = step.Children[step.Next++].Name;
                    var path = step.Relative.Length == 0 ? child : step.Relative + "\\" + child;
                    var kept = step.Keep?.Invoke(path) == true;
#if GOVERNOR_TEST_HOOKS
                    TestStorage.DeleteStep?.Invoke(CanonicalName(step.Folder!), child);
#endif
                    var handle = OpenRelative(step.Folder!, child, ReadAttributes | Synchronize | (kept ? 0 : Delete), 3, 1, 0x00204020);
                    Enter(steps, step.Folder!, child, new RemoveStep(handle, child, path, kept ? step.Keep : null, true));
                    continue;
                }
                step.Folder?.Dispose();
                step.Folder = null;
                var confirm = step.Keep is null && !MarkDeleted(step.Entry);
                steps.Pop();
                step.Close();
                if (confirm) RequireGone(steps.Count > 0 ? steps.Peek().Folder! : parent, step.Name);
            }
        }
        finally { foreach (var step in steps) step.Close(); }
    }

    private static void Enter(Stack<RemoveStep> steps, SafeFileHandle parent, string name, RemoveStep step)
    {
        steps.Push(step);
        if ((Basic(step.Entry).FileAttributes & 0x410) != 0x10) return;
        step.Folder = OpenRelative(parent, name, ReadData | Synchronize, step.Keep is null ? 7u : 3u, 1, 0x00204021);
        if (Identity(step.Folder) != Identity(step.Entry)) throw new InvalidDataException("The folder was replaced before it could be removed.");
    }

    public void RenameToSibling(string name)
    {
        if (!_writable) throw new InvalidOperationException("A detection handle cannot rename a file.");
        RequireComponent(name);
        Rename(_handle, System.IO.Path.Combine(System.IO.Path.GetDirectoryName(Path)!, name));
    }

    private static void Rename(SafeFileHandle handle, string target)
    {
        var bytes = Encoding.Unicode.GetBytes(target);
        var offset = IntPtr.Size == 8 ? 20 : 12;
        var size = offset + 4 + bytes.Length;
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.Copy(new byte[size], 0, buffer, size);
            Marshal.WriteInt32(buffer, offset - 4, bytes.Length);
            Marshal.Copy(bytes, 0, buffer + offset, bytes.Length);
            if (!SetRenameInformation(handle, 3, buffer, size)) Fail("SetFileInformationByHandle(FileRenameInfo)");
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    public static string NormalizePath(string path)
    {
        var full = System.IO.Path.GetFullPath(path).TrimEnd('\\');
        if (full.Length < 4 || !char.IsAsciiLetter(full[0]) || full[1] != ':' || full[2] != '\\' || full[3..].Contains(':'))
            throw new InvalidDataException("Cleanup requires a local file or directory beneath an explicit drive root.");
        foreach (var part in full[3..].Split('\\')) RequireComponent(part);
        return full;
    }

    public void Dispose()
    {
        foreach (var stream in _streams.Values) stream.Dispose();
        _handle.Dispose();
        foreach (var ancestor in _ancestors.AsEnumerable().Reverse()) ancestor.Dispose();
    }

    private static string StreamHash(SafeFileHandle source)
    {
        using var borrowed = new SafeFileHandle(source.DangerousGetHandle(), ownsHandle: false);
        using var input = new FileStream(borrowed, FileAccess.Read);
        input.Position = 0;
        return Convert.ToHexString(SHA256.HashData(input));
    }

    private FileStreamDigest[] ReadStreams(string canonical, bool directory)
    {
        var result = new List<FileStreamDigest>();
        var find = FindFirstStream(canonical, 0, out var stream, 0);
        if (find == new IntPtr(-1))
        {
            if (directory && Marshal.GetLastWin32Error() == 38) return [];
            Fail("FindFirstStream");
        }
        try
        {
            do
            {
                if (!stream.Name.EndsWith(":$DATA", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Unsupported file stream type.");
                var name = stream.Name;
                if (name != "::$DATA" && (name.Length < 8 || name[0] != ':' || name[1..^6].IndexOfAny(['\\', '/', '\0', ':']) >= 0))
                    throw new InvalidDataException("Invalid alternate-stream name.");
                SafeFileHandle source;
                if (name == "::$DATA") source = _handle;
                else if (!_streams.TryGetValue(name, out source!))
                {
                    source = CreateFile(canonical + name, ReadData | Synchronize, 5, IntPtr.Zero, 3, 0x00200000, IntPtr.Zero);
                    if (source.IsInvalid) { source.Dispose(); Fail("CreateFile(stream)"); }
                    _streams.Add(name, source);
                }
                result.Add(new(name, stream.Length, StreamHash(source)));
                if (result.Count > 4096) throw new InvalidDataException("File contains too many streams to review.");
            } while (FindNextStream(find, out stream));
            var error = Marshal.GetLastWin32Error();
            if (error != 38) throw new Win32Exception(error, "Stream enumeration failed: " + error);
        }
        finally { FindClose(find); }
        return result.OrderBy(stream => stream.Name, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    internal static SafeFileHandle OpenMetadataChild(SafeFileHandle parent, string name)
        => OpenRelative(parent, name, ReadAttributes | Synchronize, 7, 1, 0x00600020);

    internal static SafeFileHandle OpenDirectoryChild(SafeFileHandle parent, string name)
        => OpenRelative(parent, name, ReadData | ReadAttributes | Synchronize, 7, 1, 0x00600020);

    internal static SafeFileHandle Reopen(SafeFileHandle handle, uint access) => WithBackupRights(() => OpenAt(handle, "", access, 7, 1, 0x00204020));

    private static T WithBackupRights<T>(Func<T> open)
    {
        try { return open(); }
        catch (Win32Exception error) when (error.NativeErrorCode == 5)
        {
            using var privileges = PrivilegeScope.FilePolicy();
            return open();
        }
    }

    private static SafeFileHandle OpenRelative(SafeFileHandle parent, string name, uint access, uint sharing, uint disposition, uint options, bool protect = false)
    {
        RequireComponent(name);
        return OpenAt(parent, name, access, sharing, disposition, options, protect);
    }

    private static SafeFileHandle OpenAt(SafeFileHandle parent, string name, uint access, uint sharing, uint disposition, uint options, bool protect = false)
    {
        var buffer = Marshal.StringToHGlobalUni(name);
        var unicode = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
        try
        {
            Marshal.StructureToPtr(new UnicodeString { Length = checked((ushort)(name.Length * 2)), MaximumLength = checked((ushort)((name.Length + 1) * 2)), Buffer = buffer }, unicode, false);
            var attributes = new ObjectAttributes { Length = Marshal.SizeOf<ObjectAttributes>(), RootDirectory = parent.DangerousGetHandle(), ObjectName = unicode, Attributes = 0x40, SecurityDescriptor = protect ? AdminsOnly.AddrOfPinnedObject() : IntPtr.Zero };
            var status = NtCreateFile(out var handle, access, ref attributes, out _, IntPtr.Zero, 0, sharing, disposition, options, IntPtr.Zero, 0);
            if (status < 0) { handle?.Dispose(); throw new Win32Exception((int)RtlNtStatusToDosError(status), "NtCreateFile failed with NTSTATUS 0x" + unchecked((uint)status).ToString("X8")); }
            return handle;
        }
        finally { Marshal.FreeHGlobal(unicode); Marshal.FreeHGlobal(buffer); }
    }

    internal static void RequireComponent(string name)
    {
        if (name is "" or "." or ".." || name.IndexOfAny(['\\', '/', ':', '\0']) >= 0 || name.EndsWith(' ') || name.EndsWith('.'))
            throw new InvalidDataException("A cleanup path contains an unsupported or ambiguous component.");
    }

    private static void RequireOrdinary(SafeFileHandle handle)
    {
        var attributes = Basic(handle).FileAttributes;
        if ((attributes & (0x400u | 0x4000u | 0x800u | 0x200u | 0x1000u)) != 0)
            throw new InvalidDataException("Reparse, encrypted, compressed, sparse or offline files require a separate recovery contract.");
    }

    private static FileBasicInfo Basic(SafeFileHandle handle)
    {
        if (!GetBasicInformation(handle, 0, out var information, Marshal.SizeOf<FileBasicInfo>())) Fail("GetFileInformationByHandleEx(FileBasicInfo)");
        return information;
    }
    private static FileStandardInfo Standard(SafeFileHandle handle)
    {
        if (!GetStandardInformation(handle, 1, out var information, Marshal.SizeOf<FileStandardInfo>())) Fail("GetFileInformationByHandleEx(FileStandardInfo)");
        return information;
    }
    private static FileIdentity Identity(SafeFileHandle handle)
    {
        var buffer = Marshal.AllocHGlobal(24);
        try
        {
            if (!GetFileInformationByHandleEx(handle, 18, buffer, 24)) Fail("GetFileInformationByHandleEx(FileIdInfo)");
            var bytes = new byte[16]; Marshal.Copy(buffer + 8, bytes, 0, 16);
            return new(unchecked((ulong)Marshal.ReadInt64(buffer)), Convert.ToHexString(bytes));
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }
    private static string CanonicalName(SafeFileHandle handle)
    {
        var text = new StringBuilder(32768);
        var size = GetFinalPathNameByHandle(handle, text, (uint)text.Capacity, 1);
        if (size == 0) Fail("GetFinalPathNameByHandle");
        if (size >= text.Capacity) throw new InvalidDataException("Canonical file path exceeded the supported length.");
        return text.ToString();
    }
    private static byte[] ReadSecurity(SafeFileHandle handle)
    {
        if (GetKernelObjectSecurity(handle, 7, null, 0, out var needed) || Marshal.GetLastWin32Error() != 122) Fail("GetKernelObjectSecurity(size)");
        if (needed is 0 or > 1048576) throw new InvalidDataException("Invalid file security descriptor size.");
        var bytes = new byte[needed];
        if (!GetKernelObjectSecurity(handle, 7, bytes, needed, out _)) Fail("GetKernelObjectSecurity(data)");
        return bytes;
    }
    private static byte[] Descriptor(string sddl) { var descriptor = new RawSecurityDescriptor(sddl); var bytes = new byte[descriptor.BinaryLength]; descriptor.GetBinaryForm(bytes, 0); return bytes; }
    private static void Fail(string api)
    {
        var error = Marshal.GetLastWin32Error();
        throw new Win32Exception(error, api + " failed with Win32 " + error + ": " + new Win32Exception(error).Message);
    }

    [StructLayout(LayoutKind.Sequential)] private struct UnicodeString { public ushort Length, MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)] private struct ObjectAttributes { public int Length; public IntPtr RootDirectory, ObjectName; public uint Attributes; public IntPtr SecurityDescriptor, SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)] private struct IoStatusBlock { public IntPtr Status, Information; }
    [StructLayout(LayoutKind.Sequential)] private struct FileBasicInfo { public long CreationTime, LastAccessTime, LastWriteTime, ChangeTime; public uint FileAttributes; }
    [StructLayout(LayoutKind.Sequential)] private struct FileStandardInfo { public long AllocationSize, EndOfFile; public uint NumberOfLinks; [MarshalAs(UnmanagedType.U1)] public bool DeletePending; [MarshalAs(UnmanagedType.U1)] public bool Directory; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] private struct FindStreamData { public long Length; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=296)] public string Name; }
    [DllImport("kernel32.dll", EntryPoint="CreateFileW", CharSet=CharSet.Unicode, SetLastError=true)] private static extern SafeFileHandle CreateFile(string path, uint access, uint sharing, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("advapi32.dll")] private static extern uint SetSecurityInfo(SafeFileHandle handle, uint kind, uint information, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);
    [DllImport("ntdll.dll")] private static extern int NtCreateFile(out SafeFileHandle handle, uint access, ref ObjectAttributes attributes, out IoStatusBlock status, IntPtr allocation, uint fileAttributes, uint sharing, uint disposition, uint options, IntPtr ea, uint eaLength);
    [DllImport("ntdll.dll")] private static extern uint RtlNtStatusToDosError(int status);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, IntPtr data, int size);
    [DllImport("kernel32.dll", EntryPoint="GetFileInformationByHandleEx", SetLastError=true)] private static extern bool GetBasicInformation(SafeFileHandle handle, int kind, out FileBasicInfo data, int size);
    [DllImport("kernel32.dll", EntryPoint="GetFileInformationByHandleEx", SetLastError=true)] private static extern bool GetStandardInformation(SafeFileHandle handle, int kind, out FileStandardInfo data, int size);
    [DllImport("kernel32.dll", EntryPoint="SetFileInformationByHandle", SetLastError=true)] private static extern bool SetDispositionInformation(SafeFileHandle handle, int kind, ref uint data, int size);
    [DllImport("kernel32.dll", EntryPoint="SetFileInformationByHandle", SetLastError=true)] private static extern bool SetBasicInformation(SafeFileHandle handle, int kind, ref FileBasicInfo data, int size);
    [DllImport("kernel32.dll", EntryPoint="SetFileInformationByHandle", SetLastError=true)] private static extern bool SetRenameInformation(SafeFileHandle handle, int kind, IntPtr data, int size);
    [DllImport("kernel32.dll", EntryPoint="GetFinalPathNameByHandleW", CharSet=CharSet.Unicode, SetLastError=true)] private static extern uint GetFinalPathNameByHandle(SafeFileHandle handle, StringBuilder name, uint capacity, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool BackupRead(SafeFileHandle file, [Out] byte[]? buffer, uint size, out uint read, bool abort, bool security, ref IntPtr context);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool BackupWrite(SafeFileHandle file, byte[]? buffer, uint size, out uint written, bool abort, bool security, ref IntPtr context);
    [DllImport("advapi32.dll", SetLastError=true)] private static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint information, [Out] byte[]? descriptor, uint size, out uint needed);
    [DllImport("advapi32.dll", SetLastError=true)] private static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);
    [DllImport("kernel32.dll", EntryPoint="FindFirstStreamW", CharSet=CharSet.Unicode, SetLastError=true)] private static extern IntPtr FindFirstStream(string path, int kind, out FindStreamData data, uint flags);
    [DllImport("kernel32.dll", EntryPoint="FindNextStreamW", CharSet=CharSet.Unicode, SetLastError=true)] private static extern bool FindNextStream(IntPtr find, out FindStreamData data);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool FindClose(IntPtr find);
    [DllImport("kernel32.dll", EntryPoint="GetDriveTypeW", CharSet=CharSet.Unicode)] private static extern uint GetDriveType(string path);
}
