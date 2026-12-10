#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using RooIndustries.Optimizer;

static class UndoClaimChecks
{
    private const string Gate = "ROO_INDUSTRIES_TEST_RESTORE_INTENT_GATE";
    private const string Feature = "Background priorities";

    private static readonly long[] Samples = [59999, 60000, 60001];

    private static readonly Dictionary<string, string> StepNames = new()
    {
        ["clock"] = "clock read", ["gate"] = "gate-file check", ["read"] = "process read",
        ["liveness"] = "liveness check", ["power state"] = "power-state query",
        ["group and mask"] = "group and mask query", ["topology"] = "topology query", ["set"] = "Windows setter start",
        ["privilege"] = "High I/O privilege wait",
    };

    private sealed class Steps(string gate, int opensAt, int deadline, long sample) : TimeProvider
    {
        private long _now;
        private int _gateChecks;
        public List<string> Kinds { get; } = [];
        public List<int> LateSets { get; } = [];
        public bool Late => sample >= 60000;
        public override long TimestampFrequency => 1000;

        public override long GetTimestamp()
        {
            Step("clock");
            return _now;
        }

        public void Step(string kind)
        {
            Kinds.Add(kind);
            if (kind == "set" && Late && Kinds.Count > deadline) LateSets.Add(Kinds.Count);
            if (kind == "gate" && (++_gateChecks == opensAt || _gateChecks > 50)) File.WriteAllText(gate, "open");
            if (Kinds.Count == deadline) _now = sample;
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
        using var probeJob = DataRootHarness.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        foreach (var (spread, expected) in new (ulong, ulong[])[] { (0x20, []), (0x30, []), (0x38, [0x20]), (0xf, [0x8, 0xc]) })
        {
            var masks = PinnedMasks(spread, _ => { });
            check(masks.SequenceEqual(expected) && masks.All(mask => mask != 0 && (mask & ~spread) == 0),
                "Pinned fixture masks from allowed CPUs 0x" + spread.ToString("x", CultureInfo.InvariantCulture)
                + " are nonzero subsets of them | got: " + string.Join(",", masks.Select(mask => "0x" + mask.ToString("x", CultureInfo.InvariantCulture))));
        }
        try
        {
            probeJob.ReadLine(60000, "The Undo claims probe");
            var engine = new ProcessControlEngine(identity => identity.ProcessId != probe.Id);
            Handoff(check, engine, root, probe, "BelowNormal");
            Handoff(check, engine, root, probe, "Normal");
            foreach (var inFlight in new[] { true, false })
                foreach (var outcome in new[] { "pending", "applyIntent", "applied" })
                    Attempted(check, engine, root, probe, inFlight, outcome);
            Deadlines(check, engine, root, probe);
        }
        finally
        {
            GovernorClaims.Reading = null;
            ProcessControlEngine.GateTime = TimeProvider.System;
            ProcessTarget.Waiting = null;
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

    private static ulong Lowest(ulong mask) => mask & (~mask + 1);

    private static Dictionary<string, JsonElement> Desired(Process probe, out int io)
    {
        ProcessControlSnapshot snapshot;
        using (var target = new ProcessTarget(probe.Id)) snapshot = target.Snapshot();
        var affinity = snapshot.Controls["affinity"].Require().Deserialize<AffinityState>(OperationFiles.Json)!;
        io = snapshot.Controls["ioPriority"].Require().GetInt32();
        var gpu = snapshot.Controls["gpuPriority"].Require().GetInt32();
        var boost = snapshot.Controls["priorityBoost"].Require().GetBoolean();
        var live = ulong.Parse(affinity.Mask[2..], NumberStyles.HexNumber, CultureInfo.InvariantCulture);
        var cpuSet = snapshot.Topology
            .First(cpu => cpu.Available && cpu.Group == affinity.Group && (live >> cpu.Index & 1) == 1).Id;
        var desired = new Dictionary<string, JsonElement>
        {
            ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal"),
            ["cpuSets"] = JsonSerializer.SerializeToElement(new[] { cpuSet }),
            ["ioPriority"] = JsonSerializer.SerializeToElement(io == 1 ? 0 : 1),
            ["gpuPriority"] = JsonSerializer.SerializeToElement(gpu == 1 ? 2 : 1),
            ["memoryPriority"] = JsonSerializer.SerializeToElement(3),
            ["executionQoS"] = JsonSerializer.SerializeToElement(new PowerThrottling(5, 5), OperationFiles.Json),
            ["priorityBoost"] = JsonSerializer.SerializeToElement(!boost),
        };
        var lowest = affinity with { Mask = "0x" + Lowest(live).ToString("x", CultureInfo.InvariantCulture) };
        if (BitOperations.PopCount(live) > 1)
            desired["affinity"] = JsonSerializer.SerializeToElement(lowest, OperationFiles.Json);
        return desired;
    }

    private static void Deadlines(Action<bool, string> check, ProcessControlEngine engine, string root, Process probe)
    {
        var desired = Desired(probe, out var io);
        (List<string> Kinds, List<string> Restoring) Run(int opensAt, int deadline, long sample, string? name) =>
            Deadline(check, engine, root, probe, desired, opensAt, deadline, sample, name);

        var (order, restoring) = Run(1, int.MaxValue, 0, null);
        foreach (var sample in Samples)
            for (var deadline = 2; deadline <= order.Count; deadline++)
                Run(1, deadline, sample, null);
        foreach (var opensAt in new[] { 2, 3 })
        {
            var kinds = Run(opensAt, int.MaxValue, 0, null).Kinds;
            for (var deadline = 2; deadline <= kinds.IndexOf("set") + 1; deadline++)
                Run(opensAt, deadline, 60000, null);
        }
        for (var deadline = 2; deadline <= 12; deadline++)
            Run(int.MaxValue, deadline, 60000, null);
        var gateCheck = order.IndexOf("gate") + 1;
        var finalRead = order.IndexOf("read", gateCheck) + 1;
        var sets = Enumerable.Range(0, order.Count).Where(index => order[index] == "set").ToList();
        int Inside(string control, string kind) => order.LastIndexOf(kind, sets[restoring.IndexOf(control)]) + 1;
        Run(1, gateCheck, 60000, "The poll samples the clock in time, then its gate check returns after the deadline"
            + " and finds the gate newly open");
        Run(1, finalRead, 60000, "The poll sees the gate open in time, then the final process read before the write"
            + " returns after the deadline");
        Run(1, Inside("executionQoS", "power state"), 60000, "The deadline passes during the power-state query"
            + " Execution QoS makes inside its write, before the Windows setter");
        Run(1, Inside("memoryPriority", "liveness"), 60000, "The deadline passes during the liveness check"
            + " inside memory priority's write, before the Windows setter");

        foreach (var allowed in PinnedMasks((ulong)probe.ProcessorAffinity, Console.WriteLine))
            Pinned(check, root, allowed);

        using (var target = new ProcessTarget(probe.Id, ["ioPriority"]))
            target.Write("ioPriority", JsonSerializer.SerializeToElement(3));
        var high = new Dictionary<string, JsonElement> { ["ioPriority"] = JsonSerializer.SerializeToElement(1) };
        var highOrder = Deadline(check, engine, root, probe, high, 1, int.MaxValue, 0, null).Item1;
        foreach (var sample in Samples)
            for (var deadline = 2; deadline <= highOrder.Count; deadline++)
                Deadline(check, engine, root, probe, high, 1, deadline, sample, null);
        Deadline(check, engine, root, probe, high, 1, highOrder.IndexOf("privilege") + 1, 60000,
            "The deadline passes during the High I/O privilege wait before the Windows setter");
        using (var target = new ProcessTarget(probe.Id, ["ioPriority"]))
            target.Write("ioPriority", JsonSerializer.SerializeToElement(io));
    }

    private static List<ulong> PinnedMasks(ulong spread, Action<string> skip)
    {
        var upper = spread & ~Lowest(spread);
        var pair = upper & ~Lowest(upper);
        var masks = new List<ulong>();
        foreach (var (allowed, cpus) in new[] { (pair & ~Lowest(pair), 4), (pair, 3) })
            if (allowed != 0) masks.Add(allowed);
            else skip("SKIP pinned case: it needs " + cpus + " allowed CPUs and 0x"
                + spread.ToString("x", CultureInfo.InvariantCulture) + " has fewer");
        return masks;
    }

    private static void Pinned(Action<bool, string> check, string root, ulong allowed)
    {
        using var probeJob = DataRootHarness.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        probeJob.ReadLine(60000, "The pinned probe");
        probe.ProcessorAffinity = (nint)allowed;
        var engine = new ProcessControlEngine(identity => identity.ProcessId != probe.Id);
        var mask = "0x" + allowed.ToString("x", CultureInfo.InvariantCulture);
        probe.ProcessorAffinity = (nint)Lowest((ulong)probe.ProcessorAffinity);
        probe.Refresh();
        var got = "0x" + ((ulong)probe.ProcessorAffinity).ToString("x", CultureInfo.InvariantCulture);
        var pinned = "0x" + Lowest(allowed).ToString("x", CultureInfo.InvariantCulture);
        check(got == pinned, "A probe started on CPUs " + mask + " is pinned to one CPU it may use, " + pinned
            + " | got: " + got);
        var desired = Desired(probe, out _);
        var planned = desired.TryGetValue("affinity", out var target)
            ? target.Deserialize<AffinityState>(OperationFiles.Json)!.Mask : "none";
        check(planned == "none", "A process pinned to " + pinned + " gets no affinity target, so Undo never moves it"
            + " to another CPU | got: " + planned);
        Deadline(check, engine, root, probe, desired, 1, int.MaxValue, 0, "An Undo on a process"
            + " started on " + mask + " and pinned to one CPU leaves affinity alone and writes every other setting");
    }

    private static (List<string>, List<string>) Deadline(Action<bool, string> check, ProcessControlEngine engine,
        string root, Process probe, Dictionary<string, JsonElement> desired, int opensAt, int deadline, long sample,
        string? name)
    {
        var data = Path.Combine(root, Guid.NewGuid().ToString("N"));
        var gate = Path.Combine(data, "gate");
        probe.PriorityClass = ProcessPriorityClass.Normal;
        var journal = ApplyOnce(engine, data, probe, desired);
        var steps = new Steps(gate, opensAt, deadline, sample);
        ProcessControlJournal undone;
        Environment.SetEnvironmentVariable(Gate, gate);
        ProcessControlEngine.GateTime = steps;
        ProcessTarget.Waiting = steps.Step;
        try { undone = engine.RestoreApplyOnce(journal, data, null); }
        finally
        {
            Environment.SetEnvironmentVariable(Gate, null);
            ProcessControlEngine.GateTime = TimeProvider.System;
            ProcessTarget.Waiting = null;
        }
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
        var never = opensAt == int.MaxValue;
        var open = deadline == int.MaxValue || !steps.Late;
        var all = desired.Count;
        var finished = (!open || written == all) && (!never || written == 0);
        var status = written == all ? "restored" : "needsReconciliation";
        var passed = steps.LateSets.Count == 0 && consistent && finished && undone.Status == status;
        var gateText = never ? "never opens" : "opens at gate check " + opensAt;
        var clock = sample.ToString("N0", CultureInfo.InvariantCulture) + " ms";
        var step = StepNames[steps.Kinds[Math.Min(deadline, steps.Kinds.Count) - 1]];
        var when = deadline == int.MaxValue ? "a clock that stays at 0 ms"
            : "the clock reaching " + clock + " during step " + deadline + " of " + steps.Kinds.Count
            + " (" + step + ")";
        var what = all == 1 ? "one setting (" + desired.Keys.Single() + ")" : all + " settings";
        var expected = open ? ", writes " + what
            : ", starts no Windows setter after the deadline and names the gate on every setting it left";
        var label = name ?? "An Undo of " + what + " whose gate " + gateText + ", with " + when;
        check(passed, label + expected + " | got: " + written + " written, late setter starts at steps ["
            + string.Join(", ", steps.LateSets) + "], " + undone.Status + ", "
            + string.Join("; ", undone.Changes.Select(item => item.Name + " " + item.Status + " " + item.Error)));
        var again = engine.RestoreApplyOnce(journal, data, null);
        check(again.Status == "restored", "A later Undo with no gate puts every setting back after that order");
        return (steps.Kinds, undone.Changes.Select(change => change.Name).Reverse().ToList());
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
