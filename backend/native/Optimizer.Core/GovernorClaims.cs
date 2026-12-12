#nullable enable
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace RooIndustries.Optimizer;

internal static class GovernorClaims
{
    private sealed record Check(string Field, JsonElement? Original, JsonElement? Proposed);
    private sealed record Claim(string Feature, int ProcessId, long? Created, string? ExecutablePath, string? ImageName, string[] Fields, Check[]? Checks = null, string? Journal = null, List<ControlChange>? Changes = null, string? Record = null, DateTime? Captured = null);
    private sealed record Doubt(string Feature, string Path, string Reason, string[] Fields, GovernorDoubt? Code = null, GovernorFailure? Failure = null);

    private sealed class Evidence(string dataRoot, HashSet<string> wanted, bool forUndo = false)
    {
        public bool ForUndo { get; } = forUndo;
        public string DataRoot { get; } = dataRoot;
        public List<Claim> Claims { get; } = [];
        public List<Doubt> Doubts { get; } = [];
        public bool Wants(string[] fields) => fields.Any(wanted.Contains);
    }

    private static readonly (string Field, string Key)[] Originals =
        [("cpuPriority", "originalPriorityClass"), ("affinity", "originalAffinityMask"), ("ioPriority", "originalIoPriority"), ("gpuPriority", "originalGpuPriority"), ("memoryPriority", "originalMemoryPriority")];

    private static readonly string[] OriginalFields = Originals.Select(pair => pair.Field).ToArray();
    private static readonly string[] CpuFields = ["cpuSets"];

    private static readonly Dictionary<string, string> Labels = new(StringComparer.Ordinal)
    {
        ["cpuPriority"] = "CPU priority", ["affinity"] = "CPU affinity", ["cpuSets"] = "Preferred CPUs", ["ioPriority"] = "I/O priority",
        ["gpuPriority"] = "GPU priority", ["memoryPriority"] = "Memory priority", ["executionQoS"] = "Power mode", ["priorityBoost"] = "Priority boost",
    };

    public static void RequireUnclaimed(SavedProcessRule rule, string dataRoot, string? repoRoot) => RequireUnclaimed([rule], dataRoot, repoRoot);

    public static void RequireUnclaimed(IReadOnlyCollection<SavedProcessRule> rules, string dataRoot, string? repoRoot)
    {
        if (rules.Count == 0) return;
        var fieldsByRule = rules.Select(rule => ProcessPolicyStore.Fields(rule).ToHashSet(StringComparer.Ordinal)).ToArray();
        var evidence = Collect(new Evidence(dataRoot, fieldsByRule.SelectMany(fields => fields).ToHashSet(StringComparer.Ordinal)), Journals(dataRoot, "process-*"), repoRoot);
        Dictionary<int, SnapshotProcess>? running = null;
        var owners = new Dictionary<int, string?>();
        foreach (var (rule, fields) in rules.Zip(fieldsByRule))
        {
            var relevant = evidence.Claims.Where(claim => claim.Fields.Any(fields.Contains) && Matches(rule, claim)).ToArray();
            if (relevant.Length > 0)
            {
                running ??= ProcessSnapshot.Take();
                foreach (var claim in relevant.Where(claim => Running(claim, running) && !OtherAccount(claim, rule.Owner.UserSid, owners)))
                {
                    var held = Held(claim, fields);
                    if (held.Count == 0) continue;
                    var shared = ProcessTarget.ControlNames.Where(held.Contains).Select(field => Labels[field]).ToArray();
                    throw new InvalidOperationException("Undo the " + claim.Feature + " change on " + FileName(claim) + " (or close " + FileName(claim) + ") first, or save this rule without " + string.Join(", ", shared) + ".");
                }
            }
            if (evidence.Doubts.FirstOrDefault(doubt => doubt.Fields.Any(fields.Contains)) is { } unread) throw Unreadable(unread, fields, dataRoot);
        }
    }

    public sealed record Own(string[] Journals, string? Unsure = null);

    public static Own? OwnChange(RunningProcess identity, string field, JsonElement current, string dataRoot, string? repoRoot, string journalPath)
    {
        var claims = Overlapping(identity, field, dataRoot, repoRoot, journalPath);
        var holders = claims.Where(claim => claim.Changes is { } changes && Sets(changes, field, current)).Select(claim => claim.Journal!).ToArray();
        if (holders.Length > 0 || claims.Any(claim => claim.Journal is null && Sets(claim, field, current) == true)) return new(holders);
        if (claims.FirstOrDefault(claim => claim.Journal is null && Sets(claim, field, current) is null) is { } unsure)
            return new([], "Undo couldn't tell whether a saved " + unsure.Feature + " change set this value, so it was left alone. It resets when that app restarts.");
        return null;
    }

    private static string Shown(string path, string dataRoot)
    {
        var root = Path.GetFullPath(dataRoot).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        var full = Path.GetFullPath(path);
        return full.StartsWith(root, StringComparison.OrdinalIgnoreCase) ? full[root.Length..] : full;
    }

    public static (string[] Journals, ReleasedClaim[] Released) SetBack(RunningProcess identity, string field, JsonElement current, JsonElement desired, DateTime appliedAt, string dataRoot, string? repoRoot, string journalPath)
    {
        var claims = Overlapping(identity, field, dataRoot, repoRoot, journalPath);
        var journals = claims.Where(claim => claim.Changes is { } changes && StartsFrom(changes, field, current, desired, appliedAt)).Select(claim => claim.Journal!).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        var released = claims.Where(claim => claim.Journal is null && claim.Checks is not null && claim.Record is not null && claim.Captured is { } captured && captured > appliedAt)
            .SelectMany(claim => claim.Checks!.Where(check => check.Field == field && check.Original is { } original && Same(field, desired, original) == true &&
                (check.Proposed is not { } proposed || Same(field, current, proposed) == true)).Select(check => new ReleasedClaim(claim.Feature, check.Original!.Value, claim.Record!)))
            .DistinctBy(claim => claim.Feature + "\n" + claim.Original.GetRawText() + "\n" + claim.Record).ToArray();
        return (journals, released);
    }

    private static Claim[] Overlapping(RunningProcess identity, string field, string dataRoot, string? repoRoot, string journalPath)
    {
        var self = Path.GetFullPath(journalPath);
        var journals = Journals(dataRoot, "process-*").Concat(SessionJournals(dataRoot)).Where(path => !string.Equals(Path.GetFullPath(path), self, StringComparison.OrdinalIgnoreCase));
        var evidence = Collect(new Evidence(dataRoot, [field], forUndo: true), journals, repoRoot);
        if (evidence.Doubts.FirstOrDefault(doubt => doubt.Fields.Contains(field)) is { } doubt)
            throw new InvalidOperationException("A saved change file is damaged: " + Shown(doubt.Path, dataRoot) + " (" + doubt.Reason.Trim() + "). Undo left this setting alone.");
        var fielded = evidence.Claims.Where(claim => claim.Fields.Contains(field) && claim.ProcessId == identity.ProcessId).ToArray();
        if (fielded.FirstOrDefault(claim => claim.Created is null && string.Equals(FileName(claim), Path.GetFileName(identity.ExecutablePath), StringComparison.OrdinalIgnoreCase)) is { } unknown)
            throw new InvalidOperationException("The saved " + unknown.Feature + " change has no start time, so this app's start time could not be verified. Nothing was restored.");
        return fielded.Where(claim => SameInstance(claim, identity)).ToArray();
    }

    private static bool? Sets(Claim claim, string field, JsonElement current) => claim.Checks is null ? true :
        claim.Checks.FirstOrDefault(check => check.Field == field)?.Proposed is { } proposed ? Same(field, current, proposed) : null;

    private static bool Sets(List<ControlChange> changes, string field, JsonElement current) => changes
        .Any(change => change.Name == field && change.Status is "applyIntent" or "applied" or "restoreIntent" && ProcessTarget.Equivalent(field, current, change.Desired));

    private static bool StartsFrom(List<ControlChange> changes, string field, JsonElement current, JsonElement desired, DateTime appliedAt) => changes
        .Any(change => change.Name == field && change.Status is "applyIntent" or "applied" or "restoreIntent" && change.AppliedAtUtc is { } at && at > appliedAt &&
            ProcessTarget.Equivalent(field, current, change.Desired) && ProcessTarget.Equivalent(field, desired, change.Original));

    private static Evidence Collect(Evidence evidence, IEnumerable<string> journals, string? repoRoot)
    {
        ApplyOnce(evidence, journals);
        CpuSelection(evidence);
        BackgroundPriorities(evidence);
        if (!string.IsNullOrWhiteSpace(repoRoot))
        {
            var state = Path.Combine(repoRoot, "backend", "state");
            Sessions(Path.Combine(state, "game-tune-sessions"), "Game priority", evidence);
            Sessions(Path.Combine(state, "process-governor-sessions"), "Background limits", evidence);
        }
        return evidence;
    }

    private static bool SameInstance(Claim claim, RunningProcess identity) => claim.ProcessId == identity.ProcessId && Started(claim, identity.CreationTimeFileTimeUtc);

    private static bool Started(Claim claim, string? creation) =>
        claim.Created is { } created && long.TryParse(creation, NumberStyles.None, CultureInfo.InvariantCulture, out var actual) && actual == created;

    private static bool OtherAccount(Claim claim, string account, Dictionary<int, string?> owners)
    {
        if (!owners.TryGetValue(claim.ProcessId, out var owner))
        {
            try { owner = ProcessSnapshot.UserSid(claim.ProcessId); }
            catch (Exception) { owner = null; }
            owners[claim.ProcessId] = owner;
        }
        return owner is not null && !string.Equals(owner, account, StringComparison.OrdinalIgnoreCase);
    }

    private static InvalidOperationException Unreadable(Doubt doubt, HashSet<string> fields, string dataRoot)
    {
        var labels = ProcessTarget.ControlNames.Where(name => doubt.Fields.Contains(name) && fields.Contains(name)).Select(name => Labels[name]);
        var reason = doubt.Reason.Trim();
        var record = doubt.Feature switch
        {
            "Apply once" => GovernorRecordKind.ApplyOnce,
            "CPU selection" => GovernorRecordKind.CpuSelection,
            "Background priorities" => GovernorRecordKind.BackgroundPriorities,
            "Game priority" => GovernorRecordKind.GamePriority,
            _ => GovernorRecordKind.BackgroundLimits,
        };
        GovernorLog.Write(Path.Combine(dataRoot, "process-rules"), new GovernorRefusedChange(record, doubt.Code, doubt.Failure));
        return new InvalidOperationException("The app could not read " + doubt.Path + " (" + reason + "), so it cannot tell whether " + doubt.Feature + " still changes " + string.Join(", ", labels) +
            ". Wait for it to finish or undo the " + doubt.Feature + " change in the app. If that file is damaged or its app is gone, delete it, then try again.");
    }

    private static HashSet<string> Held(Claim claim, HashSet<string> fields)
    {
        var held = claim.Fields.Where(fields.Contains).ToHashSet(StringComparer.Ordinal);
        if (claim.Checks is null || held.Count == 0) return held;
        var checks = claim.Checks.Where(check => held.Contains(check.Field)).ToArray();
        var live = Live(claim, checks.Select(check => check.Field).ToArray());
        if (live is null) return [];
        return checks.Where(check =>
        {
            if (!live.TryGetValue(check.Field, out var value) || value is not { } current) return true;
            if (claim.Feature == "Background limits") return check.Proposed is not { } proposed || Same(check.Field, current, proposed) != false;
            return check.Original is not { } original || !Restorable(check.Field, original) || Same(check.Field, current, original) != true;
        }).Select(check => check.Field).ToHashSet(StringComparer.Ordinal);
    }

    private static Dictionary<string, JsonElement?>? Live(Claim claim, string[] names)
    {
        var values = new Dictionary<string, JsonElement?>(StringComparer.Ordinal);
        ProcessTarget target;
        try { target = new ProcessTarget(claim.ProcessId, readControls: names.Contains("gpuPriority") ? new[] { "gpuPriority" } : null); }
        catch (Exception)
        {
            try { target = new ProcessTarget(claim.ProcessId); }
            catch (Exception) { return Exited(claim.ProcessId) ? null : values; }
        }
        using (target)
        {
            try
            {
                if (!Started(claim, target.Identity().CreationTimeFileTimeUtc)) return null;
            }
            catch (Exception) { return Exited(claim.ProcessId) ? null : values; }
            foreach (var name in names)
            {
                try
                {
                    var read = target.Read(name);
                    values[name] = read.Known && read.Error is null && read.Value is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) } value ? value : null;
                }
                catch (Exception) { values[name] = null; }
            }
        }
        return values;
    }

    private static bool Exited(int processId)
    {
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById(processId);
            return process.HasExited;
        }
        catch (ArgumentException) { return true; }
        catch (Exception) { return false; }
    }

    private static bool Restorable(string field, JsonElement original) => field switch
    {
        "cpuPriority" => original.ValueKind == JsonValueKind.String && PriorityNames.Contains(original.GetString(), StringComparer.OrdinalIgnoreCase),
        "affinity" => original.ValueKind == JsonValueKind.Number ? original.TryGetInt64(out var mask) && mask > 0
            : original.ValueKind == JsonValueKind.String && long.TryParse(original.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var text) && text > 0,
        "ioPriority" => original.ValueKind == JsonValueKind.String && Level(original, IoNames) is not null,
        "gpuPriority" => original.ValueKind == JsonValueKind.String && Level(original, GpuNames) is not null,
        _ => false,
    };

    private static readonly string[] PriorityNames = ["Idle", "BelowNormal", "Normal", "AboveNormal", "High"];
    private static readonly string[] IoNames = ["VeryLow", "Low", "Normal", "High"];
    private static readonly string[] GpuNames = [.. PriorityNames, "Realtime"];

    private static bool? Same(string field, JsonElement live, JsonElement recorded)
    {
        switch (field)
        {
            case "cpuPriority":
                return live.ValueKind == JsonValueKind.String && recorded.ValueKind == JsonValueKind.String
                    ? string.Equals(live.GetString(), recorded.GetString(), StringComparison.OrdinalIgnoreCase) : null;
            case "affinity":
                if (Text(live, "mask") is not { } mask) return null;
                ulong current;
                try { current = ProcessTarget.ParseMask(mask); }
                catch (Exception) { return null; }
                if (recorded.ValueKind == JsonValueKind.Number && recorded.TryGetInt64(out var number)) return current == unchecked((ulong)number);
                if (recorded.ValueKind == JsonValueKind.String && long.TryParse(recorded.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed)) return current == unchecked((ulong)parsed);
                return null;
            case "ioPriority":
                return Level(live, null) is { } io && Level(recorded, IoNames) is { } wantedIo ? io == wantedIo : null;
            case "gpuPriority":
                return Level(live, null) is { } gpu && Level(recorded, GpuNames) is { } wantedGpu ? gpu == wantedGpu : null;
            case "memoryPriority":
                return Level(live, null) is { } memory && Level(recorded, null) is { } wantedMemory ? memory == wantedMemory : null;
            default:
                return null;
        }
    }

    private static int? Level(JsonElement value, string[]? names)
    {
        if (value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var number)) return number;
        if (names is null || value.ValueKind != JsonValueKind.String) return null;
        var text = value.GetString();
        if (string.Equals(text, "Idle", StringComparison.OrdinalIgnoreCase) && names[0] == "VeryLow") return 0;
        var index = Array.FindIndex(names, name => string.Equals(name, text, StringComparison.OrdinalIgnoreCase));
        return index >= 0 ? index : null;
    }

    private static bool SnapshotValue(string field, JsonElement value) => field switch
    {
        "memoryPriority" => Level(value, null) is >= 1 and <= 5,
        "cpuPriority" => value.ValueKind == JsonValueKind.String && (Restorable(field, value) || value.GetString() == "Realtime"),
        "ioPriority" => Level(value, IoNames) is >= 0 and <= 3,
        "gpuPriority" => Level(value, GpuNames) is >= 0 and <= 5,
        "affinity" => value.ValueKind is JsonValueKind.Number or JsonValueKind.String && long.TryParse(value.ToString(), out var mask) && mask != 0,
        _ => false,
    };

    internal static void ValidateRelease(string field, ReleasedClaim release)
    {
        if (release is null || release.Feature is not ("Game priority" or "Background priorities" or "Background limits") ||
            release.Record?.Split('|') is not [var session, var stamp] || Time(stamp) is null ||
            release.Feature != "Background priorities" && string.IsNullOrWhiteSpace(session) || !SnapshotValue(field, release.Original))
            throw new InvalidDataException("Invalid release record for " + field + ".");
    }

    private static void ApplyOnce(Evidence evidence, IEnumerable<string> journals)
    {
        if (!evidence.Wants(ProcessTarget.ControlNames)) return;
        foreach (var path in journals)
        {
            using var document = Open(path, "Apply once", ProcessTarget.ControlNames, evidence);
            if (document is null) continue;
            var root = document.RootElement;
            var journal = evidence.ForUndo
                ? ProcessControlEngine.ReadJournal(Shown(path, evidence.DataRoot), root)
                : null;
            var status = Text(root, "status");
            if (status is "restored" or "expired") continue;
            if (status is not ("applying" or "applied" or "needsReconciliation") || Child(root, "changes") is not { ValueKind: JsonValueKind.Array })
            {
                evidence.Doubts.Add(new("Apply once", path, "it is not a complete Apply once record", ProcessTarget.ControlNames, GovernorDoubt.NotComplete));
                continue;
            }
            var applying = status == "applying";
            var fields = new List<string>();
            foreach (var change in Items(root, "changes").Where(change => Text(change, "status") is "applyIntent" or "applied" or "restoreIntent" || applying && Text(change, "status") == "pending"))
            {
                if (Field(Text(change, "name")) is { } field) fields.Add(field);
                else evidence.Doubts.Add(new("Apply once", path, "it changes a setting this app does not know", ProcessTarget.ControlNames, GovernorDoubt.UnknownSetting));
            }
            var changed = fields.Distinct().ToArray();
            if (changed.Length == 0) continue;
            if (Identity(Child(Child(root, "preview"), "identity"), "Apply once", changed) is { } claim) evidence.Claims.Add(claim with { Journal = path, Changes = journal?.Changes });
            else evidence.Doubts.Add(new("Apply once", path, "it does not say which process it changed", changed, GovernorDoubt.NoProcess));
        }
    }

    private static void CpuSelection(Evidence evidence)
    {
        if (!evidence.Wants(CpuFields)) return;
        foreach (var path in Journals(evidence.DataRoot, "cpu-*"))
        {
            using var document = Open(path, "CPU selection", CpuFields, evidence);
            if (document is null) continue;
            var root = document.RootElement;
            var status = Text(root, "status");
            if (Text(root, "kind") != "cpu-set-journal" || status is not ("apply-intent" or "applied" or "restore-intent" or "needs-reconciliation" or "restored"))
            {
                evidence.Doubts.Add(new("CPU selection", path, "it is not a complete CPU selection record", CpuFields, GovernorDoubt.NotComplete));
                continue;
            }
            if (status == "restored") continue;
            if (Identity(Child(Child(root, "preview"), "identity"), "CPU selection", CpuFields) is { } claim) evidence.Claims.Add(claim);
            else evidence.Doubts.Add(new("CPU selection", path, "it does not say which process it changed", CpuFields, GovernorDoubt.NoProcess));
        }
    }

    private static void BackgroundPriorities(Evidence evidence)
    {
        if (!evidence.Wants(OriginalFields)) return;
        var pointer = Path.Combine(evidence.DataRoot, "settings", "process-profile-recovery.json");
        using var recovery = Open(pointer, "Background priorities", OriginalFields, evidence);
        if (recovery is null) return;
        var path = Text(recovery.RootElement, "path");
        var id = Text(recovery.RootElement, "id");
        if (string.IsNullOrWhiteSpace(path) || string.IsNullOrWhiteSpace(id) || !Path.IsPathFullyQualified(path))
        {
            evidence.Doubts.Add(new("Background priorities", pointer, "it does not identify a backup", OriginalFields, GovernorDoubt.NotComplete));
            return;
        }
        using var backup = Open(path, "Background priorities", OriginalFields, evidence);
        if (backup is null) return;
        var root = backup.RootElement;
        if (Text(root, "actionId") != "performance.applyProfile" || Text(root, "backupId") != id ||
            Child(root, "dryRun")?.ValueKind != JsonValueKind.False || Child(root, "snapshots") is not { ValueKind: JsonValueKind.Array })
        {
            evidence.Doubts.Add(new("Background priorities", path, "the saved backup is incomplete or does not match", OriginalFields, GovernorDoubt.NotComplete));
            return;
        }
        foreach (var snapshot in Items(root, "snapshots")) Snapshot(snapshot, "Background priorities", path, evidence);
    }

    private static void Sessions(string root, string feature, Evidence evidence)
    {
        if (!evidence.Wants(OriginalFields)) return;
        foreach (var directory in Directories(root))
        {
            var sessionPath = Path.Combine(directory, "session.json");
            if (Linked(directory, sessionPath, feature, evidence)) continue;
            using var session = Open(sessionPath, feature, OriginalFields, evidence);
            if (session is null) continue;
            var state = session.RootElement;
            var restorable = Child(state, "restorable")?.ValueKind;
            var sessionId = Text(state, "sessionId");
            if (restorable is not (JsonValueKind.True or JsonValueKind.False) || string.IsNullOrWhiteSpace(sessionId) ||
                Child(state, "status") is { ValueKind: not JsonValueKind.String } || Child(state, "sessionStatus") is { ValueKind: not JsonValueKind.String } ||
                Child(state, "activeRestraints") is { ValueKind: not JsonValueKind.Array })
            {
                evidence.Doubts.Add(new(feature, sessionPath, "it does not say whether the session is still active", OriginalFields, GovernorDoubt.NoSessionState));
                continue;
            }
            if (restorable != JsonValueKind.True && Text(state, "status") != "running" && Text(state, "sessionStatus") != "running") continue;
            foreach (var active in Items(state, "activeRestraints"))
            {
                if (Child(active, "snapshot") is { ValueKind: JsonValueKind.Object } snapshot) Snapshot(snapshot, feature, sessionPath, evidence, sessionId);
                else evidence.Doubts.Add(new(feature, sessionPath, "an active restraint lists no process snapshot", OriginalFields, GovernorDoubt.NoSnapshot));
            }
            var backupPath = Path.Combine(directory, "backup.json");
            if (Linked(directory, backupPath, feature, evidence)) continue;
            using var backup = Open(backupPath, feature, OriginalFields, evidence);
            if (backup is null) continue;
            if (Child(backup.RootElement, "snapshots") is not { ValueKind: JsonValueKind.Array } || Text(backup.RootElement, "sessionId") != sessionId)
            {
                evidence.Doubts.Add(new(feature, backupPath, "the session backup is incomplete", OriginalFields, GovernorDoubt.NoSnapshot));
                continue;
            }
            foreach (var snapshot in Items(backup.RootElement, "snapshots")) Snapshot(snapshot, feature, backupPath, evidence, sessionId);
        }
    }

    private static void Snapshot(JsonElement snapshot, string feature, string path, Evidence evidence, string? sessionId = null)
    {
        if (snapshot.ValueKind != JsonValueKind.Object)
        {
            evidence.Doubts.Add(new(feature, path, "it lists something that is not a process snapshot", OriginalFields, GovernorDoubt.NotSnapshot));
            return;
        }
        var checks = new Dictionary<string, Check>(StringComparer.Ordinal);
        void Damaged(string reason) => evidence.Doubts.Add(new(feature, path, reason, OriginalFields, GovernorDoubt.NotSnapshot));
        if (Child(snapshot, "releasedControls") is { } released && (released.ValueKind != JsonValueKind.Array ||
            released.EnumerateArray().Any(item => item.ValueKind != JsonValueKind.String || item.GetString() is not ("priorityClass" or "affinityMask" or "ioPriority" or "memoryPriority" or "gpuPriority"))))
        {
            Damaged("invalid released controls");
            return;
        }
        var list = Child(snapshot, "controlChanges") ?? Child(snapshot, "appliedControls");
        if (list is { } controls)
        {
            if (controls.ValueKind != JsonValueKind.Array) { Damaged("invalid control change list"); return; }
            foreach (var change in controls.EnumerateArray())
            {
                if (Field(Text(change, "control")) is not { } field || !OriginalFields.Contains(field) || Child(change, "blocked") is { ValueKind: not (JsonValueKind.True or JsonValueKind.False) })
                {
                    Damaged("invalid control change");
                    return;
                }
                if (Child(change, "blocked")?.ValueKind == JsonValueKind.True) continue;
                var proposed = Child(change, "proposedValue") ?? Applied(snapshot, field);
                if (!checks.TryAdd(field, new(field, Original(snapshot, field), proposed?.Clone())))
                {
                    Damaged("duplicate control change");
                    return;
                }
            }
        }
        else
        {
            foreach (var field in OriginalFields)
                if (Original(snapshot, field) is { } original) checks[field] = new(field, original, Applied(snapshot, field));
            if (checks.Count == 0) Damaged("the snapshot lists no saved settings");
        }
        if (checks.Count == 0) return;
        var executablePath = Text(snapshot, "executablePath");
        var name = Text(snapshot, "processName");
        if (Number(snapshot, "processId") is not { } processId || processId <= 0 || string.IsNullOrWhiteSpace(executablePath) && string.IsNullOrWhiteSpace(name))
        {
            evidence.Doubts.Add(new(feature, path, "it does not say which process it changed", checks.Keys.ToArray(), GovernorDoubt.NoProcess));
            return;
        }
        var started = Time(Text(snapshot, "processStartTimeUtc"));
        var stamp = Text(snapshot, "capturedAtUtc");
        var captured = Time(stamp);
        if (evidence.ForUndo)
        {
            if (started is null) { Damaged("the saved change has no start time or it is invalid"); return; }
            if (captured is null || Child(snapshot, "processId")?.ValueKind != JsonValueKind.Number ||
                Child(snapshot, "sessionId") is { ValueKind: not JsonValueKind.String } || Text(snapshot, "sessionId") != sessionId || sessionId?.Contains('|') == true)
            {
                Damaged("invalid snapshot identity or capture time");
                return;
            }
            foreach (var check in checks.Values)
            {
                if (check.Original is not { } original || !SnapshotValue(check.Field, original) ||
                    check.Proposed is null && list is not null ||
                    check.Proposed is { } proposed && !SnapshotValue(check.Field, proposed))
                {
                    Damaged("invalid snapshot value for " + check.Field);
                    return;
                }
            }
        }
        if (!string.IsNullOrWhiteSpace(name) && !name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name += ".exe";
        var record = string.IsNullOrWhiteSpace(stamp) ? null : (Text(snapshot, "sessionId") ?? "") + "|" + stamp;
        evidence.Claims.Add(new(feature, processId, started?.ToFileTimeUtc(), executablePath, name, checks.Keys.ToArray(), checks.Values.ToArray(), Record: record, Captured: captured));
    }

    private static JsonElement? Applied(JsonElement snapshot, string field)
    {
        var name = field switch { "cpuPriority" => "PriorityClass", "affinity" => "AffinityMask", "ioPriority" => "IoPriority", "gpuPriority" => "GpuPriority", "memoryPriority" => "MemoryPriority", _ => null };
        return name is null ? null : Present(Child(snapshot, "applied" + name)) ?? Present(Child(snapshot, "proposed" + name));
    }

    private static JsonElement? Original(JsonElement snapshot, string field) =>
        Originals.FirstOrDefault(pair => pair.Field == field).Key is { } key ? Present(Child(snapshot, key)) : null;

    private static JsonElement? Present(JsonElement? value) =>
        value is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) } present && !(present.ValueKind == JsonValueKind.String && string.IsNullOrWhiteSpace(present.GetString())) ? present.Clone() : null;

    private static Claim? Identity(JsonElement? identity, string feature, string[] fields)
    {
        if (identity is not { } value || Number(value, "processId") is not { } processId || processId <= 0) return null;
        long? created = long.TryParse(Text(value, "creationTimeFileTimeUtc"), NumberStyles.None, CultureInfo.InvariantCulture, out var time) ? time : null;
        return new(feature, processId, created, Text(value, "executablePath"), null, fields);
    }

    private static bool Matches(SavedProcessRule rule, Claim claim)
    {
        if (rule.MatchMode != "filename" && !string.IsNullOrWhiteSpace(claim.ExecutablePath)) return ProcessPolicyStore.Matches(rule, claim.ExecutablePath);
        return string.Equals(Path.GetFileName(rule.ExecutablePath), FileName(claim), StringComparison.OrdinalIgnoreCase);
    }

    private static bool Running(Claim claim, Dictionary<int, SnapshotProcess> running) =>
        running.TryGetValue(claim.ProcessId, out var live) && Started(claim, live.CreationTimeFileTimeUtc);

    private static string FileName(Claim claim) => string.IsNullOrWhiteSpace(claim.ExecutablePath) ? claim.ImageName ?? "this app" : Path.GetFileName(claim.ExecutablePath);

    private static string? Field(string? control) => control switch
    {
        "priorityClass" => "cpuPriority",
        "affinityMask" => "affinity",
        { } name when ProcessTarget.ControlNames.Contains(name) => name,
        _ => null,
    };

    private static string[] Directories(string root, string pattern = "*")
    {
        try { return Directory.GetDirectories(root, pattern); }
        catch (DirectoryNotFoundException) { return []; }
    }

    private static IEnumerable<string> Journals(string dataRoot, string pattern) =>
        Directories(Path.Combine(dataRoot, "operations"), pattern).Select(directory => Path.Combine(directory, "journal.json"));

    private static IEnumerable<string> SessionJournals(string dataRoot)
    {
        var operations = Path.Combine(dataRoot, "operations");
        var paths = new List<string>();
        foreach (var directory in Directories(operations, "game-session-*"))
        {
            var session = Path.Combine(directory, "session");
            paths.Add(Path.Combine(session, "launcher-journal.json"));
            var games = Path.Combine(session, "games");
            paths.AddRange(Directories(games).SelectMany(Directory.EnumerateDirectories).Select(field => Path.Combine(field, "journal.json")));
        }
        return paths;
    }

    private static bool Linked(string directory, string path, string feature, Evidence evidence)
    {
        var folder = File.GetAttributes(directory);
        FileAttributes file;
        try { file = File.GetAttributes(path); }
        catch (FileNotFoundException) { return false; }
        if (!folder.HasFlag(FileAttributes.ReparsePoint) && !file.HasFlag(FileAttributes.ReparsePoint)) return false;
        evidence.Doubts.Add(new(feature, path, "it is a link to another place", OriginalFields, GovernorDoubt.NotRecord));
        return true;
    }

    private static JsonDocument? Open(string path, string feature, string[] fields, Evidence evidence)
    {
        var document = Read(path, feature, fields, evidence);
        if (document is null || document.RootElement.ValueKind == JsonValueKind.Object) return document;
        document.Dispose();
        evidence.Doubts.Add(new(feature, path, "it does not hold a record this app wrote", fields, GovernorDoubt.NotRecord));
        return null;
    }

    private static JsonDocument? Read(string path, string feature, string[] fields, Evidence evidence)
    {
        for (var attempt = 0; ; attempt++)
        {
            try
            {
                using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var reader = new StreamReader(stream, new UTF8Encoding(false), detectEncodingFromByteOrderMarks: true);
                return JsonDocument.Parse(reader.ReadToEnd());
            }
            catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException)
            {
                if (attempt > 0)
                {
                    evidence.Doubts.Add(new(feature, path, error.Message, fields, Failure: GovernorFailure.Of(error)));
                    return null;
                }
                if (!OperationFiles.WriteStarted<JsonElement>(path)) return null;
                try { OperationFiles.Read<JsonElement>(path); }
                catch (Exception unread) when (unread is IOException or UnauthorizedAccessException
                    or InvalidDataException or JsonException)
                {
                    evidence.Doubts.Add(new(feature, path, unread.Message, fields, Failure: GovernorFailure.Of(unread)));
                    return null;
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
            {
                if (attempt < 20) { Thread.Sleep(50); continue; }
                evidence.Doubts.Add(new(feature, path, error.Message, fields, Failure: GovernorFailure.Of(error)));
                return null;
            }
        }
    }

    private static JsonElement? Child(JsonElement? element, string name) =>
        element is { ValueKind: JsonValueKind.Object } value && value.TryGetProperty(name, out var child) ? child : null;

    private static string? Text(JsonElement element, string name) => Child(element, name) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;

    private static int? Number(JsonElement element, string name) => Child(element, name) switch
    {
        { ValueKind: JsonValueKind.Number } value when value.TryGetInt32(out var number) => number,
        { ValueKind: JsonValueKind.String } value when int.TryParse(value.GetString(), NumberStyles.None, CultureInfo.InvariantCulture, out var number) => number,
        _ => null,
    };

    private static IEnumerable<JsonElement> Items(JsonElement element, string name) => Child(element, name) switch
    {
        { ValueKind: JsonValueKind.Array } value => value.EnumerateArray().ToArray(),
        { ValueKind: JsonValueKind.Object } value => new[] { value },
        _ => Array.Empty<JsonElement>(),
    };

    private static DateTime? Time(string? text) =>
        DateTime.TryParseExact(text, "yyyy-MM-ddTHH:mm:ss.FFFFFFFK", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var time) && time.Year >= 1601 ? time : null;
}
