using System.Diagnostics;
using System.Globalization;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static partial class GovernorChecks
{
    private const string StillChanged = "Real snapshot: applying records saved only under a temporary name "
        + "still count as changed, and the readable one is read";
    private const string NotPutBack =
        "1 app still has rule settings that were not put back. Press Pause governor to put them back.";

    public static async Task StrandedRecords(Action<bool, string> check, string root)
    {
        if (!OperatingSystem.IsWindows())
        {
            Console.WriteLine("SKIP Governor records under a temporary name need Windows");
            return;
        }
        var owner = OperationOwner.Current();
        var store = new ProcessPolicyStore(root);
        var start = new ProcessStartInfo("cmd.exe", "/c ping -n 60 127.0.0.1 >nul") { CreateNoWindow = true };
        using var alive = System.Diagnostics.Process.Start(start)!;
        try
        {
            var created = alive.StartTime.ToUniversalTime().ToFileTimeUtc().ToString(CultureInfo.InvariantCulture);
            var running = new RunningProcess(alive.Id, created, @"C:\Windows\System32\cmd.exe");
            var ruleId = Guid.NewGuid().ToString("N");
            var rule = Rule(ruleId, "Real rule", running.ExecutablePath, true, owner);
            OperationFiles.Write(Path.Combine(store.RulesDirectory, ruleId + ".json"), rule);
            var configured = GovernorProbe.Read(root);
            var configuredView = await View(configured);
            const string missing = "The rules folder has no protection record";
            check(configured.Rules.Length == 1 && configured.Worker is { HostRunning: false, Refused: null }
                && configuredView.Single(line => line.StartsWith("Detail: ", StringComparison.Ordinal))
                    .Contains(missing, StringComparison.Ordinal) == false
                && configuredView.Contains("Rule Real rule: Now: Not applied right now "
                    + "because the governor is stopped."),
                "The first recorded rule appears without a missing-record warning");
            OperationFiles.Write(store.SettingsPath, new GovernorSettings(1, true));
            var records = new List<PolicyInstance>();
            var stranded = new[]
            {
                ("memoryPriority", -30, "applying"), ("gpuPriority", 600, "applying"), ("ioPriority", 600, "conflict"),
            };
            foreach (var (field, seconds, status) in stranded)
            {
                var directory = Path.Combine(root, "operations", Guid.NewGuid().ToString("N"));
                var journal = Path.Combine(directory, "journal.json");
                records.Add(new()
                {
                    RuleId = ruleId, RuleHash = "hash", Process = running, ReviewHash = "review", Field = field,
                    PreviewPath = Path.Combine(directory, "preview.json"), JournalPath = journal, Status = status,
                });
                OperationFiles.Write(journal, Journal(running, owner, (field, Value(2))));
                var temporary = OperationFiles.TemporaryPath(journal);
                File.Move(journal, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
                if (status != "conflict") continue;
                records[^1].ErrorKind = "error";
                try { OperationFiles.Read<ProcessControlJournal>(journal); }
                catch (OperationStillFinishingException error) { records[^1].Error = error.Message; }
            }
            OperationFiles.Write(store.StatePath, Host("stopped", [records[0]], owner: owner));
            var locked = records[0].JournalPath;
            using (File.Open(OperationFiles.Temporaries(locked).Single(), FileMode.Open, FileAccess.Read, FileShare.None))
            {
                var busy = GovernorProbe.Read(root);
                var (_, panel) = await Show(busy);
                check(!busy.Unapplied!.Contains(locked) && GovernorDisplay.Holding(busy).Length == 1 &&
                    panel.GovernorState == "pausing" && panel.CanPauseGovernor && panel.GovernorDetail == NotPutBack,
                    "A locked applying record keeps the affected app visible and offers Pause to put its settings back");
            }
            OperationFiles.Write(store.StatePath, Host("stopped", records.ToArray(), owner: owner));
            var snapshot = GovernorProbe.Read(root);
            var (view, _) = await Show(snapshot);
            var failures = new List<string>();
            void Soft(bool passed, string message)
            {
                Console.WriteLine((passed ? "PASS " : "FAIL ") + message);
                if (!passed) failures.Add(message);
            }
            Soft(snapshot.Unapplied!.Count == 0 && snapshot.Journals.ContainsKey(records[0].JournalPath)
                && GovernorDisplay.Holding(snapshot).Length == 3, StillChanged);
            const string shown = "Real snapshot paused with records under a temporary name says they were not put back,"
                + " and one Restore could not read yet says it is still finishing";
            var app = "cmd.exe (" + alive.Id + ") · ";
            var rows = "Rule Real rule: Now: " + GovernorDisplay.PausedRule
                + " | " + app + "Disk priority could not be put back · " + OperationFiles.Finishing
                + " | " + app + "GPU priority still set by this rule"
                + " | " + app + "Memory priority still set by this rule";
            Expect(Soft, view, shown, "State: pausing", "Detail: " + NotPutBack, rows);
            check(failures.Count == 0, "Every record left under a temporary name shows on the page" + string.Concat(failures.Select(item => "\n    " + item)));
        }
        finally
        {
            try { if (!alive.HasExited) alive.Kill(entireProcessTree: true); } catch (Exception) { }
        }
    }
}
