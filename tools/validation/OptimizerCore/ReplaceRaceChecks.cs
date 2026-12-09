using System.Diagnostics;
using System.Text;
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
            var outcome = Move(() => OperationFiles.WhileDenied(() => Directory.Move(staging, folder)));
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
        void Reset() => OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 1 });
        string Replace()
        {
            try { OperationFiles.Write(path, new Dictionary<string, int> { ["value"] = 2 }); return "written"; }
            catch (Exception error) { return error.GetType().Name + " 0x" + error.HResult.ToString("X8") + ": " + error.Message; }
        }
        bool Kept() => OperationFiles.Read<Dictionary<string, int>>(path)["value"] == 1 && !Directory.GetFiles(root, "*.tmp").Any();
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
            Reset();
            using (Map(path, 300)) outcome = Replace();
            check(outcome == "written" && OperationFiles.Read<Dictionary<string, int>>(path)["value"] == 2,
                "A replace waits while another process maps the file it replaces and lands once the mapping closes: " + outcome);
            var clock = new Stopwatch();
            Reset();
            using (Map(path, 5000)) { clock.Start(); outcome = Replace(); clock.Stop(); }
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(1) && Kept(),
                "A replace that another process blocks past the wait fails with access denied and keeps the previous file whole: " + outcome + " after " + clock.ElapsedMilliseconds + " ms");
            Reset();
            using (Map(path, 5000))
            {
                Hide(true);
                outcome = Replace();
                Hide(false);
            }
            check(outcome.StartsWith(Denied) && Kept(),
                "A replace blocked past the wait while the file it replaces can't be seen fails with access denied, keeps the previous file whole and removes its temporary file: " + outcome);
            Reset();
            File.SetAttributes(path, FileAttributes.ReadOnly);
            clock.Restart();
            outcome = Replace();
            clock.Stop();
            check(outcome.StartsWith(Denied) && clock.Elapsed >= TimeSpan.FromSeconds(1) && Kept(),
                "A replace the file system refuses for good fails with access denied after the wait and keeps the previous file whole: " + outcome);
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

    internal static Holder Map(string path, int milliseconds)
    {
        var script = "$ErrorActionPreference='Stop';try{$s=[IO.File]::Open(" + RooIndustriesPowerShellText.Literal(path) + ",'Open','Read','ReadWrite, Delete');" +
            "$m=[IO.MemoryMappedFiles.MemoryMappedFile]::CreateFromFile($s,[NullString]::Value,0,'Read',$null,'None',$true);$s.Dispose();" +
            "$v=$m.CreateViewAccessor(0,0,'Read');[Console]::Out.WriteLine('mapped');[Console]::Out.Flush();" +
            "Start-Sleep -Milliseconds " + milliseconds + ";$v.Dispose();$m.Dispose()}catch{[Console]::Out.WriteLine($_.Exception.Message);exit 1}";
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe")) { RedirectStandardOutput = true, UseShellExecute = false };
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(script)) }) start.ArgumentList.Add(argument);
        var process = Process.Start(start)!;
        var line = process.StandardOutput.ReadLine();
        var fault = line == "mapped" ? Truncates(path) : line ?? "it printed nothing";
        if (fault is not null) { process.Kill(); throw new InvalidOperationException("The mapping process did not map " + path + ": " + fault); }
        return new Holder(process);
    }

    private static string? Truncates(string path)
    {
        try
        {
            using var probe = new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            probe.SetLength(probe.Length - 1);
            return "the file could still be truncated";
        }
        catch (IOException error) when (error.HResult == unchecked((int)0x800704C8)) { return null; }
        catch (Exception error) { return error.Message; }
    }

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
