using System.Diagnostics;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class GovernorRestoreChecks
{
    private sealed record Point(string Name, string? Saved, string? Temporary, bool Written,
        bool Young = false, bool Earlier = false, bool Foreign = false, bool Published = false);

    private const string Torn = "{\"schemaVersion\":";
    private const string Recovery = "Restart recovery";
    private const string Closed = "App closed";
    private const string Expired =
        "When the app closes, the governor keeps a record it saved as expired and drops only one it never saved";
    private const string Resumed =
        "Restart recovery resumes the governor's own record, which keeps the original value it changed";
    private const string Waiting =
        "Restore that cannot read the record yet leaves the setting changed, says so and keeps Restore available";
    private const string Undone =
        "Restore puts back exactly what was changed, keeps another program's later value and reports restored";
    private const string Gone =
        "A process found ended in a check is finished in that check: a record never saved is dropped, any other expires";

    private static readonly string[] Ways = ["Restore", "Rule removal", Recovery, Closed];

    private static readonly Point[] Points =
    [
        new("before its record exists", null, null, false),
        new("with its first record torn", null, "torn", false),
        new("with its first record left under a temporary name", null, "pending", false),
        new("with its intent left under a temporary name", "pending", "intent", false),
        new("after it wrote the control", "intent", null, true),
        new("after it wrote the control, its record left under a temporary name", null, "applied", true),
        new("after it wrote the control, its record left under an earlier version's temporary name", null, "applied",
            true, Earlier: true),
        new("after it wrote the control, its record still being written", null, "applied", true, Young: true),
        new("after it wrote the control, its record left under a temporary name, then another program changed it",
            null, "applied", true, Foreign: true),
        new("while it saved the written control", "intent", "change", true),
        new("during its final save", "change", "applied", true),
        new("after its final save", "applied", null, true),
#if GOVERNOR_TEST_HOOKS
        new("after it wrote the control, its record published by another reader while the governor looks for it", null,
            "applied", true, Published: true),
#endif
    ];

#if GOVERNOR_TEST_HOOKS
    private sealed record Held(string Name, string Status, string? ErrorKind = null, bool Recorded = true, bool Young = false);

    private static readonly Held[] Open =
    [
        new("applying, before its record exists", "applying", Recorded: false),
        new("applying, after its final save", "applying"),
        new("applying, its record still being written", "applying", Young: true),
        new("active", "active"),
        new("in conflict", "conflict", "error"),
        new("in conflict after the app kept changing it", "conflict", "keepsChanging"),
    ];
#endif

    public static void Run(Action<bool, string> check)
    {
        var label = "roo-industries-governor-restore-" + Guid.NewGuid().ToString("N");
        var parent = Path.Combine(Path.GetTempPath(), label);
        var store = new ProcessPolicyStore(Path.Combine(parent, "process-rules"));
        Exception? probeFailure = null;
        try
        {
            foreach (var way in Ways)
                foreach (var point in Points)
                    foreach (var (passed, message) in Scenario(store, way, point))
                        check(passed, way + ", governor stopped " + point.Name + ": " + message);
#if GOVERNOR_TEST_HOOKS
            foreach (var listed in new[] { true, false })
                foreach (var held in Open)
                    Closing(check, store, held, listed);
            foreach (var way in new[] { "Stopping the governor", "Rule removal" })
                Closing(check, store, Open.Single(held => held.Young), true, way);
            Watched(check, store);
            foreach (var removal in new[] { false, true })
                foreach (var reused in new[] { false, true })
                    Exiting(check, store, removal, reused);
            Exiting(check, store, false, true, opened: true);
            foreach (var recheck in new[] { false, true })
                Checking(check, store, recheck);
            Siblings(check, store);
            Stopping(check, parent);
            foreach (var live in new[] { false, true })
                foreach (var missing in new[] { false, true })
                    Unreadable(check, store, missing, live);
            foreach (var reconcile in new[] { false, true })
                Applying(check, store, reconcile);
            foreach (var closed in new[] { true, false })
                Reused(check, store, closed);
            foreach (var applying in new[] { true, false })
                Previewed(check, store, applying);
#endif
        }
        catch (Exception error)
        {
            probeFailure = error;
            throw;
        }
        finally
        {
            try
            {
                if (Directory.Exists(parent)) Directory.Delete(parent, true);
                using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
                var marker = PolicyRootSecurity.MarkerName(store.Root);
                markers?.DeleteValue(marker, false);
                markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
            }
            catch (Exception error) when (probeFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", probeFailure, error);
            }
        }
        check(!Directory.Exists(parent), "Governor restore validation removes its processes, rules and records");
    }

    private static List<(bool, string)> Scenario(ProcessPolicyStore store, string way, Point point)
    {
        var results = new List<(bool, string)>();
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        ProcessPolicyHost Governor() => Host(store);
        PolicyHostState Restore() => Governor().Run(CancellationToken.None, TimeSpan.Zero);
        ProcessPriorityClass Priority()
        {
            probe.Refresh();
            return probe.PriorityClass;
        }
        PolicyInstance[] Mine(PolicyHostState state)
            => state.Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
        string Shown(PolicyInstance item) => item.Status + " " + item.ErrorKind + " " + item.Error;
        string Got(PolicyHostState state)
            => " (got " + Priority() + ": " + string.Join(", ", Mine(state).Select(Shown)) + ")";
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var state = Governor().Tick();
            var instance = Mine(state).Single();
            var journal = instance.JournalPath;
            if (instance.Status != "active" || Priority() != ProcessPriorityClass.BelowNormal)
                throw new InvalidOperationException("the rule was not applied" + Got(state));
            var applied = OperationFiles.Read<ProcessControlJournal>(journal);
            instance.Status = "applying";
            OperationFiles.Write(store.StatePath, state);
            File.Delete(journal);
            if (point.Saved is { } saved) OperationFiles.Write(journal, Stage(applied, saved));
            var temporary = point.Earlier
                ? journal + "." + Guid.NewGuid().ToString("N") + ".tmp"
                : OperationFiles.TemporaryPath(journal);
            if (point.Temporary is { } stage)
            {
                File.WriteAllBytes(temporary, stage == "torn" ? Encoding.UTF8.GetBytes(Torn)
                    : JsonSerializer.SerializeToUtf8Bytes(Stage(applied, stage), OperationFiles.Json));
                var written = point.Young ? DateTime.UtcNow.AddMinutes(10) : DateTime.UtcNow.AddSeconds(-30);
                File.SetLastWriteTimeUtc(temporary, written);
            }
            probe.PriorityClass = point.Foreign ? ProcessPriorityClass.Idle
                : point.Written ? ProcessPriorityClass.BelowNormal : ProcessPriorityClass.Normal;
            var recorded = point.Saved is not null || point.Temporary is not (null or "torn");
#if GOVERNOR_TEST_HOOKS
            if (point.Published)
                OperationFiles.Listing = full =>
                {
                    if (!string.Equals(full, journal, StringComparison.OrdinalIgnoreCase) || !File.Exists(temporary)) return;
                    File.Move(temporary, journal);
                };
#endif
            if (way == Closed)
            {
                probe.Kill();
                if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
                var closed = Mine(Governor().Tick());
                var stays = OperationFiles.WriteStarted<ProcessControlJournal>(journal);
                var kept = recorded ? closed.Length == 1 && closed[0].Status == "expired" && stays : closed.Length == 0;
                results.Add((kept, Expired + (kept ? "" : " (got " + string.Join(", ", closed.Select(Shown)) + ")")));
                return results;
            }
            if (way == Recovery)
            {
                var recovered = Governor().Tick();
                var held = Mine(recovered).Where(item => item.Status is not ("restored" or "expired")).ToArray();
                var resumed = held.Length == 1 && Priority() == ProcessPriorityClass.BelowNormal
                    && (!recorded || held[0].JournalPath == journal)
                    && (point.Young || held[0].Status == "active" && held[0].Error is null
                        && Saved(held[0].JournalPath)?.Changes.Single().Original.GetString() == "Normal");
                results.Add((resumed, Resumed + (resumed ? "" : Got(recovered))));
            }
            if (way == "Rule removal") store.Delete(rule.RuleId);
            var result = way == "Rule removal" ? Governor().Tick() : Restore();
            if (point.Young)
            {
                var open = Mine(result).Any(item => item.JournalPath == journal && item.Status == "conflict"
                    && item.Error == OperationFiles.Finishing);
                var waiting = open && Priority() == ProcessPriorityClass.BelowNormal;
                results.Add((waiting, Waiting + (waiting ? "" : Got(result))));
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
                result = Restore();
            }
            var left = point.Foreign && way != Recovery;
            var mine = Mine(result);
            var undone = Priority() == (left ? ProcessPriorityClass.Idle : ProcessPriorityClass.Normal)
                && mine.Length > 0 && mine.All(item => item.Status == "restored")
                && mine.Any(item => item.ErrorKind == "leftAsSet") == left
                && (!recorded || Saved(journal)?.Status == "restored");
            results.Add((undone, Undone + (undone ? "" : Got(result))));
        }
        catch (Exception error)
        {
            results.Add((false, "the scenario stopped: " + error.GetType().Name + ": " + error.Message));
        }
        finally
        {
#if GOVERNOR_TEST_HOOKS
            OperationFiles.Listing = null;
#endif
            try { Clean(store, probe, rule); }
            catch (Exception error) { results.Add((false, "the scenario's cleanup failed: " + error.GetType().Name + ": " + error.Message)); }
        }
        return results;
    }

#if GOVERNOR_TEST_HOOKS
    private static void Closing(Action<bool, string> check, ProcessPolicyStore store, Held held, bool listed, string? way = null)
    {
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = (way is null ? Closed : way + " on a fresh worker, the app closed") + (listed ? ", still listed" : ", already gone")
            + (way is null ? "" : ", its PID given to a process the governor cannot open") + ", its record " + held.Name + ": " + Gone;
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var state = Host(store).Tick();
            var instance = state.Instances.Single(item => item.Process.ProcessId == probe.Id);
            if (instance.Status != "active") throw new InvalidOperationException("the rule was not applied");
            instance.Status = held.Status;
            instance.ErrorKind = held.ErrorKind;
            if (held.Young)
            {
                var temporary = OperationFiles.TemporaryPath(instance.JournalPath);
                var applied = Stage(OperationFiles.Read<ProcessControlJournal>(instance.JournalPath), "applied");
                File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(applied, OperationFiles.Json));
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddMinutes(10));
            }
            if (!held.Recorded || held.Young) File.Delete(instance.JournalPath);
            OperationFiles.Write(store.StatePath, state);
            var entry = ProcessSnapshot.Take()[probe.Id];
            probe.Kill();
            if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
            ProcessSnapshot.Taken = found =>
            {
                if (listed) found[entry.ProcessId] = entry;
                else found.Remove(entry.ProcessId);
            };
            if (way is not null) ProcessPolicyStore.ReusedPid = probe.Id;
            if (way == "Rule removal") store.Delete(rule.RuleId);
            var host = Host(store);
            var left = (way == "Stopping the governor" ? host.Stop() : host.Tick()).Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var finished = held.Recorded ? left.Length == 1 && left[0].Status == "expired" : left.Length == 0;
            check(finished, name + (finished ? "" : " (got " + string.Join(", ", left.Select(item => item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Watched(Action<bool, string> check, ProcessPolicyStore store)
    {
        var rule = Rule();
        rule.Controls["memoryPriority"] = JsonSerializer.SerializeToElement(3);
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "A watched process found ended expires every record it has, the one the app kept changing too";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var host = Host(store);
            var mine = host.Tick().Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            if (mine.Length != 2 || mine.Any(item => item.Status != "active")) throw new InvalidOperationException("the rule was not applied");
            mine[1].Status = "conflict";
            mine[1].ErrorKind = "keepsChanging";
            var entry = ProcessSnapshot.Take()[probe.Id];
            Thread.Sleep(2500);
            probe.Kill();
            if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
            ProcessSnapshot.Taken = found => found[entry.ProcessId] = entry;
            var left = host.Tick().Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var ended = left.Length == 2 && left.All(item => item.Status == "expired");
            check(ended, name + (ended ? "" : " (got " + string.Join(", ", left.Select(item => item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessSnapshot.Taken = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Exiting(Action<bool, string> check, ProcessPolicyStore store, bool removal, bool reused, bool opened = false)
    {
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = (removal ? "Rule removal" : "Stopping the governor")
            + (opened ? ", the process exits right after its restore opens it" : ", the process exits while its restore reads it")
            + (reused ? " and its PID goes to a process the governor cannot open" : "") + ": the record expires, not a conflict";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var host = Host(store);
            if (host.Tick().Instances.Single(item => item.Process.ProcessId == probe.Id).Status != "active") throw new InvalidOperationException("the rule was not applied");
            ProcessControlEngine.Reached = stage =>
            {
                if (stage != (opened ? "opened" : "restoring")) return;
                probe.Kill();
                if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
                if (reused) ProcessPolicyStore.ReusedPid = probe.Id;
            };
            if (removal) store.Delete(rule.RuleId);
            var state = removal ? host.Tick() : host.Stop();
            var left = state.Instances.Single(item => item.Process.ProcessId == probe.Id);
            var expired = left.Status == "expired" && state.Status != "stoppedWithConflicts";
            check(expired, name + (expired ? "" : " (got " + state.Status + ": " + left.Status + " " + left.ErrorKind + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessControlEngine.Reached = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Checking(Action<bool, string> check, ProcessPolicyStore store, bool recheck)
    {
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = (recheck ? "A fresh worker checks a record whose restore stopped after its intent, and the app closes during the check"
            : "The app closes while the governor applies its rule") + ", with the snapshot failing and its PID given to a process the governor cannot open: the record expires, not a conflict";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            if (recheck)
            {
                var instance = Host(store).Tick().Instances.Single(item => item.Process.ProcessId == probe.Id);
                if (instance.Status != "active") throw new InvalidOperationException("the rule was not applied");
                var journal = OperationFiles.Read<ProcessControlJournal>(instance.JournalPath);
                journal.Changes.Single().Status = "restoreIntent";
                OperationFiles.Write(instance.JournalPath, journal);
            }
            ProcessControlEngine.Reached = stage =>
            {
                if (stage != (recheck ? "rechecked" : "applying")) return;
                probe.Kill();
                if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
                ProcessPolicyStore.ReusedPid = probe.Id;
                ProcessSnapshot.Taken = _ => throw new InvalidOperationException("The process list could not be read.");
            };
            var left = Host(store).Tick().Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var expired = left.Length == 1 && left[0].Status == "expired";
            check(expired, name + (expired ? "" : " (got " + string.Join(", ", left.Select(item => item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessControlEngine.Reached = null;
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Siblings(Action<bool, string> check, ProcessPolicyStore store)
    {
        var rule = Rule();
        rule.Controls["memoryPriority"] = JsonSerializer.SerializeToElement(3);
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "Stopping the governor on a fresh worker, one of the app's two records saved expired, the app closed, the snapshot failing"
            + " and its PID given to a process the governor cannot open: both records expire";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var mine = Host(store).Tick().Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            if (mine.Length != 2 || mine.Any(item => item.Status != "active")) throw new InvalidOperationException("the rule was not applied");
            var journal = OperationFiles.Read<ProcessControlJournal>(mine[0].JournalPath);
            journal.Status = "expired";
            OperationFiles.Write(mine[0].JournalPath, journal);
            probe.Kill();
            if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
            ProcessPolicyStore.ReusedPid = probe.Id;
            var host = Host(store);
            ProcessSnapshot.Taken = _ => throw new InvalidOperationException("The process list could not be read.");
            var state = host.Stop();
            var left = state.Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var expired = left.Length == 2 && left.All(item => item.Status == "expired") && state.Status == "stopped";
            check(expired, name + (expired ? "" : " (got " + state.Status + ": " + string.Join(", ", left.Select(item => item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Applying(Action<bool, string> check, ProcessPolicyStore store, bool reconcile)
    {
        var rule = Rule();
        rule.Controls["memoryPriority"] = JsonSerializer.SerializeToElement(3);
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "The app closes while the governor " + (reconcile ? "restores the first of its rule's two controls after another program changed it during the apply, with the snapshot failing" : "applies the first of its rule's two controls")
            + ": the record expires, with no issue and no record for the other control, and stopping reports stopped";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            ProcessControlEngine.Reached = stage =>
            {
                if (probe.HasExited) return;
                if (reconcile && stage == "applying") probe.PriorityClass = ProcessPriorityClass.AboveNormal;
                else if (stage == (reconcile ? "opened" : "applying"))
                {
                    probe.Kill();
                    if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
                    if (reconcile) ProcessSnapshot.Taken = _ => throw new InvalidOperationException("The process list could not be read.");
                }
            };
            var host = Host(store);
            var state = host.Tick();
            ProcessControlEngine.Reached = null;
            ProcessSnapshot.Taken = null;
            var left = state.Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var issues = state.Issues.Where(issue => issue.RuleId == rule.RuleId).ToArray();
            var journals = Directory.GetFiles(Path.Combine(store.Root, "operations"), "journal.json", SearchOption.AllDirectories).Length;
            var stopped = host.Stop().Status;
            var settled = left.Length == 1 && left[0].Status == "expired" && issues.Length == 0 && journals == 1 && stopped == "stopped";
            check(settled, name + (settled ? "" : " (got " + stopped + ", " + journals + " records, " + issues.Length + " issues: "
                + string.Join(", ", left.Select(item => item.Field + " " + item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessControlEngine.Reached = null;
                ProcessSnapshot.Taken = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Reused(Action<bool, string> check, ProcessPolicyStore store, bool closed)
    {
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "The governor previews the app's rule and its PID reads as another process, "
            + (closed ? "the snapshot listing that PID with another start time: nothing is applied, with no issue, and stopping reports stopped"
                : "the snapshot still listing the app: nothing is applied and the rule shows an error");
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var entry = ProcessSnapshot.Take()[probe.Id];
            var taken = 0;
            ProcessSnapshot.Taken = found =>
            {
                if (closed && taken++ > 0) found[entry.ProcessId] = entry with { CreationTimeFileTimeUtc = "1" };
            };
            ProcessPolicyStore.ReusedPid = probe.Id;
            var host = Host(store);
            var state = host.Tick();
            var left = state.Instances.Count(item => item.Process.ProcessId == probe.Id);
            var issues = state.Issues.Count(issue => issue.RuleId == rule.RuleId);
            var stopped = host.Stop().Status;
            var settled = left == 0 && issues == (closed ? 0 : 1) && stopped == "stopped";
            check(settled, name + (settled ? "" : " (got " + stopped + ", " + left + " records, " + issues + " issues)"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Previewed(Action<bool, string> check, ProcessPolicyStore store, bool applying)
    {
        var rule = Rule();
        rule.Controls["memoryPriority"] = JsonSerializer.SerializeToElement(3);
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "The app closes after the governor previews "
            + (applying ? "both of its rule's controls and its PID goes to a process the governor cannot open before the first is applied"
                : "the first of its rule's two controls and its PID reads as another process for the second")
            + ", the snapshot listing that PID with another start time: nothing is applied, with no issue and no record left, and stopping reports stopped";
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var entry = ProcessSnapshot.Take()[probe.Id];
            var previews = 0;
            ProcessControlEngine.Reached = stage =>
            {
                if (stage != (applying ? "opening" : "previewing") || (!applying && ++previews < 2)) return;
                ProcessPolicyStore.ReusedPid = probe.Id;
                ProcessSnapshot.Taken = found => found[entry.ProcessId] = entry with { CreationTimeFileTimeUtc = "1" };
                if (applying) throw new RooIndustries.Optimization.CpuSets.NativeFailure("OpenProcess", 5, 0);
            };
            var host = Host(store);
            var state = host.Tick();
            ProcessControlEngine.Reached = null;
            var left = state.Instances.Count(item => item.Process.ProcessId == probe.Id);
            var issues = state.Issues.Count(issue => issue.RuleId == rule.RuleId);
            var operations = Path.Combine(store.Root, "operations");
            var journals = Directory.Exists(operations) ? Directory.GetFiles(operations, "journal.json", SearchOption.AllDirectories).Length : 0;
            var untouched = probe.PriorityClass == ProcessPriorityClass.Normal;
            var stopped = host.Stop().Status;
            var settled = left == 0 && issues == 0 && journals == 0 && untouched && stopped == "stopped";
            check(settled, name + (settled ? "" : " (got " + stopped + ", " + left + " open, " + journals + " records, " + issues + " issues, priority " + probe.PriorityClass + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                ProcessControlEngine.Reached = null;
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Unreadable(Action<bool, string> check, ProcessPolicyStore store, bool missing, bool live)
    {
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        var name = "Stopping the governor on a fresh worker, the app's record " + (missing ? "missing" : "held unreadable")
            + (live ? ", the app still running and the snapshot listing its PID with the same start time: the record stays in conflict, never expired"
                : ", the app closed and the snapshot listing its PID with another start time, a process the governor cannot open: the record expires, not a conflict");
        FileStream? hold = null;
        Exception? scenarioFailure = null;
        try
        {
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var instance = Host(store).Tick().Instances.Single(item => item.Process.ProcessId == probe.Id);
            if (instance.Status != "active") throw new InvalidOperationException("the rule was not applied");
            var entry = ProcessSnapshot.Take()[probe.Id];
            if (!live)
            {
                probe.Kill();
                if (!probe.WaitForExit(10000)) probeJob.Stop("The governor probe did not exit 10 s after it was ended");
                ProcessPolicyStore.ReusedPid = probe.Id;
                entry = entry with { CreationTimeFileTimeUtc = "1" };
            }
            ProcessSnapshot.Taken = found => found[entry.ProcessId] = entry;
            if (missing) File.Delete(instance.JournalPath);
            else hold = new FileStream(instance.JournalPath, FileMode.Open, FileAccess.Read, FileShare.None);
            var state = Host(store).Stop();
            var left = state.Instances.Where(item => item.Process.ProcessId == probe.Id).ToArray();
            var settled = left.Length == 1 && left[0].Status == (live ? "conflict" : "expired")
                && state.Status == (live ? "stoppedWithConflicts" : "stopped");
            check(settled, name + (settled ? "" : " (got " + state.Status + ": " + string.Join(", ", left.Select(item => item.Status + " " + item.ErrorKind)) + ")"));
        }
        catch (Exception error)
        {
            scenarioFailure = error;
            check(false, name + " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")");
        }
        finally
        {
            try
            {
                hold?.Dispose();
                ProcessSnapshot.Taken = null;
                ProcessPolicyStore.ReusedPid = null;
                Clean(store, probe, rule);
            }
            catch (Exception error) when (scenarioFailure is not null)
            {
                throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", scenarioFailure, error);
            }
        }
    }

    private static void Stopping(Action<bool, string> check, string parent)
    {
        const string Ignored = "Ignored a stop request that does not name this governor";
        var fixture = @"Software\RooIndustriesStopFixture-" + Guid.NewGuid().ToString("N");
        var store = new ProcessPolicyStore(Path.Combine(parent, "stop-rules"));
        var log = Path.Combine(store.Root, "logs", "governor.log");
        var owner = OperationOwner.Current();
        RunningProcess self;
        using (var target = new ProcessTarget(Environment.ProcessId)) self = target.Identity();
        string Request(OperationOwner who, RunningProcess host) => JsonSerializer.Serialize(new PolicyStopRequest(who, host), OperationFiles.Json);
        (string Name, object Value, RegistryValueKind Kind)[] foreign =
        [
            ("left by an interrupted setup for an earlier governor", Request(owner, new RunningProcess(4, "1", @"C:\Windows\System32\earlier.exe")), RegistryValueKind.String),
            ("from another Windows account", Request(owner with { UserSid = "S-1-5-21-1-2-3-1001" }, self), RegistryValueKind.String),
            ("that is not a stop request", "not a stop request", RegistryValueKind.String),
            ("that is a number", 1, RegistryValueKind.DWord),
        ];
        var rule = Rule();
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        bool Applied()
        {
            probe.Refresh();
            return probe.PriorityClass == ProcessPriorityClass.BelowNormal;
        }
        int Lines() => File.Exists(log) ? File.ReadLines(log).Count(line => line.Contains(Ignored)) : 0;
        var loose = false;
        PolicyHostState Running(Action<Task<PolicyHostState>> during)
        {
            using var cancel = new CancellationTokenSource();
            var run = Task.Run(() => Host(store).Run(cancel.Token, TimeSpan.FromMinutes(2)));
            Exception? failed = null;
            try
            {
                for (var waited = 0; !Applied() && !run.IsCompleted && waited < 60000; waited += 100) Thread.Sleep(100);
                if (!Applied()) throw new InvalidOperationException("the rule was not applied");
                during(run);
            }
            catch (Exception error)
            {
                failed = error;
                throw;
            }
            finally
            {
                cancel.Cancel();
                loose = Task.WaitAny([run], 60000) < 0;
                if (loose) throw new TimeoutException("the governor did not end" + (failed is null ? "" : " after " + failed.GetType().Name), failed);
            }
            return run.Result;
        }
        var previous = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT");
        using var owned = OwnedRegistryKey.Create(Registry.LocalMachine, fixture);
        Exception? stoppingFailure2 = null;
        try
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", fixture);
            H.Ready(probeJob);
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            using var stop = Registry.LocalMachine.CreateSubKey(PolicyRootSecurity.StopKey);
            foreach (var (name, value, kind) in foreign)
            {
                var message = "A machine stop value " + name + " is ignored: the governor keeps running and its change, and logs it once";
                Exception? stopValueFailure = null;
                try
                {
                    var before = Lines();
                    var kept = false;
                    Running(run =>
                    {
                        stop.SetValue(owner.UserSid, value, kind);
                        Thread.Sleep(3000);
                        kept = !run.IsCompleted && Applied();
                    });
                    var logged = Lines() - before;
                    check(kept && logged == 1, message + (kept && logged == 1 ? "" : " (kept running " + kept + ", logged " + logged + ")"));
                }
                catch (Exception error)
                {
                    stopValueFailure = error;
                    if (loose) throw;
                    check(false, message + " (the scenario stopped: " + error.GetType().Name + ")");
                }
                finally
                {
                    try
                    {
                        stop.DeleteValue(owner.UserSid, false);
                    }
                    catch (Exception error) when (stopValueFailure is not null)
                    {
                        throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", stopValueFailure, error);
                    }
                }
            }
            const string Own = "A machine stop value naming this governor stops it and restores its change";
            Exception? ownStopFailure = null;
            try
            {
                var before = Lines();
                var ended = false;
                var state = Running(run =>
                {
                    stop.SetValue(owner.UserSid, Request(owner, self));
                    ended = run.Wait(30000);
                });
                probe.Refresh();
                var restored = probe.PriorityClass == ProcessPriorityClass.Normal && state.Status == "stopped" && Lines() == before;
                check(ended && restored, Own + (ended && restored ? "" : " (ended " + ended + ", " + probe.PriorityClass + ", " + state.Status + ")"));
            }
            catch (Exception error)
            {
                ownStopFailure = error;
                if (loose) throw;
                check(false, Own + " (the scenario stopped: " + error.GetType().Name + ")");
            }
            finally
            {
                try
                {
                    stop.DeleteValue(owner.UserSid, false);
                }
                catch (Exception error) when (ownStopFailure is not null)
                {
                    throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", ownStopFailure, error);
                }
            }
            const string Standard = "A standard token can neither set nor delete a machine stop value";
            Exception? standardFailure = null;
            try
            {
                var request = Request(owner, self);
                stop.SetValue(owner.UserSid, request);
                PerRunAdmin.Sweep();
                Exception? stoppingFailure = null;
                try
                {
                    using var admin = PerRunAdmin.Create();
                    using var user = PublicationAccessChecks.Logon(admin.Name, admin.Password);
                    PublicationAppLaunch.RequireLimited(user, "per-run admin");
                    string Attempt(Action<RegistryKey> change) => WindowsIdentity.RunImpersonated(user, () =>
                    {
                        try
                        {
                            using var machine = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
                            using var key = machine.OpenSubKey(PolicyRootSecurity.StopKey, true);
                            change(key!);
                            return "changed";
                        }
                        catch (Exception error) { return error.GetType().Name; }
                    });
                    var set = Attempt(key => key.SetValue("S-1-5-21-1-2-3-1001", request));
                    var deleted = Attempt(key => key.DeleteValue(owner.UserSid));
                    var kept = stop.GetValue(owner.UserSid) as string == request && !stop.GetValueNames().Contains("S-1-5-21-1-2-3-1001");
                    check(set != "changed" && deleted != "changed" && kept, Standard + ": " + set + "; " + deleted);
                }
                catch (Exception caught)
                {
                    stoppingFailure = caught;
                    throw;
                }
                finally
                {
                    try
                    {
                        PerRunAdmin.Sweep();
                    }
                    catch (Exception caught) when (stoppingFailure is not null)
                    {
                        throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", stoppingFailure, caught);
                    }
                }
            }
            catch (Exception error)
            {
                standardFailure = error;
                check(false, Standard + " (the scenario stopped: " + PerRunAdmin.Describe(error) + ")");
            }
            finally
            {
                try
                {
                    stop.DeleteValue(owner.UserSid, false);
                }
                catch (Exception error) when (standardFailure is not null)
                {
                    throw new AggregateException("The governor restore checks failed and their cleanup was not complete.", standardFailure, error);
                }
            }
        }
        catch (Exception error)
        {
            stoppingFailure2 = error;
            throw;
        }
        finally
        {
            var cleanupFailures = new List<Exception>();
            try { Clean(store, probe, rule); }
            catch (Exception error) { cleanupFailures.Add(error); }
            try { Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", previous); }
            catch (Exception error) { cleanupFailures.Add(error); }
            if (cleanupFailures.Count != 0) throw new AggregateException("The governor restore checks" + (stoppingFailure2 is null ? " cleanup was not complete." : " failed and their cleanup was not complete."), stoppingFailure2 is null ? cleanupFailures : cleanupFailures.Prepend(stoppingFailure2));
        }
    }
#endif

    private static SavedProcessRule Rule() => new()
    {
        SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
        Name = "Disposable restore rule", Enabled = true, MatchMode = "path", ExecutableHash = null,
        ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
        Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") },
    };

    private static ProcessPolicyHost Host(ProcessPolicyStore store) => new(store, process =>
        !string.Equals(Path.GetFileName(process.ExecutablePath), Path.GetFileName(Environment.ProcessPath), StringComparison.OrdinalIgnoreCase));

    private static void Clean(ProcessPolicyStore store, Process probe, SavedProcessRule rule)
    {
        if (!probe.HasExited) probe.Kill();
        var exited = probe.WaitForExit(10000);
        File.Delete(store.StatePath);
        var operations = Path.Combine(store.Root, "operations");
        if (Directory.Exists(operations)) Directory.Delete(operations, true);
        store.Delete(rule.RuleId);
        if (!exited) throw new TimeoutException("The governor probe " + probe.Id + " was still running 10 s after it was ended");
    }

    private static ProcessControlJournal Stage(ProcessControlJournal applied, string stage)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(applied, OperationFiles.Json);
        var journal = OperationFiles.Deserialize<ProcessControlJournal>(bytes);
        var change = journal.Changes.Single();
        journal.Status = stage == "applied" ? "applied" : "applying";
        change.Status = stage switch { "pending" => "pending", "intent" => "applyIntent", _ => "applied" };
        if (stage is "pending" or "intent")
        {
            change.Observed = null;
            change.AppliedAtUtc = null;
        }
        return journal;
    }

    private static ProcessControlJournal? Saved(string journal)
    {
        try { return OperationFiles.Read<ProcessControlJournal>(journal); }
        catch (Exception error) when (error is IOException or InvalidDataException or JsonException) { return null; }
    }
}
