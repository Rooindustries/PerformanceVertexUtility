using System.ComponentModel;
using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using RooIndustries.Optimizer;

static class OperationFileChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-operation-file-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        var original = new Snapshot(1, "original", Enumerable.Range(0, 128).ToArray());
        var replacement = new Snapshot(2, "replacement", Enumerable.Range(128, 128).ToArray());
        try
        {
            OperationFiles.Write(path, original);
            using (var reader = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
            {
                OperationFiles.Write(path, replacement);
                var fresh = OperationFiles.Read<Snapshot>(path);
                check(fresh.Generation == 2 && fresh.Marker == "replacement" && fresh.Items.SequenceEqual(replacement.Items),
                    "Concurrent state replacement publishes the complete new generation");
                using var text = new StreamReader(reader, Encoding.UTF8, detectEncodingFromByteOrderMarks: true, leaveOpen: true);
                var old = System.Text.Json.JsonSerializer.Deserialize<Snapshot>(text.ReadToEnd(), OperationFiles.Json)!;
                check(old.Generation == 1 && old.Marker == "original" && old.Items.SequenceEqual(original.Items),
                    "An existing shared reader retains the complete previous generation");
                check(!Directory.GetFiles(root, "*.tmp").Any(), "Atomic replacement leaves no temporary file behind");
            }
            OperationFiles.Write(path, original);
            check(OperationFiles.Read<Snapshot>(path).Generation == 1, "Subsequent writes remain reusable after the shared reader closes");
            using (var reader = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                var rejected = false;
                try { OperationFiles.Write(path, replacement); }
                catch (IOException error) when (error.HResult == unchecked((int)0x80070020)) { rejected = true; }
                check(rejected, "A reader that forbids replacement produces a sharing violation");
                var preserved = OperationFiles.Read<Snapshot>(path);
                check(preserved.Generation == 1 && preserved.Marker == "original" && preserved.Items.SequenceEqual(original.Items),
                    "A rejected replacement preserves the complete original generation");
                check(!Directory.GetFiles(root, "*.tmp").Any(), "A rejected replacement removes its temporary file");
            }
            OperationFiles.Write(path, replacement);
            check(OperationFiles.Read<Snapshot>(path).Generation == 2, "A failed replacement can be retried after the reader closes");
            var unpublished = Path.Combine(root, "unpublished.json");
            var staged = OperationFiles.TemporaryPath(unpublished);
            File.WriteAllBytes(staged, System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(replacement, OperationFiles.Json));
            File.SetLastWriteTimeUtc(staged, DateTime.UtcNow.AddMinutes(-1));
            var listed = Directory.GetFileSystemEntries(root).Order().ToArray();
            var typed = OperationFiles.Read<Snapshot>(unpublished);
            var hashed = OperationFiles.ReadHashed<Snapshot>(unpublished);
            check(typed.Generation == 2 && hashed.Value.Generation == 2 && Directory.GetFileSystemEntries(root).Order().SequenceEqual(listed),
                "A read that finds only a complete staged copy returns it and leaves the folder exactly as it was");
            File.Delete(staged);
            var large = Path.Combine(root, "large.json");
            using (var file = File.Create(large)) file.SetLength(Array.MaxLength + 1L);
            var shared = Failure(() => OperationFiles.ReadAllBytes(large));
            var plain = Failure(() => File.ReadAllBytes(large));
            check(shared is IOException && shared.GetType() == plain?.GetType() && shared.Message == plain.Message,
                "An oversized file fails the shared byte read as it fails File.ReadAllBytes, got " + shared?.GetType().Name);
            File.Delete(large);
            var deniedPath = Path.Combine(root, "denied");
            File.WriteAllBytes(deniedPath + ".lock", []);
            var denied = new FileInfo(deniedPath + ".lock").GetAccessControl();
            var deny = FileSystemRights.ReadData | FileSystemRights.WriteData;
            denied.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, deny, AccessControlType.Deny));
            new FileInfo(deniedPath + ".lock").SetAccessControl(denied);
            var refused = LockFailure(deniedPath);
            check(refused is UnauthorizedAccessException && refused.Message == new Win32Exception(5).Message,
                "A lock file the user may not open still fails with access denied, got " + refused?.GetType().Name);
            var lockPath = Path.Combine(root, "claim");
            using (var holder = OperationFiles.Lock(lockPath))
            {
                NativeFiles.DeleteHandle(holder.SafeFileHandle);
                var releasing = LockFailure(lockPath);
                check(releasing is IOException { HResult: unchecked((int)0x80070020) },
                    "A lock taken while its holder is releasing it reads as busy, got " + releasing?.GetType().Name);
            }
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The operation-file fixture removes its directory");
    }
    public static void FallbackMove(Action<bool, string> check)
    {
        var mount = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "roo-industries-fat-" + Guid.NewGuid().ToString("N"))).FullName;
        var image = mount + ".vhdx";
        try
        {
            Diskpart("create vdisk file=\"" + image + "\" maximum=64 type=expandable", "select vdisk file=\"" + image + "\"", "attach vdisk", "create partition primary", "format fs=fat32 quick", "assign mount=\"" + mount + "\"");
            var target = Directory.CreateDirectory(Path.Combine(mount, "state.json")).FullName;
            var failed = Failure(() => OperationFiles.Write(target, new Snapshot(1, "fallback", [])));
            var left = Directory.GetFiles(mount).Select(Path.GetFileName).ToArray();
            check(failed is IOException && left.Length == 0, "On a drive without handle renames, a write whose fallback move fails while its target is missing leaves no temporary file: " + failed?.Message + " " + string.Join(", ", left));
        }
        finally
        {
            if (File.Exists(image)) { Diskpart("select vdisk file=\"" + image + "\"", "detach vdisk"); File.Delete(image); }
            Directory.Delete(mount);
        }
    }
    private static void Diskpart(params string[] commands)
    {
        var script = Path.Combine(Path.GetTempPath(), "roo-industries-diskpart-" + Guid.NewGuid().ToString("N") + ".txt");
        File.WriteAllLines(script, commands.Append("exit"));
        try
        {
            using var diskpart = Process.Start(new ProcessStartInfo("diskpart.exe", "/s \"" + script + "\"") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true }) ?? throw new IOException("diskpart did not start.");
            var output = diskpart.StandardOutput.ReadToEnd(); diskpart.WaitForExit();
            if (diskpart.ExitCode != 0) throw new IOException("diskpart failed: " + output);
        }
        finally { File.Delete(script); }
    }
    private static Exception? Failure(Action action)
    {
        try { action(); return null; }
        catch (Exception error) { return error; }
    }
    private static Exception? LockFailure(string path)
    {
        try { OperationFiles.Lock(path).Dispose(); return null; }
        catch (Exception error) { return error; }
    }
    private sealed record Snapshot(int Generation, string Marker, int[] Items);
}
