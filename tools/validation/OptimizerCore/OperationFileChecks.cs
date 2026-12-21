using System.ComponentModel;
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
            var refusing = Directory.CreateDirectory(Path.Combine(root, "refusing"));
            var refusingRule = refusing.GetAccessControl();
            refusingRule.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.CreateFiles, AccessControlType.Deny));
            refusing.SetAccessControl(refusingRule);
            var create = Failure(() => OperationFiles.Write(Path.Combine(refusing.FullName, "state.json"), original));
            check(create is UnauthorizedAccessException && !Directory.EnumerateFileSystemEntries(refusing.FullName).Any(),
                "A write into a folder that refuses new files fails with access denied and leaves nothing there, got " + create?.GetType().Name);
            var lockPath = Path.Combine(root, "claim");
            File.WriteAllText(lockPath + ".lock:extra", "new");
            check(LockFailure(lockPath) is UnauthorizedAccessException && File.ReadAllText(lockPath + ".lock:extra") == "new",
                "A lock file with a stream is kept intact");
            File.Delete(lockPath + ".lock:extra");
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
