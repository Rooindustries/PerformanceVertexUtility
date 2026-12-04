#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class JournalSaveChecks
{
    public static void Run(Action<bool, string> check)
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
            bool Stops(string journal, string status, Action run)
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
}
#endif
