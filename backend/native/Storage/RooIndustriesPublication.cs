using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Storage;
public sealed class RooIndustriesTemporaryFile : IDisposable {
    static readonly bool Windows = Environment.OSVersion.Platform == PlatformID.Win32NT;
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
    bool link;
    string identity;
    bool held = true, finished, published;
    RooIndustriesTemporaryFile(string name, string path, FileStream stream)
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
        SafeFileHandle file = CreateFileW(name, 0x40010000, FileShare.Read, IntPtr.Zero,
            FileMode.CreateNew, links ? Publication.DeleteOnClose : 0, IntPtr.Zero);
        if (!file.IsInvalid)
            return new RooIndustriesTemporaryFile(name, path, new FileStream(file, FileAccess.Write, 1))
                { link = links };
        if (Marshal.GetLastWin32Error() != 80) Fail();
        return null;
    }
    public void Publish() {
        Stream.Flush(true);
        finished = true;
        if (Windows) {
            FileInfo current = new FileInfo(target);
            byte[] basic = new byte[40];
            if (current.Exists) BitConverter.GetBytes(current.CreationTimeUtc.ToFileTimeUtc()).CopyTo(basic, 0);
            if (!SetFileInformationByHandle(Stream.SafeFileHandle, 0, basic, basic.Length)) Fail();
            if (link) {
                Publication.Link(Stream, target);
                published = true;
                return;
            }
            if (Renamed(22, 3)) { published = true; return; }
            int refused = Marshal.GetLastWin32Error();
            if (refused != 1 && refused != 50 && refused != 87) Fail();
            if (Renamed(3, 1)) { published = true; return; }
            identity = Identity(Stream.SafeFileHandle);
            Stream.Dispose();
            held = false;
        }
        if (!Ours())
            throw new IOException("Another program replaced the temporary file " + Name + ". It was left as it is.");
        try {
            if (File.Exists(target)) File.Replace(Name, target, null);
            else File.Move(Name, target);
        } catch (IOException error) {
            int code = error.HResult & 0xffff;
            if ((code != 1176 && code != 1177) || File.Exists(target)) throw;
            File.Move(Name, target);
        }
        published = true;
    }
    public void Dispose() {
        try {
            if (link || published || finished && !File.Exists(target)) return;
            if (held && Windows) SetFileInformationByHandle(Stream.SafeFileHandle, 4, new byte[] { 1 }, 1);
            else if (Ours()) File.Delete(Name);
        } finally { Stream.Dispose(); }
    }
    bool Renamed(int kind, byte flags) {
        byte[] name = Encoding.Unicode.GetBytes(target);
        int offset = IntPtr.Size == 8 ? 20 : 12;
        byte[] rename = new byte[offset + name.Length + 8];
        rename[0] = flags;
        BitConverter.GetBytes(name.Length).CopyTo(rename, offset - 4);
        name.CopyTo(rename, offset);
        return SetFileInformationByHandle(Stream.SafeFileHandle, kind, rename, rename.Length);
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
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Security.Cryptography;
    using System.Security.Principal;
    using System.Text;
    using System.Threading;
    using Microsoft.Win32.SafeHandles;

    public sealed class Publication : IDisposable
    {
        public const int DeleteOnClose = 0x04000000;
        const uint HardLinks = 0x00400000;
        const uint SynchronizeAndModify = 0x100001;
        readonly Mutex mutex;
#if GOVERNOR_TEST_HOOKS
        internal static Action<string> Step;
#endif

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
            return (flags & HardLinks) != 0;
        }

        public static string Canonical(string path)
        {
            string existing = Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar);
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
            return Path.GetFullPath(combined).TrimEnd(Path.DirectorySeparatorChar);
        }

        public static string Marker(string folder) { return Canonical(folder).ToUpperInvariant(); }

        public static string MutexName(string marker)
        {
            using (var sha = SHA256.Create())
                return "Global" + Path.DirectorySeparatorChar + "RooIndustriesGovernorSecure-" +
                    BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(marker)), 0, 16).Replace("-", "");
        }

        public static Mutex Open(string marker)
        {
            string user;
            using (var identity = WindowsIdentity.GetCurrent()) user = identity.User.Value;
            string rights = "D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;" + user + ")S:(ML;;NW;;;ME)";
            var attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(attributes);
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(rights, 1, out attributes.Descriptor, IntPtr.Zero))
                Fail();
            try
            {
                var handle = CreateMutexEx(ref attributes, MutexName(marker), 0, SynchronizeAndModify);
                if (handle.IsInvalid) Fail();
                var result = new Mutex();
                result.SafeWaitHandle.Dispose();
                result.SafeWaitHandle = handle;
                return result;
            }
            finally { LocalFree(attributes.Descriptor); }
        }

        public Publication(string path)
        {
            mutex = Open(Marker(Path.GetDirectoryName(Path.GetFullPath(path))));
            try
            {
                if (!mutex.WaitOne(5000))
                    throw new IOException("The app is moving its data folder. Try saving again in a moment.");
            }
            catch (AbandonedMutexException)
            {
                try { CheckLinks(path); }
                catch { Dispose(); throw; }
            }
            catch { mutex.Dispose(); throw; }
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
            try { mutex.ReleaseMutex(); }
            finally { mutex.Dispose(); }
        }

        public static void Link(FileStream stream, string path)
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
                using (new Publication(path))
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
                }
                int error = RtlNtStatusToDosError(status);
                var current = new FileInfo(path);
                if (error != 5 || timer.ElapsedMilliseconds >= 5000 || current.Exists && current.IsReadOnly)
                    Marshal.ThrowExceptionForHR(unchecked((int)0x80070000) | error);
                Thread.Sleep((int)Math.Max(0, Math.Min(wait, 5000 - timer.ElapsedMilliseconds)));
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
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeWaitHandle CreateMutexEx(ref SecurityAttributes attributes,
            string name, int flags, uint access);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, FileShare share,
            IntPtr security, FileMode mode, int flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern uint GetLongPathName(string path, StringBuilder full, uint length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumePathName(string path, StringBuilder root, int length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern int GetDriveType(string root);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeInformation(string root, IntPtr name, int size, IntPtr number,
            IntPtr componentLength, out uint flags, IntPtr format, int capacity);
    }
}
