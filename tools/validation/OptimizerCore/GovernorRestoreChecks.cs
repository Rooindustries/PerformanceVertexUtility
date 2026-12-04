using System.Diagnostics;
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

    public static void Run(Action<bool, string> check)
    {
        var label = "roo-industries-governor-restore-" + Guid.NewGuid().ToString("N");
        var parent = Path.Combine(Path.GetTempPath(), label);
        var store = new ProcessPolicyStore(Path.Combine(parent, "process-rules"));
        var deep = new ProcessPolicyStore(Path.Combine(parent, new string('d', 207 - parent.Length - 15), "process-rules"));
        try
        {
            foreach (var way in Ways)
                foreach (var point in Points)
                    foreach (var (passed, message) in Scenario(store, way, point))
                        check(passed, way + ", governor stopped " + point.Name + ": " + message);
            check(Held(store, rule =>
                {
                    var temporary = OperationFiles.TemporaryPath(rule);
                    File.Delete(rule);
                    File.WriteAllText(temporary, Torn);
                    File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddMinutes(10));
                }, out var finishing),
                "While a saved rule is still being written, the governor keeps the controls it owns" + finishing);
            check(Held(deep, rule =>
                {
                    var temporary = OperationFiles.TemporaryPath(rule);
                    File.Move(rule, temporary);
                    File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
                }, out var deepLeft),
                "A saved rule 251 characters long left under its temporary name still owns its controls" + deepLeft);
        }
        finally
        {
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
            using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            foreach (var root in new[] { store.Root, deep.Root })
            {
                var marker = PolicyRootSecurity.MarkerName(root);
                markers?.DeleteValue(marker, false);
                markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
            }
        }
        check(!Directory.Exists(parent), "Governor restore validation removes its processes, rules and records");
    }

    private static List<(bool, string)> Scenario(ProcessPolicyStore store, string way, Point point)
    {
        var results = new List<(bool, string)>();
        var program = Path.GetFileName(Environment.ProcessPath);
        var rule = new SavedProcessRule
        {
            SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
            Name = "Disposable restore rule", Enabled = true, MatchMode = "path", ExecutableHash = null,
            ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
            Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") },
        };
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        ProcessPolicyHost Governor() => new(store, process =>
            !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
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
            probeJob.ReadLine(60000, "The ready probe");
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
                probe.WaitForExit();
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
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            File.Delete(store.StatePath);
            var operations = Path.Combine(store.Root, "operations");
            if (Directory.Exists(operations)) Directory.Delete(operations, true);
            store.Delete(rule.RuleId);
        }
        return results;
    }

    private static bool Held(ProcessPolicyStore store, Action<string> leave, out string got)
    {
        var program = Path.GetFileName(Environment.ProcessPath);
        var rule = new SavedProcessRule
        {
            SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
            Name = "Disposable held rule", Enabled = true, MatchMode = "path", ExecutableHash = null,
            ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
            Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") },
        };
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        ProcessPolicyHost Governor() => new(store, process =>
            !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
        try
        {
            probeJob.ReadLine(60000, "The ready probe");
            probe.PriorityClass = ProcessPriorityClass.Normal;
            store.Save(rule);
            var path = Path.Combine(store.RulesDirectory, rule.RuleId + ".json");
            if (!Governor().Tick().Instances.Any(item => item.Process.ProcessId == probe.Id && item.Status == "active"))
                throw new InvalidOperationException("the rule was not applied");
            leave(path);
            var state = Governor().Tick();
            probe.Refresh();
            var held = probe.PriorityClass == ProcessPriorityClass.BelowNormal
                && state.Instances.Any(item => item.Process.ProcessId == probe.Id && item.Status == "active");
            got = held ? "" : " (got " + probe.PriorityClass + ": " + string.Join(", ", state.Instances.Select(item => item.Status + " " + item.Error)) + ")";
            return held;
        }
        catch (Exception error)
        {
            got = " (the scenario stopped: " + error.GetType().Name + ": " + error.Message + ")";
            return false;
        }
        finally
        {
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            File.Delete(store.StatePath);
            var operations = Path.Combine(store.Root, "operations");
            if (Directory.Exists(operations)) Directory.Delete(operations, true);
            store.Delete(rule.RuleId);
        }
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
