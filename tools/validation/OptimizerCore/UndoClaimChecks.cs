#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using RooIndustries.Optimizer;

static class UndoClaimChecks
{
    private const string Gate = "ROO_INDUSTRIES_TEST_RESTORE_INTENT_GATE";
    private const string Feature = "Background priorities";

    private sealed class Steps(int open, int deadline, string gate) : TimeProvider
    {
        private int _reads;
        public override long TimestampFrequency => 1000;

        public override long GetTimestamp()
        {
            _reads++;
            if (_reads == open) File.WriteAllText(gate, "open");
            return _reads >= deadline ? 60000 : 0;
        }
    }

    private sealed record Fixture(string Data, string Journal, string Backup, string BackupId)
    {
        public string Settings => Path.Combine(Data, "settings");
        public string Apply => Path.Combine(Settings, "process-profile-apply.json");
        public string Pointer => Path.Combine(Settings, "process-profile-recovery.json");
        public string Generation => Path.GetFileName(Path.GetDirectoryName(Backup)!);

        public void InFlight() => OperationFiles.Write(Apply,
            new Dictionary<string, string> { ["path"] = Backup, ["generation"] = Generation });

        public void Publish() =>
            OperationFiles.Write(Pointer, new Dictionary<string, string> { ["path"] = Backup, ["id"] = BackupId });

        public void HandOff()
        {
            Publish();
            File.Delete(Apply);
        }
    }

    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-undo-claims-" + Guid.NewGuid().ToString("N"));
        var ping = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 400 127.0.0.1")
        {
            UseShellExecute = false, CreateNoWindow = true,
        };
        using var probe = Process.Start(ping) ?? throw new InvalidOperationException("The fixture did not start.");
        try
        {
            var engine = new ProcessControlEngine(identity => identity.ProcessId != probe.Id);
            Handoff(check, engine, root, probe, "BelowNormal");
            Handoff(check, engine, root, probe, "Normal");
            foreach (var inFlight in new[] { true, false })
                foreach (var outcome in new[] { "pending", "applyIntent", "applied" })
                    Attempted(check, engine, root, probe, inFlight, outcome);
            for (var deadline = 2; deadline <= 7; deadline++)
                foreach (var open in new[] { 1, 2, 3, 4, 5, 6, 7, int.MaxValue })
                    Deadline(check, engine, root, probe, open, deadline);
        }
        finally
        {
            GovernorClaims.Reading = null;
            ProcessControlEngine.GateTime = TimeProvider.System;
            Environment.SetEnvironmentVariable(Gate, null);
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Undo claim validation removes its process and records");
    }

    private static void Handoff(Action<bool, string> check, ProcessControlEngine engine, string root, Process probe,
        string lowered)
    {
        var setBack = lowered == "Normal";
        var path = setBack ? "Undo finds the value already back, " : "Undo finds the value lowered, ";
        int Case(int point, string order)
        {
            var fixture = Prepare(engine, root, probe, lowered, "applyIntent");
            fixture.InFlight();
            if (point < 0) fixture.HandOff();
            var reads = new List<string>();
            GovernorClaims.Reading = read =>
            {
                if (reads.Count == point) fixture.HandOff();
                reads.Add(read);
            };
            ProcessControlJournal undone;
            try { undone = engine.RestoreApplyOnce(fixture.Journal, fixture.Data, null); }
            finally { GovernorClaims.Reading = null; }
            if (point >= reads.Count) fixture.HandOff();
            var change = undone.Changes.Single(item => item.Name == "cpuPriority");
            probe.Refresh();
            var released = change.Released?.Any(claim => claim.Feature == Feature) == true;
            var passed = undone.Status == "restored" && change.Status == "restored"
                && probe.PriorityClass == ProcessPriorityClass.Normal && (!setBack || released);
            var place = point >= 0 && point < reads.Count ? Path.GetFileName(reads[point]) : "";
            var got = undone.Status + " " + change.Status + " " + probe.PriorityClass + " released " + released;
            check(passed, path + "the " + Feature + " handoff " + order + place
                + " still counts as the app's own write, so Undo ends at Normal and "
                + Feature + " Restore has nothing to put back | got: " + got);
            return reads.Count;
        }

        var total = Case(int.MaxValue, "after Undo");
        Case(-1, "before Undo");
        for (var point = 0; point < total; point++)
            Case(point, "while Undo reads " + (point + 1) + " of " + total + ": ");
    }

    private static void Attempted(Action<bool, string> check, ProcessControlEngine engine, string root, Process probe,
        bool inFlight, string outcome)
    {
        var fixture = Prepare(engine, root, probe, "BelowNormal", outcome);
        if (inFlight) fixture.InFlight();
        else fixture.Publish();
        var undone = engine.RestoreApplyOnce(fixture.Journal, fixture.Data, null);
        var change = undone.Changes.Single(item => item.Name == "cpuPriority");
        probe.Refresh();
        var never = outcome == "pending";
        var passed = never
            ? change.Status == "leftAsSet" && probe.PriorityClass == ProcessPriorityClass.BelowNormal
            : change.Status == "restored" && probe.PriorityClass == ProcessPriorityClass.Normal;
        var route = inFlight ? "an apply still in flight" : "a saved " + Feature + " backup";
        var expected = never
            ? "is never counted as the app's write, so another program's matching value is kept"
            : "counts as the app's write, so Undo puts the original back";
        check(passed, "A field " + route + " marks " + outcome + " " + expected
            + " | got: " + change.Status + " " + probe.PriorityClass);
    }

    private static void Deadline(Action<bool, string> check, ProcessControlEngine engine, string root, Process probe,
        int open, int deadline)
    {
        var data = Path.Combine(root, Guid.NewGuid().ToString("N"));
        var gate = Path.Combine(data, "gate");
        var desired = new Dictionary<string, JsonElement>
        {
            ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal"),
            ["memoryPriority"] = JsonSerializer.SerializeToElement(3),
        };
        probe.PriorityClass = ProcessPriorityClass.Normal;
        var journal = ApplyOnce(engine, data, probe, desired);
        ProcessControlJournal undone;
        Environment.SetEnvironmentVariable(Gate, gate);
        ProcessControlEngine.GateTime = new Steps(open, deadline, gate);
        try { undone = engine.RestoreApplyOnce(journal, data, null); }
        finally
        {
            Environment.SetEnvironmentVariable(Gate, null);
            ProcessControlEngine.GateTime = TimeProvider.System;
        }
        var first = Math.Max(2, open);
        var expected = first >= deadline ? 0 : first + 1 < deadline ? 2 : 1;
        var named = gate + " did not open within 60 s.";
        using var target = new ProcessTarget(probe.Id);
        var written = 0;
        var consistent = true;
        foreach (var change in undone.Changes)
        {
            var live = target.Read(change.Name).Require();
            var restored = change.Status == "restored" && ProcessTarget.Equivalent(change.Name, live, change.Original);
            var refused = change.Error?.EndsWith(named, StringComparison.Ordinal) == true
                && ProcessTarget.Equivalent(change.Name, live, change.Desired);
            if (restored) written++;
            consistent &= restored || refused;
        }
        var status = expected == 2 ? "restored" : "needsReconciliation";
        var opened = open == int.MaxValue ? "never opens" : "opens at clock read " + open;
        check(consistent && written == expected && undone.Status == status,
            "A two-setting Undo whose gate " + opened + " and whose deadline passes at read " + deadline
            + " writes " + expected + " setting(s), none after the deadline, and names the gate on every one it left"
            + " | got: " + written + " written, " + undone.Status + ", "
            + string.Join("; ", undone.Changes.Select(item => item.Name + " " + item.Status + " " + item.Error)));
        var again = engine.RestoreApplyOnce(journal, data, null);
        check(again.Status == "restored", "A later Undo with no gate puts both settings back after that order");
    }

    private static Fixture Prepare(ProcessControlEngine engine, string root, Process probe, string lowered,
        string outcome)
    {
        var data = Path.Combine(root, Guid.NewGuid().ToString("N"));
        probe.PriorityClass = ProcessPriorityClass.Normal;
        var raised = JsonSerializer.SerializeToElement("AboveNormal");
        var desired = new Dictionary<string, JsonElement> { ["cpuPriority"] = raised };
        var journal = ApplyOnce(engine, data, probe, desired);
        var identity = OperationFiles.Read<ProcessControlJournal>(journal).Preview.Identity;
        var created = long.Parse(identity.CreationTimeFileTimeUtc, CultureInfo.InvariantCulture);
        var started = DateTime.FromFileTimeUtc(created);
        var generation = Guid.NewGuid().ToString("N");
        var backup = Path.Combine(data, "settings", "process-profile-backups", generation, "backup.json");
        var backupId = "process-profile-claims-" + generation;
        var change = new Dictionary<string, object?>
        {
            ["control"] = "priorityClass", ["currentValue"] = "AboveNormal", ["proposedValue"] = lowered,
            ["action"] = "setPriority", ["blocked"] = false, ["outcome"] = outcome,
        };
        var snapshot = new Dictionary<string, object?>
        {
            ["processId"] = probe.Id, ["processName"] = Path.GetFileName(identity.ExecutablePath),
            ["executablePath"] = identity.ExecutablePath, ["originalPriorityClass"] = "AboveNormal",
            ["proposedPriorityClass"] = lowered, ["controlChanges"] = new[] { change },
            ["processStartTimeUtc"] = started.ToString("o", CultureInfo.InvariantCulture),
            ["capturedAtUtc"] = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture),
        };
        Directory.CreateDirectory(Path.GetDirectoryName(backup)!);
        OperationFiles.Write(backup, new Dictionary<string, object?>
        {
            ["schemaVersion"] = 1, ["backupId"] = backupId, ["actionId"] = "performance.applyProfile",
            ["dryRun"] = false, ["snapshots"] = new[] { snapshot },
        });
        probe.PriorityClass = Enum.Parse<ProcessPriorityClass>(lowered);
        return new(data, journal, backup, backupId);
    }

    private static string ApplyOnce(ProcessControlEngine engine, string data, Process probe,
        Dictionary<string, JsonElement> desired)
    {
        var directory = Path.Combine(data, "operations", "process-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        Directory.CreateDirectory(Path.Combine(data, "settings"));
        var preview = Path.Combine(directory, "preview.json");
        OperationFiles.Write(preview, engine.Preview(probe.Id, desired));
        var journal = Path.Combine(directory, "journal.json");
        engine.Apply(preview, OperationFiles.HashFile(preview), journal);
        return journal;
    }
}
#endif
