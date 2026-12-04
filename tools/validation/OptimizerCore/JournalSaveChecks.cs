#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class JournalSaveChecks
{
    static bool Stops(string journal, string status, Action run)
    {
        var denied = new UnauthorizedAccessException("Access to the journal is denied.");
        var armed = true;
        OperationFiles.Writing = (path, bytes) =>
        {
            if (!armed || !string.Equals(path, Path.GetFullPath(journal), StringComparison.OrdinalIgnoreCase)) return;
            if (!Encoding.UTF8.GetString(bytes).Contains("\"" + status + "\"", StringComparison.Ordinal)) return;
            armed = false;
            throw denied;
        };
        try { run(); return false; }
        catch (Exception error) when (ReferenceEquals(error, denied)) { return true; }
        finally { OperationFiles.Writing = null; }
    }

    public static void Run(Action<bool, string> check)
    {
        RunProcessControls(check);
        RunFileCleanup(check);
        RunRestorePoint(check);
    }

    static void RunProcessControls(Action<bool, string> check)
    {
        var parent = Path.Combine(Path.GetTempPath(), "roo-industries-journal-save-" + Guid.NewGuid().ToString("N"));
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        try
        {
            probeJob.ReadLine(60000, "The ready probe");
            probe.PriorityClass = ProcessPriorityClass.Normal;
            var engine = new ProcessControlEngine(_ => false);
            (string Preview, string Hash, string Journal) Review(string name)
            {
                var directory = Path.Combine(parent, name);
                var preview = Path.Combine(directory, "preview.json");
                var desired = new Dictionary<string, JsonElement> { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") };
                OperationFiles.Write(preview, engine.Preview(probe.Id, desired));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            }
            string State(string journal)
            {
                probe.Refresh();
                return OperationFiles.Read<ProcessControlJournal>(journal).Changes.Single().Status + " " + probe.PriorityClass;
            }

            var apply = Review("apply");
            var stopped = Stops(apply.Journal, "applyIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            var state = State(apply.Journal);
            check(stopped && state == "pending Normal",
                "An Apply whose intent can't be saved stops with that error and its record still says the setting was never tried | got: " + state);
            stopped = Stops(apply.Journal, "applyIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            state = State(apply.Journal);
            check(stopped && state == "pending Normal",
                "A resumed Apply whose intent can't be saved stops the same way | got: " + state);
            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var undone = engine.Restore(apply.Journal);
            state = State(apply.Journal);
            check(undone.Status == "restored" && state == "pending BelowNormal",
                "Undo keeps another program's value on a setting the Apply never tried, even when it matches the proposal | got: "
                + undone.Status + " " + state);

            probe.PriorityClass = ProcessPriorityClass.Normal;
            var restore = Review("restore");
            engine.Apply(restore.Preview, restore.Hash, restore.Journal);
            stopped = Stops(restore.Journal, "restoreIntent", () => engine.Restore(restore.Journal));
            state = State(restore.Journal);
            check(stopped && state == "applied BelowNormal",
                "An Undo whose intent can't be saved stops with that error and its record still says the change is applied | got: " + state);
            var restored = engine.Restore(restore.Journal);
            state = State(restore.Journal);
            check(restored.Status == "restored" && state == "restored Normal", "The next Undo puts the original back | got: " + state);
        }
        finally
        {
            OperationFiles.Writing = null;
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
        }
        check(!Directory.Exists(parent), "Journal save validation removes its process and records");
    }

    static void RunFileCleanup(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-files");
        var identityHash = OperationFiles.Hash(Encoding.UTF8.GetBytes("journal save file fixture"));
        var authority = new CleanupAuthority
        {
            AppId = "fixture:journal-save", ProviderIdentityHash = identityHash, Owner = OperationOwner.Current(),
            RegistrationPresent = false, ProviderQueryComplete = true, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        try
        {
            var engine = new FileCleanupEngine(() => authority);
            (string Preview, string Hash, string Journal, string File) Review(string name)
            {
                var source = Path.Combine(root, name, "App files");
                Directory.CreateDirectory(source);
                var file = Path.Combine(source, "settings.txt");
                File.WriteAllText(file, name + " original");
                var preview = Path.Combine(root, name, "review.json");
                OperationFiles.Write(preview, engine.Preview(authority.AppId, identityHash, [source], true));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(root, name, "journal.json"), file);
            }
            string State(string journal, string file) =>
                string.Join(",", OperationFiles.Read<FileCleanupJournal>(journal).Entries.Select(entry => entry.Status)) + " " + (File.Exists(file) ? File.ReadAllText(file) : "gone");

            var apply = Review("apply");
            var stopped = Stops(apply.Journal, "deleteIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            var state = State(apply.Journal, apply.File);
            check(stopped && state == "backedUp,backedUp apply original",
                "A file cleanup whose delete intent can't be saved stops with that error and never records a delete it didn't start | got: " + state);

            var restore = Review("restore");
            engine.Apply(restore.Preview, restore.Hash, restore.Journal);
            stopped = Stops(restore.Journal, "restoreIntent", () => engine.Restore(restore.Journal));
            state = State(restore.Journal, restore.File);
            check(stopped && state == "deleted,deleted gone",
                "A file cleanup Undo whose intent can't be saved stops with that error and its record still says the files are deleted | got: " + state);
            var restored = engine.Restore(restore.Journal);
            state = State(restore.Journal, restore.File);
            check(restored.Status == "restored" && state == "restored,restored restore original", "The next file cleanup Undo puts the files back | got: " + state);
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "Journal save validation removes its cleanup fixtures");
    }

    static void RunRestorePoint(Action<bool, string> check)
    {
        var directory = TestFixtures.InheritingRoot("journal-save-restore-point");
        try
        {
            var id = Guid.NewGuid().ToString("N");
            var preview = Path.Combine(directory, "preview.json");
            var journal = Path.Combine(directory, "journal.json");
            OperationFiles.Write(preview, new RestorePointPreview(OperationOwner.Current(), id, "Roo Industries settings " + id, [], null));
            var stopped = Stops(journal, "creating", () => RestorePoints.Create(preview, OperationFiles.HashFile(preview), journal));
            var saved = OperationFiles.Read<RestorePointJournal>(journal);
            check(stopped && saved is { Phase: "prepared", Sequence: 0, FrequencyRestored: true },
                "A restore point whose creating step can't be saved stops before asking Windows, and its record never claims a creation that would block the next request | got: "
                + saved.Phase + " " + saved.Sequence);
        }
        finally { Directory.Delete(directory, true); }
        check(!Directory.Exists(directory), "Journal save validation removes its restore point records");
    }
}
#endif
