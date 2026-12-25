using System.Text;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class CleanupUndoChecks
{
    private sealed record Point(string Name, int Call, string Mode, string? Moved = null, bool Young = false,
        bool Resume = false, bool Lost = false, bool Again = false);

    private const string OneApp = "One app";
    private const string OnlyOfOne = "Only app of a batch";
    private const string SecondOfTwo = "Second app of two";
    private const string FirstOfTwo = "First app of two";
    private const string Stranger = "another program's file";
    private const string Torn = "{\"schemaVersion\":";
    private const string Waiting =
        "Undo that cannot read the file journal yet says it needs reconciliation and keeps Restore available";
    private const string Undone =
        "Undo puts back everything that was removed, keeps another program's file and reports restored";
    private const string Unstarted =
        "An app that could not start leaves nothing to undo: Undo is not offered and the app shows as not started";
    private const string Unknown =
        "Undo that finds a changed app's record missing says it needs reconciliation and keeps Restore available";
    private const string Partial =
        "Undo of the first app alone leaves the batch partly restored while the app applied on its own is still changed";
    private const string Again =
        "Undo after the app is cleaned on its own a second time puts it back again instead of trusting the restored entry";
    private const string Foreign =
        "Undo leaves a cleanup made under another review to that review's own Undo, which still puts it back";
    private const string Refused =
        "An app installed inside the folder stops the cleanup there for its ownership, before Undo runs";
    private const string Refusal = "This leftover is protected, shared or has incomplete ownership evidence: ";
    private const string Changed = "Installed app ownership changed after review. Scan leftovers again.";

    private static readonly Point[] Points =
    [
        new("refused before anything", 1, "refuse"),
        new("stopped before anything", 1, "stop"),
        new("refused as the registry part starts", 2, "refuse"),
        new("stopped as the registry part starts", 2, "stop"),
        new("refused at the registry commit", 3, "refuse"),
        new("stopped before the registry commit", 3, "stop"),
        new("refused after the registry commit", 4, "refuse"),
        new("refused after the registry commit, its record lost afterwards", 4, "refuse", Lost: true),
        new("stopped after the registry commit", 4, "stop"),
        new("stopped after the registry commit, its journal left under a temporary name", 4, "stop", "registry"),
        new("stopped after the registry commit, the app journal left under a temporary name", 4, "stop", "app"),
        new("stopped after the registry commit, a torn file journal left under an earlier version's temporary name", 4, "stop", "torn"),
        new("refused after the file backup", 5, "refuse"),
        new("stopped after the file backup", 5, "stop"),
        new("refused after some deletions", 5, "insert"),
        new("stopped after some deletions", 5, "insert-stop"),
        new("stopped after some deletions, the file journal left under a temporary name", 5, "insert-stop", "files"),
        new("stopped after some deletions, the file journal still being written", 5, "insert-stop", "files", Young: true),
        new("stopped after some deletions, the file journal left under a temporary name, then resumed", 5, "insert-stop",
            "files", Resume: true),
        new("stopped before its app journal", 0, "stop"),
        new("stopped before its app journal, undone, then applied on its own", 0, "stop", Again: true),
        new("refused before its app journal", 0, "refuse"),
        new("stopped after the first app, then applied on its own", 0, "direct"),
        new("stopped after the first app, then applied on its own under another review", 0, "foreign"),
    ];

    public static void Run(Action<bool, string> check, string? records = null)
    {
        var root = TestFixtures.InheritingRoot("cleanup-undo");
        var registryRoot = "Software\\RooIndustriesCleanupUndoTests\\" + Guid.NewGuid().ToString("N");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        var previews = new List<ApplicationCleanupPreview>();
        OwnedRegistryKey? owned = null;
        try
        {
            owned = OwnedRegistryKey.Create(hive, registryRoot);
            var index = 0;
            foreach (var layout in new[] { OneApp, OnlyOfOne, SecondOfTwo, FirstOfTwo })
                foreach (var point in Points.Where(point => layout == OneApp ? point.Call > 0
                    : point.Mode is not ("direct" or "foreign") || layout == SecondOfTwo))
                    foreach (var (passed, message) in Scenario(layout, point, ++index))
                        check(passed, layout + ", " + point.Name + ": " + message);
        }
        finally
        {
            foreach (var preview in previews)
                if (preview.Registry is { } part)
                {
                    var receipt = OperationFiles.Read<RegistryCleanupPreview>(part.PreviewPath).Receipt;
                    hive.DeleteSubKeyTree(receipt.KeyPath, false);
                }
            owned?.Dispose();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Undo validation removes its files, registry data and commit receipts");

        List<(bool, string)> Scenario(string layout, Point point, int index)
        {
            var results = new List<(bool, string)>();
            var runRoot = Path.Combine(root, index.ToString());
            var keys = registryRoot + "\\" + index;
            var operations = Path.Combine(runRoot, "operations");
            var journals = records is null ? operations : Directory.CreateDirectory(Path.Combine(records, index.ToString())).FullName;
            string[] folders = records is null ? [operations] : [operations, journals];
            string[] labels = layout == OneApp || layout == OnlyOfOne ? ["One"] : ["One", "Two"];
            var failingLabel = layout == SecondOfTwo ? "Two" : "One";
            var failing = "fixture:undo-" + failingLabel;
            var unreviewed = Path.Combine(runRoot, "Roo Industries Undo " + failingLabel, "unreviewed.txt");
            var contexts = new Dictionary<string, CleanupContext>();
            var parts = new Dictionary<string, CleanupPart>();
            var batchPath = Path.Combine(journals, "batch-review.json");
            var batchJournal = Path.Combine(journals, "batch-journal.json");
            var calls = 0;
            var armed = false;
            Dictionary<string, byte[]>? snapshot = null;
            var backups = new List<FileStream>();
            string Of(string label)
            {
                var folder = Path.Combine(runRoot, "Roo Industries Undo " + label);
                string Text(string file) => File.Exists(Path.Combine(folder, file))
                    ? File.ReadAllText(Path.Combine(folder, file))
                    : "missing";
                using var key = hive.OpenSubKey(keys + "\\Roo Industries Undo " + label);
                return (key?.GetValue("Original") as string ?? "missing") + "," + Text("data.txt") + "," + Text("notes.txt");
            }
            string State() => string.Join("|", labels.Select(Of));
            string Others() => string.Join("|", labels.Where(label => label != failingLabel).Select(Of));
            void Inject(string appId)
            {
                if (point.Mode == "refuse")
                {
                    var newcomer = contexts[appId].Application with
                    {
                        AppId = "fixture:undo-newcomer", DisplayName = "Roo Industries Undo Newcomer",
                        InstallLocation = Path.Combine(runRoot, "Roo Industries Undo " + failingLabel, "Newcomer"),
                    };
                    contexts[appId] = contexts[appId] with { Peers = [.. contexts[appId].Peers, newcomer] };
                }
                if (point.Mode.StartsWith("insert", StringComparison.Ordinal)) File.WriteAllText(unreviewed, Stranger);
                if (point.Mode.EndsWith("stop", StringComparison.Ordinal)) snapshot = Snapshot(folders);
                if (point.Mode != "stop") return;
                foreach (var path in snapshot!.Keys.Where(path => Path.GetFileName(path).StartsWith("file-backup-", StringComparison.Ordinal)))
                    backups.Add(File.OpenRead(path));
                throw new IOException("The app stopped here.");
            }
            ApplicationCleanup App(string appId) => new(() =>
            {
                if (armed && appId == failing && ++calls == point.Call) Inject(appId);
                return contexts[appId];
            }, [runRoot], [new("CurrentUser", "Registry64", keys, "key", null)], registrationsFolder: runRoot + "-maps");
            var batch = new CleanupBatch((_, appId) =>
            {
                if (armed && point.Mode is ("direct" or "foreign") && appId != failing) CleanupBatch.Cancel(batchJournal);
                if (armed && appId == failing && point.Call == 0)
                {
                    Inject(appId);
                    throw new IOException("The app could not start its cleanup.");
                }
                return App(appId);
            });
            string Apply()
            {
                var part = parts[failing];
                if (layout == OneApp) return string.Join("; ", App(failing).Apply(part.PreviewPath, part.ReviewHash, part.JournalPath).Errors);
                var entries = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), batchJournal).Entries;
                var operationId = OperationFiles.Read<ApplicationCleanupPreview>(part.PreviewPath).OperationId;
                return entries.Single(entry => entry.OperationId == operationId).Error ?? "";
            }
            (string Status, bool Offered, string Errors) Undo()
            {
                if (layout == OneApp)
                {
                    var journal = App(failing).Restore(parts[failing].JournalPath);
                    return (journal.Status, journal.Status != "restored", string.Join("; ", journal.Errors));
                }
                var result = batch.Restore(batchJournal);
                var errors = string.Join("; ", result.Entries.Select(entry => entry.Status + " " + entry.Error));
                return (result.Status, CleanupBatch.HasRestorableEntries(result), errors);
            }
            try
            {
                var apps = new List<CleanupApplication>();
                foreach (var label in labels)
                {
                    var name = "Roo Industries Undo " + label;
                    var folder = Directory.CreateDirectory(Path.Combine(runRoot, name)).FullName;
                    File.WriteAllText(Path.Combine(folder, "data.txt"), label + " data");
                    File.WriteAllText(Path.Combine(folder, "notes.txt"), label + " notes");
                    using (var key = hive.CreateSubKey(keys + "\\" + name)) key.SetValue("Original", label + " registry");
                    apps.Add(new()
                    {
                        AppId = "fixture:undo-" + label, DisplayName = name, Publisher = "Roo Industries",
                        InstallLocation = folder, PackageFamilyName = null,
                    });
                }
                foreach (var app in apps)
                {
                    var authority = new CleanupAuthority
                    {
                        AppId = app.AppId, Owner = OperationOwner.Current(),
                        ProviderIdentityHash = OperationFiles.Hash(Encoding.UTF8.GetBytes(app.DisplayName)),
                        ProviderQueryComplete = true, RegistrationPresent = false,
                        RebootPending = false, RemoverRunning = false, RemovalResolved = true,
                    };
                    contexts[app.AppId] = new(Path.Combine(runRoot, "queue.json"), authority, app, apps.ToArray(), true);
                }
                var before = State();
                var othersBefore = Others();
                ApplicationCleanupPreview? plan = null;
                foreach (var label in labels)
                {
                    var appId = "fixture:undo-" + label;
                    var engine = App(appId);
                    var reviewPath = Path.Combine(operations, label, "review.json");
                    var selected = engine.Scan(CancellationToken.None).Candidates.Select(item => item.ItemId).ToArray();
                    var reviewed = engine.Preview(reviewPath, selected, true, true);
                    previews.Add(reviewed);
                    if (reviewed.Registry is null || reviewed.Files is null)
                        throw new InvalidDataException("The review misses the app's folder or key.");
                    var journalPath = Path.Combine(journals, label, "journal.json");
                    parts[appId] = new(reviewPath, OperationFiles.HashFile(reviewPath), journalPath);
                    if (appId == failing) plan = reviewed;
                }
                if (layout != OneApp) CleanupBatch.Preview(batchPath, parts.Values.ToArray());
                armed = true;
                string stopped;
                try { stopped = Apply(); }
                finally { foreach (var backup in backups) backup.Dispose(); }
                armed = false;
                if (point.Mode == "refuse" && point.Call > 0)
                {
                    var folder = plan!.Selection.Single(item => item.Registry is null).Target;
                    var named = stopped.Contains(Changed, StringComparison.Ordinal) || stopped.Contains(Refusal + folder, StringComparison.Ordinal);
                    results.Add((named, Refused + (named ? "" : " (got " + stopped + ")")));
                }
                var fileJournal = plan!.Files!.JournalPath;
                if (snapshot is not null) Rewind(folders, snapshot, point.Mode == "insert-stop" ? fileJournal : null);
                if (point.Mode == "insert-stop")
                {
                    var interrupted = FileCleanupLog.Read(fileJournal);
                    interrupted.Status = "deleting";
                    foreach (var entry in interrupted.Entries) entry.Error = null;
                    OperationFiles.Write(fileJournal, interrupted);
                }
                var moved = point.Moved switch
                {
                    "files" => Orphan(fileJournal, point.Young),
                    "registry" => Orphan(plan.Registry!.JournalPath, false),
                    "app" => Orphan(parts[failing].JournalPath, false),
                    "torn" => TornWrite(fileJournal),
                    _ => null,
                };
                if (point.Mode is "direct" or "foreign")
                {
                    var own = parts[failing];
                    var reviewPath = own.PreviewPath;
                    if (point.Mode == "foreign")
                    {
                        var engine = App(failing);
                        reviewPath = Path.Combine(operations, failingLabel, "review-again.json");
                        var selected = engine.Scan(CancellationToken.None).Candidates.Select(item => item.ItemId).ToArray();
                        previews.Add(engine.Preview(reviewPath, selected, true, true));
                    }
                    App(failing).Apply(reviewPath, OperationFiles.HashFile(reviewPath), own.JournalPath);
                }
                if (point.Mode == "direct")
                {
                    var first = batch.Restore(batchJournal, ["fixture:undo-One"]);
                    var partial = first.Status == "partiallyRestored" && CleanupBatch.HasRestorableEntries(first);
                    results.Add((partial, Partial + (partial ? "" : " (got " + first.Status + ")")));
                }
                if (point.Lost) File.Delete(layout == OneApp ? plan.Registry!.JournalPath : parts[failing].JournalPath);
                if (point.Resume) Apply();
                if (point.Mode == "refuse" && point.Call == 0 && layout != SecondOfTwo)
                {
                    var saved = CleanupBatch.ReadJournal(batchJournal);
                    var refused = false;
                    try { batch.Restore(batchJournal); }
                    catch (InvalidDataException error)
                    {
                        refused = error.Message.Contains("no attempted cleanup", StringComparison.Ordinal);
                    }
                    var unstarted = saved.Entries[0].Status == "pending" && !CleanupBatch.HasRestorableEntries(saved);
                    results.Add((unstarted && refused && State() == before, Unstarted));
                    return results;
                }
                if (point.Young)
                {
                    var unread = Undo();
                    var waiting = unread.Status == "needsReconciliation" && unread.Offered && State() != before;
                    var detail = waiting ? "" : " (got " + unread.Status + ", offered " + unread.Offered + ")";
                    results.Add((waiting, Waiting + detail));
                    File.SetLastWriteTimeUtc(moved!, DateTime.UtcNow.AddSeconds(-30));
                }
                var undone = Undo();
                var got = " (got " + undone.Status + ", offered " + undone.Offered + ", " + State() + ": " + undone.Errors;
                got += ")";
                if (point.Lost)
                {
                    var unknown = undone.Status == "needsReconciliation" && undone.Offered && Others() == othersBefore
                        && Of(failingLabel).StartsWith("missing,", StringComparison.Ordinal);
                    results.Add((unknown, Unknown + (unknown ? "" : got)));
                    return results;
                }
                if (point.Mode == "foreign")
                {
                    var left = undone.Status == "restored" && !undone.Offered && Others() == othersBefore
                        && Of(failingLabel) == "missing,missing,missing";
                    var own = App(failing).Restore(parts[failing].JournalPath);
                    var back = own.Status == "restored" && State() == before;
                    var detail = left && back ? "" : got + " then " + own.Status + ", " + State();
                    results.Add((left && back, Foreign + detail));
                    return results;
                }
                if (point.Again && undone.Status == "restored")
                {
                    var own = parts[failing];
                    App(failing).Apply(own.PreviewPath, own.ReviewHash, own.JournalPath);
                    var cleaned = State() != before;
                    var second = Undo();
                    var back = cleaned && second.Status == "restored" && !second.Offered && State() == before;
                    var seen = " (got " + second.Status + ", cleaned " + cleaned + ", " + State() + ")";
                    results.Add((back, Again + (back ? "" : seen)));
                }
                var after = State();
                var inserted = point.Mode.StartsWith("insert", StringComparison.Ordinal);
                var kept = (!inserted || File.ReadAllText(unreviewed) == Stranger) && (point.Moved != "torn" || File.ReadAllText(moved!) == Torn);
                var passed = undone.Status == "restored" && !undone.Offered && after == before && kept;
                results.Add((passed, Undone + (passed ? "" : got + " kept " + kept)));
            }
            catch (Exception error)
            {
                results.Add((false, "the scenario stopped: " + error.GetType().Name + ": " + error.Message));
            }
            return results;
        }
    }

    private static Dictionary<string, byte[]> Snapshot(string[] folders)
        => folders.SelectMany(directory => Directory.EnumerateFiles(directory, "*", SearchOption.AllDirectories))
            .Where(path => !path.EndsWith(".lock", StringComparison.OrdinalIgnoreCase))
            .ToDictionary(path => path, Bytes, StringComparer.OrdinalIgnoreCase);

    private static byte[] Bytes(string path)
    {
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        var bytes = new byte[file.Length];
        file.ReadExactly(bytes);
        return bytes;
    }

    private static void Rewind(string[] folders, Dictionary<string, byte[]> snapshot, string? kept)
    {
        bool Kept(string path) => string.Equals(path, kept, StringComparison.OrdinalIgnoreCase);
        foreach (var path in folders.SelectMany(directory => Directory.GetFiles(directory, "*", SearchOption.AllDirectories)))
            if (!path.EndsWith(".lock", StringComparison.OrdinalIgnoreCase) && !Kept(path) && !snapshot.ContainsKey(path))
                File.Delete(path);
        foreach (var (path, bytes) in snapshot)
            if (!Kept(path)) File.WriteAllBytes(path, bytes);
    }

    private static string TornWrite(string path)
    {
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        File.WriteAllText(temporary, Torn);
        File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
        return temporary;
    }

    private static string Orphan(string path, bool young)
    {
        var temporary = OperationFiles.TemporaryPath(path);
        File.Move(path, temporary);
        File.SetLastWriteTimeUtc(temporary, young ? DateTime.UtcNow.AddMinutes(10) : DateTime.UtcNow.AddSeconds(-30));
        return temporary;
    }
}
