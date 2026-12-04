using System;
using System.IO;
using System.Runtime.InteropServices;

public sealed partial class RooIndustriesProcessGovernor
{
    private const int WriteAndDelete = 0x40010000;
    private const int DispositionInfo = 4;
    private const int RenameInfo = 3;
    private const int RenameInfoEx = 22;
    private const byte ReplaceExisting = 1;
    private const byte ReplacePosix = 3;
    private static readonly int[] RenameExUnsupported = { 1, 50, 87 };

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(
        string path, int access, FileShare share, IntPtr security, FileMode mode, int flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(
        Microsoft.Win32.SafeHandles.SafeFileHandle file, int kind, byte[] information, int length);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle file, byte[] information);

    private static void Logged(System.Collections.Generic.List<System.Collections.Generic.Dictionary<string, object>> logs, Action write)
    {
        try { write(); }
        catch (Exception error)
        {
            if (!RooIndustriesFileReplace.Refused(error)) throw;
            logs.Add(NewLog(error.Message, "error"));
        }
    }

    private static void WriteJsonFile(object value, string path)
    {
        string directory = Path.GetDirectoryName(Path.GetFullPath(path)), temporary = null, identity = null;
        Directory.CreateDirectory(directory);
        byte[] bytes = new System.Text.UTF8Encoding(false).GetBytes(NewSerializer().Serialize(value));
        FileStream stream = null;
        for (int attempt = 0; stream == null; attempt++)
        {
            temporary = Path.Combine(directory, TemporaryName(path));
            var file = CreateFile(temporary, WriteAndDelete, FileShare.Read, IntPtr.Zero, FileMode.CreateNew, 0, IntPtr.Zero);
            if (!file.IsInvalid) stream = new FileStream(file, FileAccess.Write, 1);
            else if (Marshal.GetLastWin32Error() != 80 || attempt == 15) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        }
        bool published = false;
        try
        {
            stream.Write(bytes, 0, bytes.Length);
            stream.Flush(true);
            FileInfo current = new FileInfo(path);
            byte[] basic = new byte[40];
            if (current.Exists) BitConverter.GetBytes(current.CreationTimeUtc.ToFileTimeUtc()).CopyTo(basic, 0);
            SetFileInformationByHandle(stream.SafeFileHandle, 0, basic, basic.Length);
            RooIndustriesFileReplace.Run(path, delegate { published = Renamed(stream.SafeFileHandle, Path.GetFullPath(path)); });
            if (published)
            {
                RooIndustriesFileReplace.Published(path);
                return;
            }
            identity = FileIdentity(stream.SafeFileHandle);
            stream.Dispose();
            if (FileIdentity(temporary) != identity) throw new IOException("Another program replaced " + temporary + ".");
            RooIndustriesFileReplace.Run(path, delegate
            {
                if (File.Exists(path)) File.Replace(temporary, path, null);
                else File.Move(temporary, path);
            });
            published = true;
            RooIndustriesFileReplace.Published(path);
        }
        finally
        {
            if (!published && identity == null) SetFileInformationByHandle(stream.SafeFileHandle, DispositionInfo, new byte[] { 1 }, 1);
            else if (!published && FileIdentity(temporary) == identity) File.Delete(temporary);
            stream.Dispose();
        }
    }

    private static string TemporaryName(string path)
    {
        byte[] name = System.Text.Encoding.UTF8.GetBytes(Path.GetFileName(path).ToUpperInvariant());
        using (var sha = System.Security.Cryptography.SHA256.Create())
        {
            string prefix = BitConverter.ToString(sha.ComputeHash(name)).Replace("-", "").Substring(0, 16);
            return prefix + "." + Guid.NewGuid().ToString("N").Substring(0, 8) + ".tmp";
        }
    }

    private static bool Renamed(Microsoft.Win32.SafeHandles.SafeFileHandle file, string path)
    {
        byte[] name = System.Text.Encoding.Unicode.GetBytes(path);
        byte[] rename = new byte[24 + name.Length];
        rename[0] = ReplacePosix;
        BitConverter.GetBytes(name.Length).CopyTo(rename, 16);
        name.CopyTo(rename, 20);
        if (SetFileInformationByHandle(file, RenameInfoEx, rename, rename.Length)) return true;
        if (Array.IndexOf(RenameExUnsupported, Marshal.GetLastWin32Error()) < 0) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        rename[0] = ReplaceExisting;
        return SetFileInformationByHandle(file, RenameInfo, rename, rename.Length);
    }

    private static string FileIdentity(string path)
    {
        using (var file = CreateFile(path, 0x80, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, 0x200000, IntPtr.Zero))
            return file.IsInvalid ? null : FileIdentity(file);
    }

    private static string FileIdentity(Microsoft.Win32.SafeHandles.SafeFileHandle file)
    {
        byte[] information = new byte[52];
        if (!GetFileInformationByHandle(file, information)) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        return BitConverter.ToString(information, 28, 4) + BitConverter.ToString(information, 44, 8);
    }
}
