using System.Diagnostics;
using System.Text.Json;
using RooIndustries.Optimizer;

static class ReplaceFaultChecks
{
    private sealed record Snapshot(int Generation, string Marker);

    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-replace-fault-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "host.json");
        try
        {
            Directory.CreateDirectory(root);
            var orphan = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            File.WriteAllText(orphan, JsonSerializer.Serialize(new Snapshot(3, "orphan"), OperationFiles.Json));
            File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddSeconds(-30));
            Snapshot? recovered = null; Exception? lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(recovered?.Generation == 3 && File.Exists(path) && !File.Exists(orphan), "A complete new generation left under its temporary name while the file is missing is recovered by the next read: " + lost?.Message);
            File.Delete(path);
            orphan = OperationFiles.TemporaryPath(path);
            File.WriteAllText(orphan, JsonSerializer.Serialize(new Snapshot(4, "orphan"), OperationFiles.Json));
            File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddSeconds(-30));
            recovered = OperationFiles.Read<Snapshot>(path);
            check(recovered.Generation == 4 && !File.Exists(orphan), "A write left under the writer's short temporary name is recovered the same way");
            File.Delete(path);
            var stranger = Path.Combine(root, OperationFiles.TemporaryPrefix(path) + "backup-copy.tmp");
            var strangerBytes = Aged(stranger, JsonSerializer.Serialize(new Snapshot(5, "another program"), OperationFiles.Json), 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(lost is FileNotFoundException && !File.Exists(path) && File.ReadAllBytes(stranger).SequenceEqual(strangerBytes),
                "A file that only shares the temporary-name prefix is never taken as the missing file and stays where it is: " + lost?.Message);
            File.Delete(stranger);
#if GOVERNOR_TEST_HOOKS
            var reportBytes = JsonSerializer.SerializeToUtf8Bytes(new Snapshot(7, "report"), OperationFiles.Json);
            var start = new ProcessStartInfo(Environment.ProcessPath ?? throw new InvalidOperationException("No writer executable.")) { UseShellExecute = false };
            start.ArgumentList.Add("--interrupted-report-child");
            start.ArgumentList.Add(path);
            start.Environment["ROO_INDUSTRIES_TEST_REPORT_PAUSE_MS"] = "30000";
            string[] left = [];
            var exitedFirst = false;
            using (var child = Process.Start(start) ?? throw new InvalidOperationException("No writer started."))
            {
                try
                {
                    var deadline = DateTime.UtcNow.AddSeconds(60);
                    while (!child.HasExited && DateTime.UtcNow < deadline &&
                        !(left = Directory.GetFiles(root, OperationFiles.TemporaryPrefix(path) + "*")).Any(file => new FileInfo(file).Length == reportBytes.Length)) Thread.Sleep(20);
                    exitedFirst = child.HasExited;
                }
                finally { if (!child.HasExited) child.Kill(); child.WaitForExit(); }
            }
            foreach (var file in left) File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddSeconds(-30));
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(!exitedFirst && left.Length == 1 && lost is FileNotFoundException && !File.Exists(path) && File.ReadAllBytes(left[0]).SequenceEqual(reportBytes),
                "A report whose writer was killed after its flush and before its rename is never taken as the missing operation file: " + lost?.Message);
            foreach (var file in left) File.Delete(file);
#endif
            var genuine = OperationFiles.TemporaryPath(path);
            Aged(genuine, JsonSerializer.Serialize(new Snapshot(6, "orphan"), OperationFiles.Json), 60);
            var unrelated = OperationFiles.TemporaryPath(path);
            var unrelatedBytes = Aged(unrelated, "{\"other\":true}", 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(lost is null && recovered?.Generation == 6 && !File.Exists(genuine) && File.ReadAllBytes(unrelated).SequenceEqual(unrelatedBytes),
                "A newer file of another kind under a temporary name is left in place and the complete write beside it is recovered: " + lost?.Message);
            var cased = OperationFiles.TemporaryPath(Path.Combine(root, "Journal.json"));
            Aged(cased, JsonSerializer.Serialize(new Snapshot(7, "orphan"), OperationFiles.Json), 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(Path.Combine(root, "journal.json")); } catch (Exception error) { lost = error; }
            check(lost is null && recovered?.Generation == 7 && !File.Exists(cased),
                "A write left for Journal.json is found by a reader of journal.json, the same file on Windows: " + lost?.Message);
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The replace fault fixture removes its directory");
    }

#if GOVERNOR_TEST_HOOKS
    public static void ReportChild(string path) => OperationFiles.WriteReport(path, new Snapshot(7, "report"));
#endif

    private static byte[] Aged(string path, string text, int seconds)
    {
        File.WriteAllText(path, text);
        File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddSeconds(-seconds));
        return File.ReadAllBytes(path);
    }
}
