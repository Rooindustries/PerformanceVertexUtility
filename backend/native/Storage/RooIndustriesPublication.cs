#if NET
#nullable disable
#endif
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Storage;
public sealed partial class RooIndustriesTemporaryFile : IDisposable {
    static readonly bool Windows = Environment.OSVersion.Platform == PlatformID.Win32NT;
    const int DispositionInfoEx = 21;
#if GOVERNOR_TEST_HOOKS
    internal static Action<string> BeforeRecordRename = null;
    [DllImport("kernel32.dll", EntryPoint = "SetLastError", SetLastError = true)]
    static extern void SetTestLastError(uint error);
#endif
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(
        string name, int access, FileShare share, IntPtr security, FileMode mode, int flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] information);
    [DllImport("libc", SetLastError = true)]
    static extern int fstat(int file, byte[] status);
    [DllImport("libc", SetLastError = true)]
    static extern int lstat(string name, byte[] status);
    public readonly string Name;
    public readonly FileStream Stream;
    readonly string target;
    bool link, deleteOnClose;
    string identity;
    bool held = true, replacementStarted, published;
    static partial void BeforeFileReplace(string temporary, string target);
    static partial void BeforeFileMove(string target);
#if GOVERNOR_TEST_HOOKS
    static partial void BeforeFileReplace(string temporary, string target)
    {
        string requested = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE");
        if (!String.Equals(requested, target, StringComparison.OrdinalIgnoreCase)) return;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", null);
        string backup = target + ".displaced";
        File.Replace(temporary, target, backup);
        File.Move(target, temporary);
        string mode = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", null);
        if (mode == "target-present") File.Move(backup, target);
        else Directory.CreateDirectory(target);
        throw new IOException("The replacement failed after displacing its target.",
            unchecked((int)(mode == "target-present" ? 0x80070498 : 0x80070499)));
    }
    static partial void BeforeFileMove(string target)
    {
        string requested = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE");
        string mode = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE");
        if (mode != "first-save" || !String.Equals(requested, target, StringComparison.OrdinalIgnoreCase)) return;
        throw new IOException("The first save was refused before moving its temporary file.",
            unchecked((int)0x80070005));
    }
#endif
    internal RooIndustriesTemporaryFile(string name, string path, FileStream stream)
    { Name = name; target = path; Stream = stream; }
    public static RooIndustriesTemporaryFile Create(string name, string path) {
        if (!Windows) {
            try {
                return new RooIndustriesTemporaryFile(name, path,
                    new FileStream(name, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1));
            }
            catch (IOException) { if (File.Exists(name)) return null; throw; }
        }
        bool links = Publication.SupportsLinks(path);
#if GOVERNOR_TEST_HOOKS
        if (String.Equals(Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE"),
            path, StringComparison.OrdinalIgnoreCase)) links = false;
#endif
        SafeFileHandle file = CreateFileW(name, 0x40010000, FileShare.Read, IntPtr.Zero,
            FileMode.CreateNew, links ? Publication.DeleteOnClose : 0, IntPtr.Zero);
        if (!file.IsInvalid)
            return new RooIndustriesTemporaryFile(name, path, new FileStream(file, FileAccess.Write, 1))
                { link = links, deleteOnClose = links };
        if (Marshal.GetLastWin32Error() != 80) Fail();
        return null;
    }
    public void Publish() {
        Stream.Flush(true);
        using (Windows && !link ? new Publication(target, Stream.SafeFileHandle, false) : null)
            Replace();
    }
    internal void PublishRecord() {
        Publication.WhileDenied(target, delegate {
#if GOVERNOR_TEST_HOOKS
            if (BeforeRecordRename != null) BeforeRecordRename(Name);
#endif
            if (Renamed(3, 0)) { published = true; return; }
            int failure = Marshal.GetHRForLastWin32Error();
            int code = failure & 0xffff;
            if ((code == 80 || code == 183) && File.Exists(target)) return;
            Marshal.ThrowExceptionForHR(failure);
        });
    }
    void Replace() {
        if (Windows) {
            FileInfo current = new FileInfo(target);
            byte[] basic = new byte[40];
            if (current.Exists) BitConverter.GetBytes(current.CreationTimeUtc.ToFileTimeUtc()).CopyTo(basic, 0);
            if (!SetFileInformationByHandle(Stream.SafeFileHandle, 0, basic, basic.Length)) Fail();
            if (link) {
                Publication.Link(Stream, target, ReplaceByRename);
                published = true;
                return;
            }
        }
        ReplaceByRename();
    }
    void ReplaceByRename() {
        if (Windows) {
            if (link) {
                if (!SetFileInformationByHandle(Stream.SafeFileHandle, DispositionInfoEx,
                    new byte[] { 8, 0, 0, 0 }, 4)) Fail();
                deleteOnClose = false;
            }
            Publication.WhileDenied(target, delegate {
                published = Renamed(22, 3);
                if (published) return;
                int refused = Marshal.GetLastWin32Error();
                if (refused != 1 && refused != 50 && refused != 87) Fail();
            });
            if (published) return;
            if (Renamed(3, 1)) { published = true; return; }
            identity = Identity(Stream.SafeFileHandle);
            Stream.Dispose();
            held = false;
        }
        try {
            Publication.WhileDenied(target, delegate {
                Owned();
                if (File.Exists(target)) {
                    replacementStarted = true;
                    BeforeFileReplace(Name, target);
                    File.Replace(Name, target, null);
                }
                else {
                    BeforeFileMove(target);
                    File.Move(Name, target);
                }
            });
        } catch (IOException error) {
            int code = error.HResult & 0xffff;
            if ((code != 1176 && code != 1177) || File.Exists(target)) throw;
            Publication.WhileDenied(target, delegate {
                Owned();
                BeforeFileMove(target);
                File.Move(Name, target);
            });
        }
        published = true;
    }
    public void Dispose() {
        try {
            if (deleteOnClose || published || replacementStarted && !File.Exists(target)) return;
            if (held && Windows) SetFileInformationByHandle(Stream.SafeFileHandle, 4, new byte[] { 1 }, 1);
            else if (Ours()) File.Delete(Name);
        } finally { Stream.Dispose(); }
    }
    bool Renamed(int kind, byte flags) {
#if GOVERNOR_TEST_HOOKS
        if (String.Equals(Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE"),
            target, StringComparison.OrdinalIgnoreCase))
        {
            SetTestLastError(50);
            return false;
        }
#endif
        byte[] name = Encoding.Unicode.GetBytes(target);
        int offset = IntPtr.Size == 8 ? 20 : 12;
        byte[] rename = new byte[offset + name.Length + 8];
        rename[0] = flags;
        BitConverter.GetBytes(name.Length).CopyTo(rename, offset - 4);
        name.CopyTo(rename, offset);
        return SetFileInformationByHandle(Stream.SafeFileHandle, kind, rename, rename.Length);
    }
    void Owned() {
        if (!Ours())
            throw new IOException("Another program replaced the temporary file " + Name + ". It was left as it is.");
    }
    bool Ours() {
        if (held) identity = Identity(Stream.SafeFileHandle);
        if (!Windows) {
            byte[] status = new byte[256];
            return lstat(Name, status) == 0 && BitConverter.ToString(status, 0, 16) == identity;
        }
        using (SafeFileHandle file = CreateFileW(Name, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero,
            FileMode.Open, 0x200000, IntPtr.Zero))
            return !file.IsInvalid && Identity(file) == identity;
    }
    static string Identity(SafeFileHandle file) {
        byte[] status = new byte[256];
        if (!Windows) {
            if (fstat(file.DangerousGetHandle().ToInt32(), status) != 0)
                throw new IOException("The temporary file could not be read.");
            return BitConverter.ToString(status, 0, 16);
        }
        if (!GetFileInformationByHandle(file, status)) Fail();
        return BitConverter.ToString(status, 28, 4) + BitConverter.ToString(status, 44, 8);
    }
    static void Fail() { Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error()); }
}

namespace RooIndustries.Storage
{
    using System;
    using System.Collections.Generic;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Security.AccessControl;
    using System.Security.Cryptography;
    using System.Security.Principal;
    using System.Text;
    using System.Threading;
    using Microsoft.Win32.SafeHandles;

    public enum LockRecordProblem { Missing, Damaged, Untrusted, NotUser, OtherAccount, Moving }

    public sealed class Publication : IDisposable
    {
        public const int DeleteOnClose = 0x04000000;
        const uint HardLinks = 0x00400000, PosixUnlinkRename = 0x00000400;
        const uint SynchronizeAndModify = 0x100001;
        readonly Gate mutex;
#if GOVERNOR_TEST_HOOKS
        internal static Action<string> Step = null;
#endif

        const string RefusalKey = "RooIndustries.Storage.LockRecordProblem";

        public static InvalidDataException Refused(LockRecordProblem problem, string message, Exception inner = null)
        {
            var error = new InvalidDataException(message, inner);
            error.Data[RefusalKey] = problem.ToString();
            return error;
        }

        public static LockRecordProblem? Refusal(Exception error)
        {
            LockRecordProblem problem;
            return error is InvalidDataException && Enum.TryParse(error.Data[RefusalKey] as string, out problem)
                ? problem : (LockRecordProblem?)null;
        }

        const string DeniedKey = "RooIndustries.Storage.RecordDenied";

        public static bool RecordDenied(Exception error)
        {
            return error is UnauthorizedAccessException && error.Data.Contains(DeniedKey);
        }

        public static bool SupportsLinks(string path)
        {
            string folder = Path.GetDirectoryName(Path.GetFullPath(path));
            string unc = new string(Path.DirectorySeparatorChar, 2);
            string extended = unc + "?" + Path.DirectorySeparatorChar;
            if (folder.StartsWith(unc, StringComparison.Ordinal)
                && (!folder.StartsWith(extended, StringComparison.Ordinal)
                    || folder.StartsWith(extended + "UNC" + Path.DirectorySeparatorChar,
                        StringComparison.OrdinalIgnoreCase))) return false;
            var volume = new StringBuilder(Math.Max(260, folder.Length + 2));
            if (!GetVolumePathName(folder, volume, volume.Capacity)) Fail();
            string root = volume.ToString();
            if (GetDriveType(root) == 4) return false;
            uint flags;
            if (!GetVolumeInformation(root, IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero, out flags, IntPtr.Zero, 0))
                Fail();
            return (flags & HardLinks) != 0 && (flags & PosixUnlinkRename) != 0;
        }

        static string TrimFolder(string path)
        {
            string root = Path.GetPathRoot(path);
            string trimmed = path.TrimEnd(Path.DirectorySeparatorChar);
            return trimmed.Length < root.Length ? root : trimmed;
        }

        public static string Canonical(string path)
        {
            string existing = TrimFolder(Path.GetFullPath(path));
            string rest = "";
            while (!Directory.Exists(existing))
            {
                string parent = Path.GetDirectoryName(existing);
                if (String.IsNullOrEmpty(parent)) break;
                rest = Path.Combine(Path.GetFileName(existing), rest);
                existing = parent;
            }
            var buffer = new StringBuilder(1024);
            uint length = GetLongPathName(existing, buffer, (uint)buffer.Capacity);
            string full = length == 0 || length >= buffer.Capacity ? existing : buffer.ToString();
            string combined = rest.Length == 0 ? full : Path.Combine(full, rest);
            return TrimFolder(Path.GetFullPath(combined));
        }

        public static string Marker(string folder) { return Canonical(folder).ToUpperInvariant(); }

        public static string FinalPath(SafeHandle handle, uint flags = 0)
        {
            var buffer = new StringBuilder(1024);
            uint length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, flags);
            if (length >= buffer.Capacity)
            {
                buffer = new StringBuilder((int)length + 1);
                length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, flags);
            }
            return length == 0 || length >= buffer.Capacity ? null : buffer.ToString();
        }

        static IOException Win32(int error)
        {
            string message = new System.ComponentModel.Win32Exception(error).Message;
            return new IOException(message, unchecked((int)0x80070000) | error);
        }

        static string NtPath(SafeHandle handle)
        {
            string final = FinalPath(handle, 2);
            if (final == null) throw Win32(Marshal.GetLastWin32Error());
            return final;
        }

        public static bool OpenedAt(SafeHandle opened, string expected)
        {
#if GOVERNOR_TEST_HOOKS
            if (Naming != 0) throw Win32(Naming);
#endif
            return String.Equals(NtPath(opened), expected, StringComparison.OrdinalIgnoreCase);
        }

        public static UnauthorizedAccessException Redirected(string path)
        {
            return new UnauthorizedAccessException("The file " + path +
                " resolves through a link to another place, so it is not trusted. Nothing was saved.");
        }

        static UnauthorizedAccessException Linked(string link, string why)
        {
            return new UnauthorizedAccessException("The link " + link + " " + why +
                ", so the files reached through it are not trusted. Nothing was saved.");
        }

        static readonly SecurityIdentifier TrustedInstaller =
            new SecurityIdentifier("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464");
#if GOVERNOR_TEST_HOOKS
        internal static Action<string> Resolved = null;
        internal static int Failing = 0;
        internal static int Naming = 0;
#endif

        static string[] Parts(string path)
        {
            return path.Substring(Path.GetPathRoot(path).Length)
                .Split(new[] { Path.DirectorySeparatorChar }, StringSplitOptions.RemoveEmptyEntries);
        }

        static string Join(string folder, string name)
        {
            return folder.EndsWith(@"\", StringComparison.Ordinal) ? folder + name : folder + @"\" + name;
        }

        static string Up(string path, int root)
        {
            int last = path.LastIndexOf('\\');
            return path.Substring(0, last < root ? root : last);
        }

        static string Device(string root)
        {
            if (root.StartsWith(@"\\", StringComparison.Ordinal) && !root.StartsWith(@"\\?\", StringComparison.Ordinal))
                return @"\Device\Mup\" + root.Substring(2).TrimEnd('\\');
            string name = (root.StartsWith(@"\\?\", StringComparison.Ordinal) ? root.Substring(4) : root).TrimEnd('\\');
            var device = new StringBuilder(1024);
            if (QueryDosDevice(name, device, device.Capacity) == 0) throw Win32(Marshal.GetLastWin32Error());
            string target = device.ToString();
            if (target.StartsWith(@"\??\", StringComparison.Ordinal) ||
                target.StartsWith(@"\Device\LanmanRedirector\", StringComparison.OrdinalIgnoreCase) ||
                target.IndexOf(@"\;", StringComparison.Ordinal) >= 0)
                throw new UnauthorizedAccessException("The drive " + root +
                    " is substituted or mapped and has no owner, so the files on it are not trusted. Nothing was saved.");
            return target;
        }

        static SecurityIdentifier Owner(SafeHandle file)
        {
            IntPtr owner, group, dacl, sacl, security;
            int error = GetSecurityInfo(file, 1, 1, out owner, out group, out dacl, out sacl, out security);
            if (error != 0) throw Win32(error);
            try { return owner == IntPtr.Zero ? null : new SecurityIdentifier(owner); }
            finally { LocalFree(security); }
        }

        public static string Resolve(string path, string within)
        {
#if GOVERNOR_TEST_HOOKS
            if (Failing != 0) throw Win32(Failing);
            string failure = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_RESOLVE_FAILURE");
            if (!String.IsNullOrEmpty(failure) && File.Exists(failure)) throw Win32(1920);
#endif
            string full = TrimFolder(Path.GetFullPath(path));
            var pending = new List<string>(Parts(full));
            int below = pending.Count - Parts(TrimFolder(Path.GetFullPath(within))).Length + 1;
            string shown = Path.GetPathRoot(full), resolved = Device(shown);
            int shownRoot = shown.Length, resolvedRoot = resolved.Length;
            bool missing = false;
            for (int hops = 0; pending.Count > 0; )
            {
                bool strict = pending.Count <= below;
                string part = pending[0];
                pending.RemoveAt(0);
                if (part == ".") continue;
                if (part == "..") { shown = Up(shown, shownRoot); resolved = Up(resolved, resolvedRoot); continue; }
                string next = Join(shown, part);
                if (missing) { shown = next; resolved = Join(resolved, part); continue; }
                using (var entry = CreateFile(next, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero,
                    FileMode.Open, 0x02200000, IntPtr.Zero))
                {
                    if (entry.IsInvalid)
                    {
                        int error = Marshal.GetLastWin32Error();
                        if (error != 2 && error != 3) throw Win32(error);
                        missing = true;
                        shown = next;
                        resolved = Join(resolved, part);
                        continue;
                    }
                    string final = NtPath(entry);
                    int parent = final.LastIndexOf('\\');
                    if (parent < 0 ||
                        !String.Equals(final.Substring(0, parent), resolved, StringComparison.OrdinalIgnoreCase))
                        throw Redirected(path);
                    byte[] data = Reparse(entry);
                    if (data == null) { shown = next; resolved = final; continue; }
                    if (strict) throw Linked(next, "is at or inside the folder it protects");
                    SecurityIdentifier owner;
                    using (var ownerEntry = CreateFile(next, 0x20080,
                        FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, 0x02200000, IntPtr.Zero))
                    {
                        if (ownerEntry.IsInvalid) throw Win32(Marshal.GetLastWin32Error());
                        var entryInfo = new byte[52];
                        var ownerInfo = new byte[52];
                        if (!GetFileInformationByHandle(entry, entryInfo) ||
                            !GetFileInformationByHandle(ownerEntry, ownerInfo))
                            throw Win32(Marshal.GetLastWin32Error());
                        if (BitConverter.ToUInt32(entryInfo, 28) != BitConverter.ToUInt32(ownerInfo, 28) ||
                            BitConverter.ToUInt32(entryInfo, 44) != BitConverter.ToUInt32(ownerInfo, 44) ||
                            BitConverter.ToUInt32(entryInfo, 48) != BitConverter.ToUInt32(ownerInfo, 48))
                            throw Redirected(path);
                        owner = Owner(ownerEntry);
                    }
                    if (owner == null || !Writer(owner, TrustedInstaller))
                        throw Linked(next, "is owned by an account other than SYSTEM, Administrators or TrustedInstaller");
                    string root;
                    string target = Target(data, out root);
                    if (target == null || ++hops > 63) throw Linked(next, "cannot be followed");
                    if (root != null)
                    {
                        shown = root.Length == 0 ? shown.Substring(0, shownRoot) : root;
                        resolved = root.Length == 0 ? resolved.Substring(0, resolvedRoot) : Device(root);
                        shownRoot = shown.Length;
                        resolvedRoot = resolved.Length;
                    }
                    pending.InsertRange(0, target.Split(new[] { '\\' }, StringSplitOptions.RemoveEmptyEntries));
                }
            }
#if GOVERNOR_TEST_HOOKS
            if (Resolved != null) Resolved(path);
#endif
            return resolved;
        }

        static byte[] Reparse(SafeFileHandle entry)
        {
            var info = new byte[52];
            if (!GetFileInformationByHandle(entry, info)) throw Win32(Marshal.GetLastWin32Error());
            if ((BitConverter.ToUInt32(info, 0) & 0x400) == 0) return null;
            var data = new byte[16384];
            uint returned;
            if (!DeviceIoControl(entry, 0x900A8, IntPtr.Zero, 0, data, (uint)data.Length, out returned, IntPtr.Zero))
                throw Win32(Marshal.GetLastWin32Error());
            return (BitConverter.ToUInt32(data, 0) & 0x20000000) == 0 ? null : data;
        }

        static string Target(byte[] data, out string root)
        {
            root = null;
            uint tag = BitConverter.ToUInt32(data, 0);
            int start = tag == 0xA0000003 ? 16 : tag == 0xA000000C ? 20 : 0;
            if (start == 0) return null;
            string target = Encoding.Unicode.GetString(data, start + BitConverter.ToUInt16(data, 8), BitConverter.ToUInt16(data, 10));
            if (tag == 0xA000000C && (BitConverter.ToUInt32(data, 16) & 1) != 0)
            {
                if (target.StartsWith(@"\", StringComparison.Ordinal)) root = "";
                return target;
            }
            if (target.StartsWith(@"\??\UNC\", StringComparison.OrdinalIgnoreCase))
            {
                string[] unc = target.Substring(8).Split(new[] { '\\' }, 3);
                if (unc.Length < 2 || unc[0].Length == 0 || unc[1].Length == 0) return null;
                root = @"\\" + unc[0] + @"\" + unc[1];
                return unc.Length == 3 ? unc[2] : "";
            }
            if (!target.StartsWith(@"\??\", StringComparison.Ordinal)) return null;
            int end = target.IndexOf('\\', 4);
            string name = end < 0 ? target.Substring(4) : target.Substring(4, end - 4);
            string rest = end < 0 ? "" : target.Substring(end + 1);
            if (name.Length == 2 && name[1] == ':') root = name + @"\";
            else if (name.StartsWith("Volume{", StringComparison.OrdinalIgnoreCase)) root = @"\\?\" + name + @"\";
            else return null;
            return rest;
        }

        internal const string MarkerKey = @"SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots";

        public const string RecordFile = "lock-boundary.sid";
        const FileSystemRights WriteRights = FileSystemRights.Write | FileSystemRights.DeleteSubdirectoriesAndFiles |
            FileSystemRights.Delete | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership |
            (FileSystemRights)0x50000000;

        internal static string MovingOwner(object value, string marker)
        {
            var parts = value as string[];
            ulong volume;
            if (parts == null || parts.Length != 5 || parts[0] != "MOVING" ||
                !String.Equals(parts[2], marker, StringComparison.OrdinalIgnoreCase) ||
                !UInt64.TryParse(parts[3], out volume) || parts[4].Length != 32) return null;
            return parts[1];
        }

        public static SecurityIdentifier Recorded(string marker)
        {
            string root;
            bool moving;
            var owner = FindRecord(marker, out root, out moving);
            if (moving) throw Moved(root);
            return owner;
        }

        static SecurityIdentifier FindRecord(string marker, out string root, out bool moving, string limit = null)
        {
            root = null;
            moving = false;
#if GOVERNOR_TEST_HOOKS
            string path = RooIndustries.Optimizer.PolicyRootSecurity.MarkerKey;
#else
            string path = MarkerKey;
#endif
            using (var machine = Microsoft.Win32.RegistryKey.OpenBaseKey(
                Microsoft.Win32.RegistryHive.LocalMachine, Microsoft.Win32.RegistryView.Registry64))
            using (var key = machine.OpenSubKey(path))
            {
                for (string name = marker; !String.IsNullOrEmpty(name); name = Path.GetDirectoryName(name))
                {
                    root = name;
                    var value = key == null ? null : key.GetValue(name);
                    if (value != null)
                    {
                        SecurityIdentifier owner;
                        var pending = MovingOwner(value, name);
                        moving = pending != null;
                        try { owner = new SecurityIdentifier(pending ?? value as string); }
                        catch (ArgumentException error)
                        {
                            throw Refused(LockRecordProblem.Damaged,
                                "The protected folder marker for " + name + " is damaged.", error);
                        }
                        if (owner.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) ||
                            owner.IsWellKnown(WellKnownSidType.LocalSystemSid))
                            throw Refused(LockRecordProblem.NotUser,
                                "The protected folder marker must identify a Windows user.");
                        return owner;
                    }
                    var recorded = FromFile(Path.Combine(name, RecordFile));
                    if (recorded != null) return recorded;
                    if (name == limit) break;
                }
                return null;
            }
        }

        static SecurityIdentifier FromFile(string file)
        {
            string text;
            RawSecurityDescriptor descriptor;
            try
            {
                using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read, 1))
                {
                    descriptor = Security(stream.SafeFileHandle);
                    const int longestSid = 4 + 14 + 15 * 11;
                    var bytes = new byte[longestSid + 1];
                    int count = 0;
                    while (count < bytes.Length)
                    {
                        int read = stream.Read(bytes, count, bytes.Length - count);
                        if (read == 0) break;
                        count += read;
                    }
                    if (count > longestSid)
                        throw Refused(LockRecordProblem.Damaged, "The lock record " + file + " is damaged.");
                    text = Encoding.ASCII.GetString(bytes, 0, count).Trim();
                }
            }
            catch (FileNotFoundException) { return null; }
            catch (DirectoryNotFoundException) { return null; }
            catch (UnauthorizedAccessException error)
            {
                throw Refused(LockRecordProblem.Untrusted,
                    "The lock record " + file + " cannot be read, so it is not trusted. Nothing was saved.", error);
            }
            SecurityIdentifier sid;
            try { sid = new SecurityIdentifier(text); }
            catch (ArgumentException error)
            {
                throw Refused(LockRecordProblem.Damaged, "The lock record " + file + " is damaged.", error);
            }
            if (sid.IsWellKnown(WellKnownSidType.BuiltinUsersSid)) return sid;
            bool trusted = !sid.IsWellKnown(WellKnownSidType.LocalSystemSid) && descriptor.Owner != null &&
                Writer(descriptor.Owner, sid) && descriptor.DiscretionaryAcl != null;
            if (trusted)
                foreach (GenericAce ace in descriptor.DiscretionaryAcl)
                {
                    var known = ace as QualifiedAce;
                    if (known == null) trusted = false;
                    else if (known.AceQualifier != AceQualifier.AccessDenied &&
                        (known.AccessMask & (int)WriteRights) != 0 && !Writer(known.SecurityIdentifier, sid)) trusted = false;
                }
            if (!trusted)
                throw Refused(LockRecordProblem.Untrusted, "The lock record " + file +
                    " can be changed by an account it does not name, so it is not trusted. Nothing was saved.");
            return sid;
        }

        static RawSecurityDescriptor Security(SafeHandle file)
        {
            IntPtr owner, group, dacl, sacl, security;
            int error = GetSecurityInfo(file, 1, 5, out owner, out group, out dacl, out sacl, out security);
            if (error != 0) Marshal.ThrowExceptionForHR(unchecked((int)0x80070000) | error);
            try
            {
                var bytes = new byte[GetSecurityDescriptorLength(security)];
                Marshal.Copy(security, bytes, 0, bytes.Length);
                return new RawSecurityDescriptor(bytes, 0);
            }
            finally { LocalFree(security); }
        }

        static bool Writer(SecurityIdentifier sid, SecurityIdentifier recorded)
        {
            return sid == recorded || sid.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
                sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid);
        }

        public static void Record(string folder, SecurityIdentifier boundary)
        {
            string path = Path.GetFullPath(Path.Combine(folder, RecordFile));
            if (File.Exists(path)) return;
            if (FolderSecurity(folder).DiscretionaryAcl == null)
                boundary = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
            string rights = "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;BU)";
            if (!boundary.IsWellKnown(WellKnownSidType.BuiltinUsersSid) &&
                !boundary.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid))
                rights += "(A;;FA;;;" + boundary.Value + ")";
            var attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(attributes);
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(rights, 1, out attributes.Descriptor, IntPtr.Zero))
                Fail();
            IntPtr pointer = Marshal.AllocHGlobal(attributes.Length);
            string temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                Marshal.StructureToPtr(attributes, pointer, false);
                string expected = Resolve(temporary, folder);
                using (var handle = CreateFile(temporary, 0x40010000, FileShare.None, pointer, FileMode.CreateNew, 0x80, IntPtr.Zero))
                {
                    if (handle.IsInvalid) FailDenied();
                    using (var file = new RooIndustriesTemporaryFile(temporary, path, new FileStream(handle, FileAccess.Write)))
                    {
                        if (!OpenedAt(handle, expected)) throw Redirected(path);
                        var bytes = Encoding.ASCII.GetBytes(boundary.Value);
                        file.Stream.Write(bytes, 0, bytes.Length);
                        file.Stream.Flush(true);
                        file.PublishRecord();
                    }
                }
            }
            finally
            {
                Marshal.FreeHGlobal(pointer);
                LocalFree(attributes.Descriptor);
            }
        }

        static void FailDenied()
        {
            if (Marshal.GetLastWin32Error() != 5) Fail();
            var denied = Marshal.GetExceptionForHR(Marshal.GetHRForLastWin32Error());
            denied.Data[DeniedKey] = true;
            throw denied;
        }

        private static RawSecurityDescriptor FolderSecurity(string folder)
        {
            using (var handle = CreateFile(folder, 0x20000, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero,
                FileMode.Open, 0x02000000, IntPtr.Zero))
            {
                if (handle.IsInvalid) FailDenied();
                return Security(handle);
            }
        }

        public static SecurityIdentifier Classify(string folder)
        {
            var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
            var descriptor = FolderSecurity(folder);
            if (descriptor.DiscretionaryAcl == null) return users;
            var writers = new System.Collections.Generic.HashSet<SecurityIdentifier>();
            if (descriptor.Owner != null) writers.Add(descriptor.Owner);
            var denied = new System.Collections.Generic.Dictionary<SecurityIdentifier, int>();
            int everyoneDenied = 0;
            foreach (GenericAce ace in descriptor.DiscretionaryAcl)
            {
                var known = ace as QualifiedAce;
                if (known == null) return users;
                if ((ace.AceFlags & AceFlags.InheritOnly) != 0) continue;
                var sid = known.SecurityIdentifier;
                int blocked;
                denied.TryGetValue(sid, out blocked);
                if (known.AceQualifier == AceQualifier.AccessDenied)
                {
                    denied[sid] = blocked | known.AccessMask;
                    if (sid.IsWellKnown(WellKnownSidType.WorldSid)) everyoneDenied |= known.AccessMask;
                }
                else if ((known.AccessMask & (int)WriteRights & ~blocked & ~everyoneDenied) != 0) writers.Add(sid);
            }
            writers.RemoveWhere(sid => sid.IsWellKnown(WellKnownSidType.LocalSystemSid));
            bool admins = writers.Remove(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
            if (writers.Count == 0 && admins) return new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            if (writers.Count == 1)
                foreach (var sid in writers)
                    if (sid.AccountDomainSid != null) return sid;
            return users;
        }

        public sealed class Gate : IDisposable
        {
            readonly Mutex mutex;
            string space;

            internal Gate(Mutex mutex, string space) { this.mutex = mutex; this.space = space; }
            public bool WaitOne(int milliseconds = Timeout.Infinite) { return mutex.WaitOne(milliseconds); }
            public void ReleaseMutex() { mutex.ReleaseMutex(); }
            public void Dispose()
            {
                try { mutex.Dispose(); }
                finally { Release(Interlocked.Exchange(ref space, null)); }
            }
        }

        sealed class NamespaceHandle : SafeHandleZeroOrMinusOneIsInvalid
        {
            public NamespaceHandle() : base(true) { }
            protected override bool ReleaseHandle() { return ClosePrivateNamespace(handle, 0); }
        }

        static readonly Dictionary<string, KeyValuePair<SafeHandle, int>> Leases = SharedLeases();

        static Dictionary<string, KeyValuePair<SafeHandle, int>> SharedLeases()
        {
            const string key = "RooIndustries.Storage.Publication.Leases";
            var domain = AppDomain.CurrentDomain;
            lock (domain)
            {
                var leases = domain.GetData(key) as Dictionary<string, KeyValuePair<SafeHandle, int>>;
                if (leases == null)
                    domain.SetData(key,
                        leases = new Dictionary<string, KeyValuePair<SafeHandle, int>>(StringComparer.Ordinal));
                return leases;
            }
        }

        static string Acquire(SecurityIdentifier sid, string alias)
        {
            lock (Leases)
            {
                KeyValuePair<SafeHandle, int> lease;
                if (!Leases.TryGetValue(alias, out lease)) lease = new KeyValuePair<SafeHandle, int>(OpenNamespace(sid, alias), 0);
                Leases[alias] = new KeyValuePair<SafeHandle, int>(lease.Key, lease.Value + 1);
                return alias;
            }
        }

        static void Release(string alias)
        {
            if (alias == null) return;
            lock (Leases)
            {
                var lease = Leases[alias];
                if (lease.Value > 1)
                {
                    Leases[alias] = new KeyValuePair<SafeHandle, int>(lease.Key, lease.Value - 1);
                    return;
                }
                Leases.Remove(alias);
                lease.Key.Dispose();
            }
        }

        static SecurityAttributes Permissions(SecurityIdentifier sid, uint access)
        {
            string rights = "D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x" + access.ToString("X") + ";;;" +
                sid.Value + ")S:(ML;;NW;;;ME)";
            var attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(attributes);
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(rights, 1, out attributes.Descriptor, IntPtr.Zero))
                Fail();
            return attributes;
        }

        public static Gate Open(string marker)
        {
            string root;
            bool moving;
            var sid = FindRecord(marker, out root, out moving);
            if (moving) throw Moved(root);
            if (sid == null)
                throw Refused(LockRecordProblem.Missing,
                    "The folder " + marker + " has no lock record. Open the app as an administrator to repair it.");
            return Open(root, sid);
        }

        public static Gate Open(string marker, SecurityIdentifier sid)
        {
            string alias;
            using (var sha = SHA256.Create())
                alias = "RooIndustriesPublication-" + BitConverter.ToString(
                    sha.ComputeHash(Encoding.UTF8.GetBytes(marker + "|" + sid.Value)), 0, 16).Replace("-", "");
            var attributes = Permissions(sid, SynchronizeAndModify);
            string space = null;
            Mutex result = null;
            try
            {
                try { space = Acquire(sid, alias); }
                catch (System.ComponentModel.Win32Exception error)
                {
                    if (Holds(sid)) throw;
                    throw OtherAccount(marker, sid, error);
                }
                result = new Mutex();
                var handle = CreateMutexEx(ref attributes, alias + @"\Save", 0, SynchronizeAndModify);
                if (handle.IsInvalid)
                {
                    var error = new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                    if (!Holds(sid)) throw OtherAccount(marker, sid, error);
                    Marshal.ThrowExceptionForHR(unchecked((int)0x80070000) | error.NativeErrorCode);
                }
                result.SafeWaitHandle.Dispose();
                result.SafeWaitHandle = handle;
                return new Gate(result, space);
            }
            catch
            {
                if (result != null) result.Dispose();
                Release(space);
                throw;
            }
            finally { LocalFree(attributes.Descriptor); }
        }

        public static void CheckRecordedOwner(string folder)
        {
            string marker = Marker(folder);
            var sid = Recorded(marker);
            if (sid != null && !Holds(sid))
                throw Refused(LockRecordProblem.OtherAccount, "The folder " + marker +
                    " is recorded for another Windows account (" + sid.Value +
                    "), so this account cannot take its save lock.");
        }

        static bool Holds(SecurityIdentifier sid)
        {
            using (var identity = WindowsIdentity.GetCurrent())
                return identity.User == sid || identity.Groups.Contains(sid);
        }

        static InvalidDataException OtherAccount(string marker, SecurityIdentifier sid, Exception error)
        {
            return Refused(LockRecordProblem.OtherAccount, "The folder " + marker +
                " is recorded for another Windows account (" + sid.Value + "), so this account cannot take its save lock: " +
                error.Message, error);
        }

        static NamespaceHandle OpenNamespace(SecurityIdentifier sid, string alias)
        {
            const uint traverse = 2, createObject = 4;
            var bytes = new byte[sid.BinaryLength];
            sid.GetBinaryForm(bytes, 0);
            IntPtr boundary = CreateBoundaryDescriptor(alias, 0);
            if (boundary == IntPtr.Zero) Fail();
            try
            {
                if (!AddSIDToBoundaryDescriptor(ref boundary, bytes)) Fail();
                var attributes = Permissions(sid, traverse | createObject);
                try
                {
                    while (true)
                    {
                        var space = CreatePrivateNamespace(ref attributes, boundary, alias);
                        int error = Marshal.GetLastWin32Error();
                        if (!space.IsInvalid) return space;
                        space.Dispose();
                        if (error != 183) throw new System.ComponentModel.Win32Exception(error);
                        space = OpenPrivateNamespace(boundary, alias);
                        error = Marshal.GetLastWin32Error();
                        if (!space.IsInvalid) return space;
                        space.Dispose();
                        if (error != 2 && error != 3) throw new System.ComponentModel.Win32Exception(error);
                    }
                }
                finally { LocalFree(attributes.Descriptor); }
            }
            finally { DeleteBoundaryDescriptor(boundary); }
        }

        static InvalidDataException Moved(string root)
        {
            return Refused(LockRecordProblem.Moving,
                "The folder " + root + " moved or is still being moved. Nothing was saved. Open the app again.");
        }

        public Publication(string path) : this(path, null, false) { }

        internal Publication(string path, SafeHandle temporary, bool copying)
        {
            string folder = Path.GetDirectoryName(Path.GetFullPath(path));
            string marker = Marker(folder);
            string root;
            bool moving;
            var sid = FindRecord(marker, out root, out moving);
            if (sid == null) return;
            mutex = Open(root, sid);
            bool held = false;
            try
            {
                try
                {
                    held = mutex.WaitOne(0);
                    if (!held)
                    {
#if GOVERNOR_TEST_HOOKS
                        if (Step != null) Step("waiting");
#endif
                        held = mutex.WaitOne(5000);
                    }
                }
                catch (AbandonedMutexException)
                {
                    held = true;
                    CheckLinks(path);
                }
                if (!held) throw new IOException("The app is moving its data folder. Try saving again in a moment.");
                string current;
                bool pending;
                if (Marker(folder) != marker ||
                    FindRecord(marker, out current, out pending, root) != sid || current != root ||
                    !copying && (moving || pending)) throw Moved(root);
                if (!copying)
                {
                    string resolved;
                    try { resolved = Resolve(path, root); }
                    catch (UnauthorizedAccessException error)
                    {
                        error.Data["PathRejected"] = true;
                        throw;
                    }
                    if (temporary != null && !String.Equals(Up(NtPath(temporary), 0), Up(resolved, 0),
                        StringComparison.OrdinalIgnoreCase)) throw Moved(root);
                }
            }
            catch
            {
                if (held) Dispose();
                else mutex.Dispose();
                throw;
            }
        }

        static void CheckLinks(string path)
        {
            using (var file = CreateFile(path, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero,
                FileMode.Open, 0x200000, IntPtr.Zero))
            {
                if (file.IsInvalid)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 2 || error == 3) return;
                    Fail();
                }
                byte[] info = new byte[52];
                if (!GetFileInformationByHandle(file, info)) Fail();
                if (BitConverter.ToUInt32(info, 40) != 1)
                    throw new IOException("The interrupted save left another name for the file. It was kept.");
            }
        }

        public void Dispose()
        {
            if (mutex == null) return;
            try { mutex.ReleaseMutex(); }
            finally { mutex.Dispose(); }
        }

        static bool WaitAfterDenial(int error, string target, System.Diagnostics.Stopwatch timer, int wait, bool waitInUse)
        {
            if (error != 5 && (error != 32 || !waitInUse)) return false;
            var current = new FileInfo(target);
            if (timer.ElapsedMilliseconds >= 5000 || current.Exists && current.IsReadOnly) return false;
            Thread.Sleep((int)Math.Max(0, Math.Min(wait, 5000 - timer.ElapsedMilliseconds)));
            return true;
        }

        public static void WhileDenied(string target, Action move, bool waitInUse = true)
        {
            var timer = System.Diagnostics.Stopwatch.StartNew();
            for (int wait = 25; ; wait = Math.Min(wait * 2, 250))
            {
                try { move(); return; }
                catch (Exception error)
                {
                    if ((error.HResult & ~0xffff) != unchecked((int)0x80070000)
                        || !WaitAfterDenial(error.HResult & 0xffff, target, timer, wait, waitInUse)) throw;
                }
            }
        }

        public static void Link(FileStream stream, string path, Action rename, bool waitInUse = true)
        {
            byte[] name = Encoding.Unicode.GetBytes(Path.GetFileName(path));
            int offset = IntPtr.Size == 8 ? 20 : 12;
            byte[] data = new byte[offset + 4 + name.Length];
            data[0] = 3;
            BitConverter.GetBytes(name.Length).CopyTo(data, offset - 4);
            name.CopyTo(data, offset);
            var timer = System.Diagnostics.Stopwatch.StartNew();
            for (int wait = 25; ; wait = Math.Min(wait * 2, 250))
            {
                int status;
                using (new Publication(path, stream.SafeFileHandle, false))
                {
#if GOVERNOR_TEST_HOOKS
                    if (Step != null) Step("locked");
#endif
                    IoStatus result;
                    status = NtSetInformationFile(stream.SafeFileHandle, out result, data, data.Length, 72);
                    if (status == 0)
                    {
#if GOVERNOR_TEST_HOOKS
                        if (Step != null) Step("linked");
#endif
                        stream.Dispose();
#if GOVERNOR_TEST_HOOKS
                        if (Step != null) Step("closed");
#endif
                        return;
                    }
                    int linkError = RtlNtStatusToDosError(status);
                    if (linkError == 1 || linkError == 50)
                    {
                        rename();
                        return;
                    }
                }
                int error = RtlNtStatusToDosError(status);
                if (!WaitAfterDenial(error, path, timer, wait, waitInUse))
                    Marshal.ThrowExceptionForHR(unchecked((int)0x80070000) | error);
            }
        }

        static void Fail() { Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error()); }

        [StructLayout(LayoutKind.Sequential)]
        struct IoStatus { public IntPtr Result, Information; }
        [StructLayout(LayoutKind.Sequential)]
        struct SecurityAttributes { public int Length; public IntPtr Descriptor; public int Inherit; }

        [DllImport("ntdll.dll")]
        static extern int NtSetInformationFile(SafeFileHandle file, out IoStatus result,
            byte[] data, int size, int kind);
        [DllImport("ntdll.dll")]
        static extern int RtlNtStatusToDosError(int status);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(
            string text, int revision, out IntPtr descriptor, IntPtr size);
        [DllImport("kernel32.dll")]
        static extern IntPtr LocalFree(IntPtr block);
        [DllImport("advapi32.dll")]
        static extern int GetSecurityInfo(SafeHandle handle, int type, int information, out IntPtr owner,
            out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr security);
        [DllImport("advapi32.dll")]
        static extern int GetSecurityDescriptorLength(IntPtr security);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr CreateBoundaryDescriptor(string name, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool AddSIDToBoundaryDescriptor(ref IntPtr boundary, byte[] sid);
        [DllImport("kernel32.dll")]
        static extern void DeleteBoundaryDescriptor(IntPtr boundary);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern NamespaceHandle CreatePrivateNamespace(ref SecurityAttributes attributes,
            IntPtr boundary, string alias);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern NamespaceHandle OpenPrivateNamespace(IntPtr boundary, string alias);
        [DllImport("kernel32.dll")]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool ClosePrivateNamespace(IntPtr space, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeWaitHandle CreateMutexEx(ref SecurityAttributes attributes,
            string name, int flags, uint access);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, FileShare share,
            IntPtr security, FileMode mode, int flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] info);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(SafeFileHandle device, uint control, IntPtr input, uint inputLength,
            byte[] output, uint outputLength, out uint returned, IntPtr overlapped);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern uint GetLongPathName(string path, StringBuilder full, uint length);
        [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandle(SafeHandle handle, StringBuilder path, uint length, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumePathName(string path, StringBuilder root, int length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern int GetDriveType(string root);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint QueryDosDevice(string name, StringBuilder target, int length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeInformation(string root, IntPtr name, int size, IntPtr number,
            IntPtr componentLength, out uint flags, IntPtr format, int capacity);
    }
}
