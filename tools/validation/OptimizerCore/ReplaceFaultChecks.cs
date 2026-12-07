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
            check(recovered?.Generation == 3 && !File.Exists(path) && File.Exists(orphan), "A complete new generation left under its temporary name while the file is missing is read where it is, and the read changes nothing in the folder: " + lost?.Message);
            File.Delete(orphan);
            orphan = OperationFiles.TemporaryPath(path);
            File.WriteAllText(orphan, JsonSerializer.Serialize(new Snapshot(4, "orphan"), OperationFiles.Json));
            File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddSeconds(-30));
            recovered = OperationFiles.Read<Snapshot>(path);
            check(recovered.Generation == 4 && !File.Exists(path) && File.Exists(orphan), "A write left under the writer's short temporary name is read the same way");
            File.Delete(orphan);
            var stranger = Path.Combine(root, OperationFiles.TemporaryPrefix(path) + "backup-copy.tmp");
            var strangerBytes = Aged(stranger, JsonSerializer.Serialize(new Snapshot(5, "another program"), OperationFiles.Json), 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(lost is FileNotFoundException && !File.Exists(path) && File.ReadAllBytes(stranger).SequenceEqual(strangerBytes),
                "A file that only shares the temporary-name prefix is never taken as the missing file and stays where it is: " + lost?.Message);
            File.Delete(stranger);
            var genuine = OperationFiles.TemporaryPath(path);
            Aged(genuine, JsonSerializer.Serialize(new Snapshot(6, "orphan"), OperationFiles.Json), 60);
            var unrelated = OperationFiles.TemporaryPath(path);
            var unrelatedBytes = Aged(unrelated, "{\"other\":true}", 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(lost is null && recovered?.Generation == 6 && !File.Exists(path) && File.Exists(genuine) && File.ReadAllBytes(unrelated).SequenceEqual(unrelatedBytes),
                "A newer file of another kind under a temporary name is left in place and the complete write beside it is read where it is: " + lost?.Message);
            var cased = OperationFiles.TemporaryPath(Path.Combine(root, "Journal.json"));
            Aged(cased, JsonSerializer.Serialize(new Snapshot(7, "orphan"), OperationFiles.Json), 30);
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(Path.Combine(root, "journal.json")); } catch (Exception error) { lost = error; }
            check(lost is null && recovered?.Generation == 7 && File.Exists(cased) && !File.Exists(Path.Combine(root, "journal.json")),
                "A write left for Journal.json is found by a reader of journal.json, the same file on Windows: " + lost?.Message);
            var live = OperationFiles.TemporaryPath(path);
            using (var writer = new FileStream(live, FileMode.CreateNew, FileAccess.Write, FileShare.Read))
            {
                writer.Write(JsonSerializer.SerializeToUtf8Bytes(new Snapshot(8, "writing"), OperationFiles.Json));
                writer.Flush();
                OperationFiles.Delete<Snapshot>(path);
            }
            lost = null;
            try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            check(lost is FileNotFoundException && File.Exists(live) && !File.Exists(genuine) && File.ReadAllBytes(unrelated).SequenceEqual(unrelatedBytes),
                "A deleted record takes its finished staged copy with it, so the next read finds nothing, while a write still in progress and a file of another kind stay: " + lost?.Message);
            File.Delete(live);
            recovered = null;
            using (var writer = new FileStream(live, FileMode.CreateNew, FileAccess.Write, FileShare.Read))
            {
                writer.Write(JsonSerializer.SerializeToUtf8Bytes(new Snapshot(9, "writing"), OperationFiles.Json));
                writer.Flush();
                File.SetLastWriteTimeUtc(writer.SafeFileHandle, DateTime.UtcNow.AddSeconds(-30));
                lost = null;
                try { recovered = OperationFiles.Read<Snapshot>(path); } catch (Exception error) { lost = error; }
            }
            File.Delete(live);
            check(lost is FileNotFoundException && recovered is null,
                "A write still in progress is never read, even once its temporary file is old: " + (recovered is null ? lost?.Message : "read generation " + recovered.Generation));
            var kept = Path.Combine(root, "journal.invalid");
            OperationFiles.Delete<Snapshot>(Path.Combine(root, "journal.json"), kept);
            check(!File.Exists(cased) && OperationFiles.Read<Snapshot>(kept).Generation == 7 && !File.Exists(Path.Combine(root, "journal.json")),
                "A record set aside under another name keeps the staged copy that was read and leaves nothing behind for the next read");
            var reviews = Path.Combine(root, "cleanup-reviews");
            var review = new string('a', 64);
            ApplicationCleanupRegistrations.Save(reviews, review, new() { ["service"] = "fingerprint" });
            var map = ApplicationCleanupRegistrations.PathFor(reviews, review);
            var finished = OperationFiles.TemporaryPath(map);
            File.Copy(map, finished);
            File.SetLastWriteTimeUtc(finished, DateTime.UtcNow.AddSeconds(-30));
            ApplicationCleanupRegistrations.Remove(reviews, review);
            check(ApplicationCleanupRegistrations.Read(reviews, review) is null && !File.Exists(finished),
                "A removed cleanup review takes its finished staged copy with it, so a later read never brings it back");
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The replace fault fixture removes its directory");
    }

    private static byte[] Aged(string path, string text, int seconds)
    {
        File.WriteAllText(path, text);
        File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddSeconds(-seconds));
        return File.ReadAllBytes(path);
    }
}
