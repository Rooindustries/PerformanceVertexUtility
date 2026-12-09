using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class ReplaceRaceChecks
{
    public static void Run(Action<bool, string> check)
    {
        Race(check, "Read", path => { OperationFiles.Read<Dictionary<string, int>>(path); OperationFiles.HashFile(path); });
        Race(check, "ReadAllText", path => OperationFiles.ReadAllText(path));
        Race(check, "ReadAllBytes", path => OperationFiles.ReadAllBytes(path));
        Mapped(check);
        FolderMove(check);
    }

    private static void FolderMove(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-denied-move-" + Guid.NewGuid().ToString("N"));
        var (staging, folder) = (Path.Combine(root, "staging"), Path.Combine(root, "tool"));
        string Move(Action move)
        {
            try { move(); return "moved"; }
            catch (Exception error) { return error.GetType().Name + " 0x" + error.HResult.ToString("X8") + ": " + error.Message; }
        }
        try
        {
            Directory.CreateDirectory(staging);
            using var open = new FileStream(Path.Combine(staging, ".complete"), FileMode.Create, FileAccess.Write, FileShare.Read);
            var denied = Move(() => Directory.Move(staging, folder));
            var closed = Task.Delay(300).ContinueWith(_ => open.Dispose());
            var outcome = Move(() => OperationFiles.WhileDenied(folder, () => Directory.Move(staging, folder)));
            closed.Wait();
            check(denied.Contains(" 0x80070005") && outcome == "moved" && File.Exists(Path.Combine(folder, ".complete")),
                "A folder publish that Windows denies while a file inside it is open waits and lands once the file closes: " + denied + ", then " + outcome);
        }
        finally { Directory.Delete(root, true); }
    }

    private static void Mapped(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-mapped-replace-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        var image = File.ReadAllBytes(Environment.ProcessPath!);
        string Replace()
        {
            try { OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 2 }); return "written"; }
            catch (Exception error) { return error.GetType().Name + " 0x" + error.HResult.ToString("X8") + ": " + error.Message; }
        }
        bool Kept(byte[] previous) => File.ReadAllBytes(path).SequenceEqual(previous) && !Directory.GetFiles(root, "*.tmp").Any();
        const string Denied = "UnauthorizedAccessException 0x80070005";
        var hidden = false;
        void Hide(bool on)
        {
            hidden = on;
            var user = System.Security.Principal.WindowsIdentity.GetCurrent().User!;
            var list = new System.Security.AccessControl.FileSystemAccessRule(user, System.Security.AccessControl.FileSystemRights.ListDirectory, System.Security.AccessControl.AccessControlType.Deny);
            var read = new System.Security.AccessControl.FileSystemAccessRule(user, System.Security.AccessControl.FileSystemRights.ReadAttributes, System.Security.AccessControl.AccessControlType.Deny);
            var (folder, file) = (new DirectoryInfo(root), new FileInfo(path));
            var (folderAcl, fileAcl) = (folder.GetAccessControl(), file.GetAccessControl());
            if (on) { folderAcl.AddAccessRule(list); fileAcl.AddAccessRule(read); }
            else { folderAcl.RemoveAccessRule(list); fileAcl.RemoveAccessRule(read); }
            file.SetAccessControl(fileAcl);
            folder.SetAccessControl(folderAcl);
        }
        try
        {
            Directory.CreateDirectory(root);
            string outcome;
            using (Image(path, 300)) outcome = Replace();
            check(outcome == "written" && OperationFiles.Read<Dictionary<string, int>>(path)["value"] == 2,
                "A replace waits while another process maps the file it replaces as an image and lands once the image is unmapped: " + outcome);
            var clock = new Stopwatch();
            using (Image(path, 8000)) { clock.Start(); outcome = Replace(); clock.Stop(); }
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(5) && Kept(image),
                "A replace that another process blocks past the wait with an image mapping fails with access denied after 5 seconds and keeps the previous file whole: " + outcome + " after " + clock.ElapsedMilliseconds + " ms");
            using (Image(path, 8000))
            {
                Hide(true);
                clock.Restart();
                outcome = Replace();
                clock.Stop();
                Hide(false);
            }
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(5) && Kept(image),
                "A replace blocked past the wait by an image mapping while the file it replaces can't be seen fails with access denied after 5 seconds, keeps the previous file whole and removes its temporary file: " + outcome + " after " + clock.ElapsedMilliseconds + " ms");
            OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 1 });
            var json = File.ReadAllBytes(path);
            File.SetAttributes(path, FileAttributes.ReadOnly);
            clock.Restart();
            outcome = Replace();
            clock.Stop();
            check(outcome.StartsWith(Denied) && clock.Elapsed < TimeSpan.FromMilliseconds(100) && Kept(json),
                "A replace of a read-only file fails at once with access denied and keeps the previous file whole: " + outcome + " after " + clock.ElapsedMilliseconds + " ms");
        }
        finally
        {
            if (hidden) Hide(false);
            if (File.Exists(path)) File.SetAttributes(path, FileAttributes.Normal);
            Directory.Delete(root, true);
        }
    }

    internal sealed class Holder(Process process) : IDisposable
    {
        public void Dispose()
        {
            if (!process.WaitForExit(10000)) process.Kill();
            process.Dispose();
        }
    }

    internal static Holder Image(string path, int milliseconds)
    {
        File.Copy(Environment.ProcessPath!, path, true);
        var start = new ProcessStartInfo(Environment.ProcessPath!) { RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false, ArgumentList = { "--image-holder", path, milliseconds.ToString() } };
        var process = Process.Start(start)!;
        var line = process.StandardOutput.ReadLine();
        var fault = line == "mapped" ? Replaces(path) : line ?? "it printed nothing";
        if (fault is not null) { process.Kill(); process.WaitForExit(); process.Dispose(); throw new InvalidOperationException("The holding process did not map " + path + " as an image that refuses a replace: " + fault); }
        process.StandardInput.WriteLine();
        return new Holder(process);
    }

    public static void HoldImage(string path, int milliseconds)
    {
        var image = LoadLibraryEx(path, IntPtr.Zero, Unresolved);
        if (image == IntPtr.Zero) { Console.WriteLine("LoadLibraryExW failed with " + Marshal.GetLastWin32Error()); return; }
        Console.WriteLine("mapped");
        Console.ReadLine();
        Thread.Sleep(milliseconds);
        FreeLibrary(image);
    }

    private static string? Replaces(string path)
    {
        var probe = path + ".probe";
        try
        {
            using var file = CreateFile(probe, WriteAndDelete, 0, IntPtr.Zero, CreateNew, 0, IntPtr.Zero);
            if (file.IsInvalid) return "the probe file could not be created: error " + Marshal.GetLastWin32Error();
            var name = Encoding.Unicode.GetBytes(path);
            var offset = IntPtr.Size == 8 ? 20 : 12;
            var rename = new byte[offset + 4 + name.Length];
            rename[0] = ReplacePosix;
            BitConverter.TryWriteBytes(rename.AsSpan(offset - 4), name.Length);
            name.CopyTo(rename, offset);
            if (SetFileInformationByHandle(file, RenameInfoEx, rename, rename.Length)) return "a replace still went through";
            var error = Marshal.GetLastWin32Error();
            return error == 5 ? null : "the replace failed with error " + error + ", not access denied";
        }
        finally { File.Delete(probe); }
    }

    private const uint WriteAndDelete = 0x40010000, CreateNew = 1;
    private const int RenameInfoEx = 22;
    private const byte ReplacePosix = 3;
    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)] private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, byte[] data, int size);
    private const uint Unresolved = 1;
    [DllImport("kernel32.dll", EntryPoint = "LoadLibraryExW", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll")] private static extern bool FreeLibrary(IntPtr module);

    private static void Race(Action<bool, string> check, string name, Action<string> read)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-replace-race-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 0 });
            var stop = DateTime.UtcNow.AddSeconds(3);
            var writes = 0; var writeFailures = 0; var reads = 0; var readFailures = 0; var failure = "";
            var reader = Task.Run(() =>
            {
                while (DateTime.UtcNow < stop)
                {
                    try { read(path); reads++; }
                    catch (IOException) { readFailures++; }
                }
            });
            var writer = Task.Run(() =>
            {
                var value = 0;
                while (DateTime.UtcNow < stop)
                {
                    try { OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = ++value }); writes++; }
                    catch (Exception error) { writeFailures++; failure = error.GetType().Name + ": " + error.Message; }
                }
            });
            Task.WaitAll(reader, writer);
            var counts = $"writes={writes} writeFailures={writeFailures} reads={reads} readFailures={readFailures}";
            Console.WriteLine($"Replace race, {name}: {counts} {failure}");
            check(writes > 100 && reads > 100 && writeFailures == 0 && readFailures == 0,
                $"OperationFiles.{name} never fails or makes a concurrent atomic replace fail");
        }
        finally { Directory.Delete(root, true); }
    }
}
