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

    private sealed class Evidence(string dataRoot, HashSet<string> wanted)
    {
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
        ["cpuPriority"] = "CPU priority", ["affinity"] = "CPU affinity", ["cpuSets"] = "Preferred cores", ["ioPriority"] = "I/O priority",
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
            if (evidence.Doubts.FirstOrDefault(doubt => doubt.Fields.Any(fields.Contains)) is { } unread) throw Unreadable(unread, fields, dataRoot);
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
        var evidence = Collect(new Evidence(dataRoot, [field]), journals, repoRoot);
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
            catch (Exception) { return Exited(claim) ? null : values; }
        }
        using (target)
        {
            try
            {
                if (!Started(claim, target.Identity().CreationTimeFileTimeUtc)) return null;
            }
            catch (Exception) { return Exited(claim) ? null : values; }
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

    private static bool Exited(Claim claim)
    {
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById(claim.ProcessId);
            return process.HasExited;
        }
        catch (ArgumentException) { return true; }
        catch (System.ComponentModel.Win32Exception) { return !ProcessSnapshot.Take().TryGetValue(claim.ProcessId, out var listed) || !Started(claim, listed.CreationTimeFileTimeUtc); }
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
                try
                {
                    current = ProcessTarget.ParseMask(mask);
                    if (recorded.ValueKind == JsonValueKind.String && recorded.GetString() is { } saved && saved.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
                        return current == ProcessTarget.ParseMask(saved);
                }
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
        if (value.ValueKind != JsonValueKind.String) return null;
        var text = value.GetString();
        if (names is null) return int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out var level) ? level : null;
        if (string.Equals(text, "Idle", StringComparison.OrdinalIgnoreCase) && names[0] == "VeryLow") return 0;
        var index = Array.FindIndex(names, name => string.Equals(name, text, StringComparison.OrdinalIgnoreCase));
        return index >= 0 ? index : null;
    }

    private static object? SnapshotData(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Object => value.EnumerateObject().ToDictionary(item => item.Name, item => SnapshotData(item.Value)),
        JsonValueKind.Array => value.EnumerateArray().Select(SnapshotData).ToArray(),
        JsonValueKind.String => value.GetString(),
        JsonValueKind.Number when value.TryGetInt32(out var small) => small,
        JsonValueKind.Number when value.TryGetInt64(out var number) => number,
        JsonValueKind.True or JsonValueKind.False => value.GetBoolean(),
        JsonValueKind.Null => null,
        _ => value,
    };

    private static string Control(string field) => field switch { "cpuPriority" => "priorityClass", "affinity" => "affinityMask", _ => field };

    internal static void ValidateRelease(string field, ReleasedClaim release)
    {
        if (release is null || release.Feature is not ("Game priority" or "Background priorities" or "Background limits") ||
            release.Record?.Split('|') is not [var session, var stamp] || ClaimSnapshot.Time(stamp) is null ||
            release.Feature != "Background priorities" && string.IsNullOrWhiteSpace(session) || !ClaimSnapshot.Value(Control(field), SnapshotData(release.Original)))
            throw new InvalidDataException("Invalid release record for " + field + ".");
    }

    private static void ApplyOnce(Evidence evidence, IEnumerable<string> journals)
    {
        if (!evidence.Wants(ProcessTarget.ControlNames)) return;
        foreach (var path in journals)
        {
            using var document = Open(path, "Apply once", ProcessTarget.ControlNames, evidence);
            if (document is null) continue;
            ProcessControlJournal journal;
            try { journal = ProcessControlEngine.ReadJournal(Shown(path, evidence.DataRoot), document.RootElement); }
            catch (InvalidDataException error)
            {
                evidence.Doubts.Add(new("Apply once", path, error.InnerException?.Message ?? error.Message, ProcessTarget.ControlNames, GovernorDoubt.NotComplete));
                continue;
            }
            if (journal.Status is "restored" or "expired") continue;
            var changed = journal.Changes.Where(change => change.Status is "applyIntent" or "applied" or "restoreIntent" ||
                journal.Status == "applying" && change.Status == "pending").Select(change => change.Name).ToArray();
            if (changed.Length == 0) continue;
            var identity = journal.Preview.Identity;
            evidence.Claims.Add(new("Apply once", identity.ProcessId, long.Parse(identity.CreationTimeFileTimeUtc, CultureInfo.InvariantCulture),
                identity.ExecutablePath, null, changed, Journal: path, Changes: journal.Changes));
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
            if (CpuClaim(root) is not { } claim)
                evidence.Doubts.Add(new("CPU selection", path, "it is not a complete CPU selection record", CpuFields, GovernorDoubt.NotComplete));
            else if (Text(root, "status") != "restored") evidence.Claims.Add(claim);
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
            var current = restorable == JsonValueKind.True || Text(state, "status") == "running" || Text(state, "sessionStatus") == "running";
            foreach (var active in Items(state, "activeRestraints"))
            {
                Snapshot(Child(active, "snapshot") ?? active, feature, sessionPath, evidence, sessionId, current);
            }
            if (!current) continue;
            var backupPath = Path.Combine(directory, "backup.json");
            if (Linked(directory, backupPath, feature, evidence)) continue;
            using var backup = Open(backupPath, feature, OriginalFields, evidence);
            if (backup is null)
            {
                if (restorable == JsonValueKind.True && !evidence.Doubts.Any(doubt => doubt.Path == backupPath) && Directory.Exists(directory))
                    evidence.Doubts.Add(new(feature, backupPath, "the session backup is missing", OriginalFields, GovernorDoubt.NoSnapshot));
                continue;
            }
            if (Child(backup.RootElement, "snapshots") is not { ValueKind: JsonValueKind.Array } || Text(backup.RootElement, "sessionId") != sessionId)
            {
                evidence.Doubts.Add(new(feature, backupPath, "the session backup is incomplete", OriginalFields, GovernorDoubt.NoSnapshot));
                continue;
            }
            foreach (var snapshot in Items(backup.RootElement, "snapshots")) Snapshot(snapshot, feature, backupPath, evidence, sessionId);
        }
    }

    private static void Snapshot(JsonElement snapshot, string feature, string path, Evidence evidence, string? sessionId = null, bool current = true)
    {
        try { ClaimSnapshot.Validate(SnapshotData(snapshot) as Dictionary<string, object?>, sessionId); }
        catch (Exception error) when (error is InvalidDataException or ArgumentException)
        {
            evidence.Doubts.Add(new(feature, path, error.Message, OriginalFields, GovernorDoubt.NotSnapshot));
            return;
        }
        if (!current) return;
        var checks = new List<Check>();
        if ((Child(snapshot, "controlChanges") ?? Child(snapshot, "appliedControls")) is { } controls)
        {
            foreach (var change in controls.EnumerateArray())
            {
                if (Child(change, "blocked")?.ValueKind == JsonValueKind.True) continue;
                var field = change.GetProperty("control").GetString() switch { "priorityClass" => "cpuPriority", "affinityMask" => "affinity", var control => control! };
                var proposed = Child(change, "proposedValue") ?? Applied(snapshot, field);
                checks.Add(new(field, Original(snapshot, field), proposed?.Clone()));
            }
        }
        else
        {
            foreach (var field in OriginalFields)
                if (Original(snapshot, field) is { } original) checks.Add(new(field, original, Applied(snapshot, field)));
        }
        if (checks.Count == 0) return;
        var name = Text(snapshot, "processName");
        if (!string.IsNullOrWhiteSpace(name) && !name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name += ".exe";
        var stamp = Text(snapshot, "capturedAtUtc");
        var started = ClaimSnapshot.Time(Text(snapshot, "processStartTimeUtc"));
        var record = (Text(snapshot, "sessionId") ?? sessionId ?? "") + "|" + stamp;
        evidence.Claims.Add(new(feature, snapshot.GetProperty("processId").GetInt32(), started?.ToFileTimeUtc(), Text(snapshot, "executablePath"),
            name, checks.Select(check => check.Field).ToArray(), checks.ToArray(), Record: record, Captured: ClaimSnapshot.Time(stamp)));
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

    private static Claim? CpuClaim(JsonElement root)
    {
        if (Text(root, "kind") != "cpu-set-journal" || Number(root, "schemaVersion") != 1 ||
            Text(root, "status") is not ("apply-intent" or "applied" or "restore-intent" or "needs-reconciliation" or "restored") ||
            Text(root, "reviewSha256") is not { Length: 64 } hash || !hash.All(Uri.IsHexDigit) ||
            ClaimSnapshot.Time(Text(root, "updatedAtUtc")) is null ||
            Child(root, "preview") is not { } preview || Number(preview, "schemaVersion") != 1 || Text(preview, "kind") != "cpu-set-preview" ||
            !Guid.TryParseExact(Text(preview, "operationId"), "N", out _) || ClaimSnapshot.Time(Text(preview, "createdAtUtc")) is null ||
            Child(preview, "owner") is not { } owner || string.IsNullOrWhiteSpace(Text(owner, "machine")) || string.IsNullOrWhiteSpace(Text(owner, "userSid")) ||
            Child(preview, "identity") is not { } identity || Number(identity, "processId") is not > 0 ||
            !long.TryParse(Text(identity, "creationTimeFileTimeUtc"), NumberStyles.None, CultureInfo.InvariantCulture, out var created) ||
            created <= 0 || created > DateTime.MaxValue.ToFileTimeUtc() ||
            Text(identity, "executablePath") is not { } path || !Path.IsPathFullyQualified(path)) return null;
        foreach (var ids in new[] { Child(preview, "originalCpuSetIds"), Child(preview, "desiredCpuSetIds"), Child(root, "observedCpuSetIds") })
        {
            if (ids is not { ValueKind: JsonValueKind.Array } list) return null;
            var seen = new HashSet<uint>();
            foreach (var id in list.EnumerateArray())
                if (id.ValueKind != JsonValueKind.Number || !id.TryGetUInt32(out var number) || !seen.Add(number)) return null;
        }
        return new("CPU selection", identity.GetProperty("processId").GetInt32(), created, path, null, CpuFields);
    }

    private static bool Matches(SavedProcessRule rule, Claim claim)
    {
        if (rule.MatchMode != "filename" && !string.IsNullOrWhiteSpace(claim.ExecutablePath)) return ProcessPolicyStore.Matches(rule, claim.ExecutablePath);
        return string.Equals(Path.GetFileName(rule.ExecutablePath), FileName(claim), StringComparison.OrdinalIgnoreCase);
    }

    private static bool Running(Claim claim, Dictionary<int, SnapshotProcess> running) =>
        running.TryGetValue(claim.ProcessId, out var live) && Started(claim, live.CreationTimeFileTimeUtc);

    private static string FileName(Claim claim) => string.IsNullOrWhiteSpace(claim.ExecutablePath) ? claim.ImageName ?? "this app" : Path.GetFileName(claim.ExecutablePath);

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
            paths.AddRange(Directories(games).SelectMany(game => Directories(game)).Select(field => Path.Combine(field, "journal.json")));
        }
        return paths;
    }

    private static bool Linked(string directory, string path, string feature, Evidence evidence)
    {
        FileAttributes folder;
        try { folder = File.GetAttributes(directory); }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { return true; }
        FileAttributes file;
        try { file = File.GetAttributes(path); }
        catch (FileNotFoundException) { return false; }
        catch (DirectoryNotFoundException) { return true; }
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
                try { return JsonDocument.Parse(OperationFiles.ReadBytes<JsonElement>(path)); }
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
        _ => null,
    };

    private static IEnumerable<JsonElement> Items(JsonElement element, string name) => Child(element, name) switch
    {
        { ValueKind: JsonValueKind.Array } value => value.EnumerateArray().ToArray(),
        { ValueKind: JsonValueKind.Object } value => new[] { value },
        _ => Array.Empty<JsonElement>(),
    };

}
