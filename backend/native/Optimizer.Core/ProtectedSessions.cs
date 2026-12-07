#nullable enable
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace RooIndustries.Optimizer;

public sealed record ProtectedSessionPreview
{
    public required int SchemaVersion { get; init; }
    public required string OperationId { get; init; }
    public required OperationOwner Owner { get; init; }
    public required RunningProcess Launcher { get; init; }
    public required string LauncherHash { get; init; }
    public required string GamePath { get; init; }
    public required string GameHash { get; init; }
    public required long GameLength { get; init; }
    public required DateTime GameModifiedAtUtc { get; init; }
    public required string TopologyHash { get; init; }
    public required AffinityState OriginalAffinity { get; init; }
    public required Dictionary<string, JsonElement> Controls { get; init; }
    public required LaunchPrioritySnapshot OriginalLaunchSettings { get; init; }
    public required ProcessControlPreview? LauncherChanges { get; init; }
    public required bool AcceptLauncherScope { get; init; }
}
public sealed class ProtectedFieldState
{
    public required string Name { get; init; }
    public required string Route { get; init; }
    public required string Status { get; set; }
    public ControlRead? Observed { get; set; }
    public string? JournalPath { get; set; }
    public string? PreviewHash { get; set; }
    public string? Error { get; set; }
    public int Reapplications { get; set; }
}
public sealed class ProtectedGameState
{
    public required RunningProcess Identity { get; init; }
    public required List<ProtectedFieldState> Fields { get; init; }
    public bool Exited { get; set; }
}
public sealed class ProtectedSessionState
{
    public required int SchemaVersion { get; init; }
    public required ProtectedSessionPreview Preview { get; init; }
    public required string PreviewPath { get; init; }
    public required string ReviewHash { get; init; }
    public required RunningProcess Host { get; init; }
    public required string Status { get; set; }
    public required string RegistryStatus { get; set; }
    public required string JobStatus { get; set; }
    public required AffinityState DesiredAffinity { get; set; }
    public required string? LauncherJournal { get; set; }
    public required List<ProtectedGameState> Games { get; init; }
    public required List<string> Errors { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public List<int>? Refused { get; set; }
    public required DateTime UpdatedAtUtc { get; set; }
}
public sealed record ProtectedSessionStatus(ProtectedSessionState? State, bool? HostRunning, string? Error)
{
    public bool Restored => HostRunning == false && Error is null && (State is null || ProtectedSessions.IsRestored(State));
}
public sealed record ProtectedSessionCommand(OperationOwner Owner, string OperationId, RunningProcess Host, string Action, AffinityState? Affinity);
public sealed record ProtectedWatchReady(OperationOwner Owner, string OperationId, RunningProcess Host, RunningProcess Watcher, bool HoldingJob);
public sealed record ProtectedSessionBoot([property: JsonRequired] string BootId);

public sealed class ProtectedSessions
{
    private readonly Func<RunningProcess, bool> _excluded;
    private string? _lastStatePath;
    private byte[]? _lastSavedState;
    public ProtectedSessions(Func<RunningProcess, bool> excluded) { _excluded = excluded; }
    private ProcessControlEngine Controls() => new(_excluded, ProcessControlEngine.UserWait);
    public static bool IsRestored(ProtectedSessionState state) => state.Status is ("stopped" or "stoppedWithErrors") &&
        state.RegistryStatus == "restored" && state.JobStatus == "cleared" &&
        state.Games.All(game => game.Fields.All(field => field.JournalPath is null || field.Status is "restored" or "expired" or "leftAsIs"));
    private static string StatePath(string root) => Path.Combine(Path.GetFullPath(root), "session.json");
    private static string CommandPath(string root) => Path.Combine(Path.GetFullPath(root), "command.json");
    private static string BootPath(string root) => Path.Combine(Path.GetFullPath(root), "boot.json");
    private static string CancelPath(string root) => Path.Combine(Path.GetFullPath(root), "start-cancelled.json");
    private static string FailurePath(string root) => Path.Combine(Path.GetFullPath(root), "worker-error.json");
    private static string RequestPath(string root) => Path.Combine(Path.GetFullPath(root), "worker-request.json");
    private static string? StartToken(string path)
    {
        try { return OperationFiles.Read<JsonElement>(path) is { ValueKind: JsonValueKind.Object } file && file.TryGetProperty("startToken", out var token) ? token.GetString() ?? "" : ""; }
        catch (Exception error) when (error is IOException or JsonException or InvalidDataException or InvalidOperationException or UnauthorizedAccessException) { return null; }
    }
    private static bool Ends(string root, string note) => StartToken(note) is { } token && token == StartToken(RequestPath(root));
    private static bool Refuses(string note, string? startToken) => File.Exists(note) && (string.IsNullOrEmpty(startToken) || StartToken(note) == startToken);
    private static string? OwnerPath(string root, string startToken) => startToken.Length == 32 && startToken.All(char.IsAsciiHexDigitLower) ? Path.Combine(root, "folder-owner." + startToken) : null;
    private static bool OwnTask(string name, ScheduledTasks.TaskDefinition task, string root, string startToken)
    {
        if (startToken.Length > 0) return task.Arguments.TrimEnd().EndsWith("?" + startToken + "\"", StringComparison.Ordinal);
        var system = Environment.SystemDirectory;
        var user = System.Security.Principal.WindowsIdentity.GetCurrent().User!.Value;
        var description = (name == StartTaskName(root) ? "Roo Industries protected game session | " : BrandCompatibility.LegacyGameTaskDescription) + user + " | ";
        return task.Actions == 1 && task.Command.Equals(Path.Combine(system, "conhost.exe"), StringComparison.OrdinalIgnoreCase) &&
            task.Arguments.StartsWith("--headless \"" + Path.Combine(system, "cmd.exe") + "\" /d /e:on /v:off /c set \"SystemRoot=", StringComparison.OrdinalIgnoreCase) &&
            task.Arguments.TrimEnd().EndsWith("\\session\\RooIndustries.SessionHost.exe?run?" + RequestPath(root) + "\"", StringComparison.OrdinalIgnoreCase) &&
            task.UserSid == user && task.RunLevel == "HighestAvailable" &&
            task.Description.StartsWith(description, StringComparison.Ordinal) && task.Description[description.Length..].Equals(root, StringComparison.OrdinalIgnoreCase);
    }
    public static string StartTaskName(string root) => "Roo Industries Protected Session " + TaskSuffix(root);
    private static string TaskSuffix(string root) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(root).ToLowerInvariant())))[..16];
    // A start can still change something only while its sign-in task can run a worker for it. A request whose task is gone, with nothing saved,
    // is a start that ended early: Start or its worker stopped before saving anything, or an earlier version left it behind.
    private static bool Starting(string root)
    {
        if (!File.Exists(RequestPath(root)) || Ends(root, CancelPath(root)) || Ends(root, FailurePath(root))) return false;
        return ScheduledTasks.Registered(StartTaskName(root)) is not false || ScheduledTasks.Registered(BrandCompatibility.LegacyGameTaskPrefix + TaskSuffix(root)) is not false;
    }
    private static JsonElement Value<T>(T value) => JsonSerializer.SerializeToElement(value, OperationFiles.Json);
    private static readonly string[] StartupFields = ["cpuPriority", "ioPriority", "memoryPriority"];
    private static readonly string[] NativeFields = ["gpuPriority", "executionQoS", "priorityBoost"];
    internal static bool RuntimeIo(string name, JsonElement value) => name == "ioPriority" && value.GetInt32() > LaunchPriorities.MaxIoPriority;
    private static bool Launched(string name, JsonElement value) => name is "cpuPriority" or "memoryPriority" || name == "ioPriority" && !RuntimeIo(name, value);
    private static string Route(string name, JsonElement value) => name == "affinity" ? "job" : Launched(name, value) ? "launch" : "native";
    private static Dictionary<string, JsonElement> LaunchControls(Dictionary<string, JsonElement> controls) => controls.Where(pair => pair.Key != "ioPriority" || Launched(pair.Key, pair.Value)).ToDictionary(pair => pair.Key, pair => pair.Value);
    private static Dictionary<string, JsonElement> LauncherDefaults(Dictionary<string, JsonElement> controls) => controls.Where(pair => pair.Key is "ioPriority" or "memoryPriority" && Launched(pair.Key, pair.Value)).ToDictionary(pair => pair.Key, pair => pair.Value);
    private static bool RetainHandles(ProtectedSessionPreview plan) =>
        (plan.Controls.ContainsKey("gpuPriority") || plan.Controls.TryGetValue("ioPriority", out var io) && !Launched("ioPriority", io)) && LaunchGpuHandles.Supported;

    public const string LauncherClosed = "The launcher you picked has closed. Open it again, press Refresh and choose it under Launcher.";
    public const string LauncherIsGame = "Choose the launcher that starts the game, such as Steam or Battle.net, not the game itself.";
    public static string GameRunning(string gamePath) => "Close " + Path.GetFileName(gamePath) + " first. Set up the session while the game is closed, press Start, then start the game from its launcher.";

    public ProtectedSessionPreview Preview(int launcherId, string gamePath, Dictionary<string, JsonElement> desired, bool acceptLauncherScope)
    {
        if (!acceptLauncherScope) throw new InvalidDataException("Review the scope: job limits and launcher defaults also affect other new launcher descendants.");
        gamePath = GameFile(gamePath);
        ValidateControls(desired);
        ProcessTarget launcher;
        try { launcher = new ProcessTarget(launcherId); }
        catch (Exception error) when (error is ProcessEndedException || error is RooIndustries.Optimization.CpuSets.NativeFailure { Api: "OpenProcess", NativeErrorCode: 87 })
        {
            throw new InvalidOperationException(LauncherClosed);
        }
        using var launcherTarget = launcher;
        RunningProcess identity;
        try { identity = launcher.Identity(); }
        catch (ProcessEndedException) { throw new InvalidOperationException(LauncherClosed); }
        if (string.Equals(Path.GetFileName(identity.ExecutablePath), Path.GetFileName(gamePath), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException(LauncherIsGame);
        if (_excluded(identity) || _excluded(new(launcherId, identity.CreationTimeFileTimeUtc, gamePath))) throw new InvalidOperationException("An application is excluded by the protection policy.");
        launcher.RequireUnprotected();
        if (launcher.UserSid() != OperationOwner.Current().UserSid) throw new InvalidOperationException("The launcher belongs to another Windows user.");
        var topology = launcher.Topology();
        if (topology.Select(cpu => cpu.Group).Distinct().Count() != 1) throw new InvalidDataException("This job implementation requires a single processor group.");
        var originalAffinity = launcher.Read("affinity").Require().Deserialize<AffinityState>(OperationFiles.Json)!;
        var affinity = desired.TryGetValue("affinity", out var mask) ? mask.Deserialize<AffinityState>(OperationFiles.Json)! : originalAffinity;
        ValidateAffinity(affinity, originalAffinity);
        if (Processes(gamePath).Length != 0) throw new InvalidOperationException(GameRunning(gamePath));
        var launcherDesired = LauncherDefaults(desired);
        var launch = new LaunchPriorities(gamePath, LaunchControls(desired));
        return new()
        {
            SchemaVersion = 1, OperationId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(), Launcher = identity,
            LauncherHash = OperationFiles.HashFile(identity.ExecutablePath), GamePath = gamePath, GameHash = OperationFiles.HashFile(gamePath), GameLength = new FileInfo(gamePath).Length, GameModifiedAtUtc = File.GetLastWriteTimeUtc(gamePath),
            TopologyHash = CpuSelection.Fingerprint(topology), OriginalAffinity = originalAffinity, Controls = new(desired),
            OriginalLaunchSettings = launch.Read(), LauncherChanges = launcherDesired.Count == 0 ? null : Controls().Preview(launcherId, launcherDesired), AcceptLauncherScope = true,
        };
    }

    public static string GameFile(string gamePath)
    {
        if (!Path.IsPathFullyQualified(gamePath) || !gamePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Select an installed game executable.");
        string? resolved; var link = false;
        try
        {
            using var file = NativeFiles.OpenTarget(gamePath);
            var final = NativeFiles.FinalPath(file);
            resolved = final is null ? NativeFiles.NetworkPath(file, gamePath) : NativeFiles.Plain(final);
            if (resolved is not null)
            {
                if (NativeFiles.Info(file).IsDirectory) throw new InvalidDataException("Select an installed game executable.");
                link = new FileInfo(gamePath).LinkTarget is not null;
                // A network name doesn't follow a link to another file.
                if (link && final is null) resolved = null;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw new InvalidDataException("Select an installed game executable.", error); }
        if (resolved is null)
            throw new InvalidDataException("Windows can't tell where " + Path.GetFileName(gamePath) + " is really stored, so a session couldn't recognize the game when it starts. Pick the game from the drive or folder it's installed in.");
        if (!resolved.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Select an installed game executable.");
        if (link && !string.Equals(Path.GetFileName(resolved), Path.GetFileName(gamePath), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException(Path.GetFileName(gamePath) + " is a shortcut to " + Path.GetFileName(resolved) + ". Pick " + Path.GetFileName(resolved) + " itself.");
        return resolved;
    }

    internal static void ValidateControls(Dictionary<string, JsonElement> desired)
    {
        if (desired.Count == 0 || desired.Keys.Any(name => !StartupFields.Concat(NativeFields).Append("affinity").Contains(name)))
            throw new InvalidDataException("Select supported protected-session controls.");
        foreach (var pair in desired) ProcessControlEngine.ValidateValue(pair.Key, pair.Value);
        if (desired.TryGetValue("gpuPriority", out var gpu) && gpu.GetInt32() == 5) throw new InvalidDataException("Real-time GPU priority is not supported by this session.");
        LaunchPriorities.Values(LaunchControls(desired));
    }

    public ProtectedSessionPreview Check(string path, string hash)
    {
        var plan = OperationFiles.Read<ProtectedSessionPreview>(path, hash); VerifyLaunch(plan); return plan;
    }

    public static string? ProfileMismatch(ProtectedSessionPreview saved, ProtectedSessionPreview fresh)
    {
        static bool Same(Dictionary<string, JsonElement> left, Dictionary<string, JsonElement> right)
            => left.Count == right.Count && left.All(pair => right.TryGetValue(pair.Key, out var other) && ProcessTarget.Equivalent(pair.Key, pair.Value, other));
        if (fresh.SchemaVersion != saved.SchemaVersion || fresh.Owner != saved.Owner) return "It was set up by another Windows account.";
        if (!string.Equals(fresh.Launcher.ExecutablePath, saved.Launcher.ExecutablePath, StringComparison.OrdinalIgnoreCase) || fresh.LauncherHash != saved.LauncherHash)
            return "The launcher was updated or changed since you saved these settings.";
        if (!string.Equals(NativeFiles.Plain(fresh.GamePath), NativeFiles.Plain(saved.GamePath), StringComparison.OrdinalIgnoreCase))
            return "These settings were saved for " + saved.GamePath + ", but Windows now finds the game at " + fresh.GamePath + ".";
        if (fresh.GameHash != saved.GameHash || fresh.GameLength != saved.GameLength || fresh.GameModifiedAtUtc != saved.GameModifiedAtUtc)
            return "The game changed since you saved these settings.";
        if (fresh.TopologyHash != saved.TopologyHash || !ProcessTarget.Equivalent("affinity", Value(fresh.OriginalAffinity), Value(saved.OriginalAffinity)))
            return "The CPU or the launcher's cores changed since you saved these settings.";
        if (!fresh.AcceptLauncherScope || !saved.AcceptLauncherScope || !Same(fresh.Controls, saved.Controls)) return "The requested settings differ from the saved ones.";
        var launch = fresh.OriginalLaunchSettings; var original = saved.OriginalLaunchSettings;
        if (launch.ImageKeyExisted != original.ImageKeyExisted || launch.OptionsKeyExisted != original.OptionsKeyExisted || launch.Values.Count != original.Values.Count ||
            launch.Values.Any(pair => !original.Values.TryGetValue(pair.Key, out var value) || value != pair.Value))
            return "Another program changed this game's launch priorities since you saved these settings.";
        if ((fresh.LauncherChanges is null) != (saved.LauncherChanges is null)) return "The launcher's I/O or memory defaults changed since you saved these settings.";
        if (fresh.LauncherChanges is { } now && saved.LauncherChanges is { } then && (!Same(now.Desired, then.Desired) || now.Original.Count != then.Original.Count ||
            now.Original.Any(pair => !then.Original.TryGetValue(pair.Key, out var before) || !pair.Value.Known || !before.Known || !ProcessTarget.Equivalent(pair.Key, pair.Value.Require(), before.Require()))))
            return "The launcher's I/O or memory defaults changed since you saved these settings.";
        return null;
    }
    public ProtectedSessionStatus Status(string root)
    {
        if (!File.Exists(StatePath(root))) return new(null, Starting(root), null);
        var state = ReadState(root);
        try { var alive = Alive(state.Host); return new(state, alive, !alive && !IsRestored(state) ? "The worker exited; saved state requires recovery." : alive && DateTime.UtcNow - state.UpdatedAtUtc > TimeSpan.FromSeconds(15) ? "The worker heartbeat is stale." : null); }
        catch (Exception error) { return new(state, null, error.Message); }
    }
    public void Command(string root, string action, AffinityState? affinity = null, string? startToken = null)
    {
        if (action is not ("stop" or "affinity")) throw new InvalidDataException("Unknown session command.");
        var status = Status(root);
        if (status.HostRunning != true) throw new InvalidOperationException(status.Error ?? "The session worker is not running. Recover its saved state before starting again.");
        if (status.State is null) throw new InvalidOperationException("The session is still starting. Try again in a moment.");
        if (action == "affinity" && !status.State!.Preview.Controls.ContainsKey("affinity")) throw new InvalidDataException("Affinity was not part of the reviewed session.");
        if (action == "affinity") ValidateAffinity(affinity ?? throw new InvalidDataException("Select an affinity."), status.State!.Preview.OriginalAffinity);
        using var lease = OperationFiles.Lock(CommandPath(root));
        if (File.Exists(CommandPath(root))) throw new InvalidOperationException("A session command is still pending.");
        if (startToken is not null && StartToken(RequestPath(root)) != startToken) throw new InvalidOperationException("A newer start replaced this session before this action reached it, so the newer one was left as it is.");
        OperationFiles.Write(CommandPath(root), new ProtectedSessionCommand(OperationOwner.Current(), status.State!.Preview.OperationId, status.State.Host, action, affinity));
    }

    public ProtectedSessionState Run(string previewPath, string reviewHash, string root, Action<string, string> startWatch, CancellationToken cancellation, TimeSpan? duration = null, string? startToken = null)
    {
        cancellation.ThrowIfCancellationRequested();
        if (duration < TimeSpan.Zero) throw new InvalidDataException("Session duration cannot be negative.");
        root = Path.GetFullPath(root); previewPath = Path.GetFullPath(previewPath);
        using var lease = OperationFiles.Lock(Path.Combine(root, "worker"));
        if (File.Exists(StatePath(root))) throw new InvalidOperationException("Use a new session directory; recover the previous session before rearming.");
        if (Refuses(CancelPath(root), startToken)) throw new InvalidOperationException("This start was cancelled before it changed anything.");
        if (Refuses(FailurePath(root), startToken)) throw new InvalidOperationException("This start already stopped before it changed anything.");
        if (startToken is not null && StartToken(RequestPath(root)) != startToken) throw new InvalidOperationException("A newer start replaced this one before it changed anything.");
        var plan = OperationFiles.Read<ProtectedSessionPreview>(previewPath, reviewHash); ValidatePlan(plan);
        var governor = new ProcessPolicyStore(ProcessPolicyStore.RootFor(root));
        using var gate = ProcessPolicyStore.Gate();
        governor.RequireUnownedLaunch(plan.GamePath, plan.Controls.Keys);
        governor.RequireUnowned(plan.Launcher.ExecutablePath, plan.Controls.Keys);
#if GOVERNOR_TEST_HOOKS
        var gatePauseFile = Path.Combine(root, "gate-pause.request");
        if (File.Exists(gatePauseFile) && int.TryParse(File.ReadAllText(gatePauseFile), out var gatePause) && gatePause > 0)
        {
            TestStorage.Data(Path.Combine(root, "gate-paused"));
            File.WriteAllText(Path.Combine(root, "gate-paused"), "");
            Thread.Sleep(Math.Min(gatePause, 10000));
        }
#endif
        using var launcherLease = OperationFiles.Lock(Path.Combine(OperationsFolder.ContainingRoot(root), BrandCompatibility.LauncherLeasePrefix + plan.Launcher.ProcessId + "-" + plan.Launcher.CreationTimeFileTimeUtc));
        using var imageLease = ImageMutex(plan.GamePath);
        AcquireImage(imageLease, recovering: false);
        try
        {
            VerifyLaunch(plan);
            var authority = Path.Combine(root, "reviewed-preview.json");
            if (!string.Equals(previewPath, authority, StringComparison.OrdinalIgnoreCase))
            {
                var reviewedBytes = OperationFiles.ReadAllBytes(previewPath);
                if (!string.Equals(OperationFiles.Hash(reviewedBytes), reviewHash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The reviewed preview changed before it could be retained.");
#if GOVERNOR_TEST_HOOKS
                TestStorage.Data(authority);
#endif
                using var retained = new FileStream(authority, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                retained.Write(reviewedBytes); retained.Flush(flushToDisk: true);
            }
            previewPath = authority;
            using var self = new ProcessTarget(Environment.ProcessId);
            var state = new ProtectedSessionState
            {
                SchemaVersion = 1, Preview = plan, PreviewPath = previewPath, ReviewHash = reviewHash, Host = self.Identity(), Status = "starting",
                RegistryStatus = "pending", JobStatus = "pending", DesiredAffinity = plan.Controls.TryGetValue("affinity", out var mask) ? mask.Deserialize<AffinityState>(OperationFiles.Json)! : plan.OriginalAffinity,
                LauncherJournal = null, Games = [], Errors = [], UpdatedAtUtc = DateTime.UtcNow,
            };
            if (ProcessPolicyHost.BootId() is { } bootId) OperationFiles.Write(BootPath(root), new ProtectedSessionBoot(bootId));
            Save(root, state);
            gate.Dispose();
            ProcessJob? job = null;
            LaunchGpuHandles? gpuHandles = null;
            try
            {
                var retainHandles = RetainHandles(plan);
                startWatch(root, plan.OperationId);
                AwaitWatch(root, state, false);
                job = ProcessJob.Create(plan.OperationId);
                state.JobStatus = "created"; Save(root, state);
                AwaitWatch(root, state, true);
                VerifyLaunch(plan);
                if (retainHandles)
                {
                    var watcher = OperationFiles.Read<ProtectedWatchReady>(Path.Combine(root, "watch.json"));
                    gpuHandles = new(root, state, watcher.Watcher);
                    gpuHandles.Start(job);
                }
                state.JobStatus = "attachIntent"; Save(root, state);
                job.Attach(plan.Launcher);
                job.SetAffinity(ProcessTarget.ParseMask(state.DesiredAffinity.Mask)); state.JobStatus = "applied"; Save(root, state);
                if (plan.LauncherChanges is { } launcherPlan)
                {
                    var path = Path.Combine(root, "launcher-preview.json"); OperationFiles.Write(path, launcherPlan);
                    state.LauncherJournal = Path.Combine(root, "launcher-journal.json"); Save(root, state);
                    var result = Controls().Apply(path, OperationFiles.HashFile(path), state.LauncherJournal);
                    if (result.Status != "applied") throw new InvalidOperationException("Launcher defaults were not applied: " + JsonSerializer.Serialize(result.Changes, OperationFiles.Json));
                }
                state.RegistryStatus = "applyIntent"; Save(root, state);
                var launch = new LaunchPriorities(plan.GamePath, LaunchControls(plan.Controls));
                launch.Apply(plan.OriginalLaunchSettings); state.RegistryStatus = "applied"; Save(root, state);
                var clock = Stopwatch.StartNew();
                while (!cancellation.IsCancellationRequested && (duration is null || clock.Elapsed < duration))
                {
                    if (!Alive(plan.Launcher)) break;
                    CheckWatch(root, state);
                    gpuHandles?.Check();
                    if (ReadCommand(root, state, job)) break;
                    launch.VerifyApplied();
                    MaintainLauncher(state);
                    if (job.ReadAffinity() != ProcessTarget.ParseMask(state.DesiredAffinity.Mask)) throw new InvalidOperationException("The job affinity changed outside this session.");
                    var gameFile = new FileInfo(plan.GamePath);
                    if (!gameFile.Exists || gameFile.Length != plan.GameLength || gameFile.LastWriteTimeUtc != plan.GameModifiedAtUtc) throw new InvalidOperationException("The game binary changed; review its updated launch settings.");
                    ObserveGames(root, state, job, gpuHandles);
                    state.Status = state.Games.All(game => game.Exited) ? "armed" : state.Games.Where(game => !game.Exited).All(game => game.Fields.All(field => field.Status == "applied")) ? "active" : "partial";
                    Save(root, state);
                    cancellation.WaitHandle.WaitOne(2000);
                }
            }
            catch (Exception error) { state.Errors.Add(error.Message); Save(root, state); }
            finally
            {
                try { Release(root, state, job, gpuHandles); }
                finally { gpuHandles?.Dispose(); job?.Dispose(); File.Delete(CommandPath(root)); }
            }
            return state;
        }
        finally { imageLease.ReleaseMutex(); }
    }

    public (bool Cancelled, bool Replaced) CancelStart(string root, string startToken)
    {
        if (File.Exists(StatePath(root))) return (false, false);
        FileStream lease;
        try { lease = OperationFiles.Lock(Path.Combine(Path.GetFullPath(root), "worker")); }
        catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { return (false, false); }
        using (lease)
        {
            if (File.Exists(StatePath(root))) return (false, false);
            if (StartToken(RequestPath(root)) != startToken) return (false, true);
            OperationFiles.Write(CancelPath(root), new { atUtc = DateTime.UtcNow, startToken });
            return (true, false);
        }
    }

    public static bool RecordFailure(string root, string startToken, object note)
    {
        FileStream lease;
        try { lease = OperationFiles.Lock(Path.Combine(Path.GetFullPath(root), "worker")); }
        catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { return false; }
        using (lease)
        {
            if (StartToken(RequestPath(root)) != startToken) return false;
            OperationFiles.Write(FailurePath(root), note);
            return true;
        }
    }

    public static bool RemoveStart(string root, string startToken, bool ended, bool files = false, bool orphan = false)
    {
        root = Path.GetFullPath(root);
        var made = orphan && !Directory.Exists(root) ? MakeExclusive(root) : [];
        if (!Directory.Exists(root)) return false;
        FileStream lease;
        try { lease = OperationFiles.Lock(Path.Combine(root, "worker")); }
        catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { return false; }
        using (lease)
        {
            if (ended && File.Exists(StatePath(root))) return false;
            var found = new[] { StartTaskName(root), BrandCompatibility.LegacyGameTaskPrefix + TaskSuffix(root) }.Select(name => (name, task: ScheduledTasks.Definition(name))).Where(item => item.task is not null).ToArray();
            var tasks = found.Length == 1 && OwnTask(found[0].name, found[0].task!, root, startToken) ? new[] { found[0].name } : [];
            var notes = files && startToken.Length > 0 ? new[] { RequestPath(root), FailurePath(root) }.Where(path => StartToken(path) == startToken).ToArray() : [];
#if GOVERNOR_TEST_HOOKS
            var pauseFile = Path.Combine(root, "remove-pause.request");
            if (File.Exists(pauseFile))
            {
                File.WriteAllText(TestStorage.Data(Path.Combine(root, "remove-paused")), "");
                for (var wait = Stopwatch.StartNew(); !File.Exists(Path.Combine(root, "remove-resume")) && wait.Elapsed.TotalSeconds < 60;) Thread.Sleep(50);
            }
#endif
            foreach (var name in tasks) ScheduledTasks.Delete(name);
            foreach (var path in notes) File.Delete(path);
            var kept = found.Length > tasks.Length;
            var owner = OwnerPath(root, startToken);
            if (made.Count == 0 && !File.Exists(owner)) return !kept;
            if (Directory.EnumerateFileSystemEntries(root).Select(Path.GetFileName).Any(name => !name!.Equals("worker.lock", StringComparison.OrdinalIgnoreCase) && name != Path.GetFileName(owner))) return false;
            if (owner is not null) File.Delete(owner);
            NativeFiles.DeleteHandle(lease.SafeFileHandle);
            foreach (var directory in made.Count == 0 ? [root] : made) Directory.Delete(directory);
            return !kept;
        }
    }

    public static (bool Removed, string? Note) RemoveRestored(string root, string startToken)
    {
        root = Path.GetFullPath(root);
        if (!Directory.Exists(root)) return (true, null);
        FileStream lease;
        try { lease = OperationFiles.Lock(Path.Combine(root, "worker")); }
        catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { return (false, null); }
        using (lease)
        {
            var own = StartToken(RequestPath(root));
            var same = startToken.Length > 0
                ? own is { Length: > 0 } ? own == startToken : File.Exists(OwnerPath(root, startToken))
                : (own == "" || !File.Exists(RequestPath(root))) && !Directory.EnumerateFiles(root, "folder-owner.*").Any();
            if (!same) return (false, "A newer start replaced this session before it could be removed, so it was kept.");
            if (!File.Exists(StatePath(root))) return (false, null);
            var state = ReadState(root);
            if (!IsRestored(state) || Alive(state.Host)) return (false, null);
            if (ScheduledTasks.Registered(StartTaskName(root)) is not false || ScheduledTasks.Registered(BrandCompatibility.LegacyGameTaskPrefix + TaskSuffix(root)) is not false) return (false, null);
            var files = Directory.EnumerateFileSystemEntries(root).Where(path => !Path.GetFileName(path).Equals("worker.lock", StringComparison.OrdinalIgnoreCase)).ToArray();
            if (files.Any(Directory.Exists)) return (false, null);
            foreach (var path in files) File.Delete(path);
            NativeFiles.DeleteHandle(lease.SafeFileHandle);
            Directory.Delete(root);
            return (true, null);
        }
    }

    private static List<string> MakeExclusive(string root)
    {
        var missing = new List<string>();
        for (var directory = root; directory is not null && !Directory.Exists(directory); directory = Path.GetDirectoryName(directory)) missing.Insert(0, directory);
        var made = new List<string>();
        foreach (var directory in missing)
        {
            var draft = directory + "." + Guid.NewGuid().ToString("N");
            Directory.CreateDirectory(draft);
            try { Directory.Move(draft, directory); made.Insert(0, directory); }
            catch (IOException) when (Directory.Exists(directory)) { Directory.Delete(draft); }
        }
        return made;
    }

    public ProtectedSessionState Recover(string root, string operationId) => Recover(root, operationId, null);

    private ProtectedSessionState Recover(string root, string operationId, LaunchGpuHandles? gpuHandles)
    {
        var initial = ReadState(root);
        if (Alive(initial.Host)) throw new InvalidOperationException("The worker is still running; request stop first.");
        using var lease = RecoveryLease(Path.Combine(Path.GetFullPath(root), "worker"));
        var state = ReadState(root);
        if (state.Preview.OperationId != operationId) throw new InvalidDataException("Recovery belongs to another session.");
        if (Alive(state.Host)) throw new InvalidOperationException("The worker is still running; request stop first.");
        if (IsRestored(state)) return state;
        using var imageLease = ImageMutex(state.Preview.GamePath);
        AcquireImage(imageLease, recovering: true);
        try
        {
            using var job = ProcessJob.Open(operationId);
            Release(root, state, job, gpuHandles);
        }
        finally { imageLease.ReleaseMutex(); }
        return state;
    }

    public void Watch(string root, string operationId)
    {
        var state = ReadState(root);
        if (state.Preview.OperationId != operationId || !Alive(state.Host)) throw new InvalidDataException("Recovery watch identity is stale.");
        using var imageReference = ImageMutex(state.Preview.GamePath);
        using var self = new ProcessTarget(Environment.ProcessId);
        var ready = new ProtectedWatchReady(OperationOwner.Current(), operationId, state.Host, self.Identity(), false);
        using var gpuHandles = RetainHandles(state.Preview) ? new LaunchGpuHandles(root, state, ready.Watcher) : null;
        OperationFiles.Write(Path.Combine(root, "watch.json"), ready);
        ProcessJob? retained = null;
        try
        {
            while (Alive(state.Host))
            {
                var current = ReadState(root);
                if (current.Preview.OperationId != operationId || current.Host != state.Host) throw new InvalidDataException("The watched session was replaced.");
                gpuHandles?.Receive();
                if (retained is null && current.JobStatus is not "pending")
                {
                    retained = ProcessJob.Open(operationId);
                    if (retained is not null) OperationFiles.Write(Path.Combine(root, "watch.json"), ready with { HoldingJob = true });
                }
                Thread.Sleep(250);
            }
            gpuHandles?.Receive();
            OperationFiles.Write(Path.Combine(root, "recovery-result.json"), Recover(root, operationId, gpuHandles));
        }
        catch (Exception error) { OperationFiles.Write(Path.Combine(root, "recovery-error.json"), new { operationId, error = error.Message }); throw; }
        finally { retained?.Dispose(); }
    }

    private static void MaintainLauncher(ProtectedSessionState state)
    {
        if (state.Preview.LauncherChanges is not { } plan) return;
        using var launcher = new ProcessTarget(plan.Identity.ProcessId, plan.Desired.Keys);
        plan.Identity.Verify(launcher.Identity());
        foreach (var pair in plan.Desired)
        {
            var actual = launcher.Read(pair.Key).Require();
            if (ProcessTarget.Equivalent(pair.Key, actual, pair.Value)) continue;
            var original = plan.Original[pair.Key].Require();
            if (!ProcessTarget.Equivalent(pair.Key, actual, original)) throw new InvalidOperationException("Launcher defaults changed to a value outside this session.");
            if (!ProcessTarget.Equivalent(pair.Key, launcher.Read(pair.Key).Require(), original)) throw new InvalidOperationException("Launcher defaults changed before reapplication.");
            launcher.Write(pair.Key, pair.Value);
            if (!ProcessTarget.Equivalent(pair.Key, launcher.Read(pair.Key).Require(), pair.Value)) throw new InvalidOperationException("Launcher priority reapplication was not verified.");
        }
    }

    private void ObserveGames(string root, ProtectedSessionState state, ProcessJob job, LaunchGpuHandles? gpuHandles)
    {
        var engine = Controls();
        foreach (var old in state.Games.Where(game => !game.Exited)) if (!Alive(old.Identity)) old.Exited = true;
        var running = Processes(state.Preview.GamePath);
        foreach (var processId in running)
        {
            try { Observe(processId); }
            catch (ProcessEndedException) { }
            catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { }
            catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 5)
            {
                if (state.Refused?.Contains(processId) != true && InJob(processId)) { (state.Refused ??= []).Add(processId); Save(root, state); }
            }
        }
        if (state.Refused is { } refused && refused.RemoveAll(id => !running.Contains(id)) > 0)
        {
            if (refused.Count == 0) state.Refused = null;
            Save(root, state);
        }
        bool InJob(int processId)
        {
            try { return job.ProcessIds().Contains(processId); }
            catch (System.ComponentModel.Win32Exception) { return false; }
        }
        void Observe(int processId)
        {
            using var target = new ProcessTarget(processId);
            var identity = ReadIdentity(target);
            if (!string.Equals(identity.ExecutablePath, state.Preview.GamePath, StringComparison.OrdinalIgnoreCase) || !job.Contains(processId)) return;
            var game = state.Games.SingleOrDefault(item => item.Identity == identity);
            if (game is null)
            {
                if (OperationFiles.HashFile(state.Preview.GamePath) != state.Preview.GameHash) throw new InvalidDataException("The launched game binary differs from the reviewed executable.");
                game = new() { Identity = identity, Fields = state.Preview.Controls.Select(pair => new ProtectedFieldState { Name = pair.Key, Route = Route(pair.Key, pair.Value), Status = "pending" }).ToList() };
                state.Games.Add(game); Save(root, state);
            }
            foreach (var field in game.Fields)
            {
                var desired = field.Name == "affinity" ? Value(state.DesiredAffinity) : state.Preview.Controls[field.Name];
                if ((field.Route == "native" || field.JournalPath is not null) && (field.Status is "unavailable" or "conflict")) continue;
                var retainedControl = field.Name == "gpuPriority" || field.Name == "ioPriority" && field.Route == "native";
                if (retainedControl && field.JournalPath is null && gpuHandles?.Refusal(identity) is { } refusal)
                {
                    field.Status = "unavailable"; field.Error = refusal; continue;
                }
                var retained = retainedControl ? gpuHandles?.Find(identity) : null;
                if (retainedControl && gpuHandles is not null && retained is null)
                {
                    field.Status = "capturing"; field.Error = null; continue;
                }
                var reader = retained ?? target;
                var controls = retained is null ? engine : engine.WithTarget(retained);
                field.Observed = reader.Read(field.Name);
                // A launch value holds until the game changes it itself, as Counter-Strike 2 does with its CPU priority a few seconds in.
                // From then on the field is kept like a native one, with the game's own value as the original to put back.
                // If that takeover is refused, the refusal stands until the game holds the saved value again.
                var held = field.Observed.Known && ProcessTarget.Equivalent(field.Name, field.Observed.Require(), desired);
                var refused = field.Status is "unavailable" or "conflict";
                if (field.Route == "job" || field.Route == "launch" && field.JournalPath is null && (held || refused || !field.Observed.Known))
                {
                    if (held) { field.Status = "applied"; field.Error = null; }
                    else if (!refused) field.Status = "notApplied";
                    continue;
                }
                try
                {
                    if (field.Name == "gpuPriority" && LaunchGpuHandles.Initializing(field.Observed, identity)) { field.Status = "initializing"; continue; }
                    if (!field.Observed.Known) { field.Status = "unavailable"; field.Error = field.Observed.Error?.Message ?? "Original value unavailable."; continue; }
                    if (field.JournalPath is null)
                    {
                        var recovery = retained is null ? "ready" : gpuHandles!.Recovery(identity, field.Observed, field.Name);
                        if (recovery == "pending") { field.Status = "awaitingRecovery"; continue; }
                        if (recovery == "unknown") { field.Status = "unavailable"; field.Error = LaunchGpuHandles.OriginalUnreadable; continue; }
                        var inherited = field.Name == "ioPriority" && ProcessTarget.Equivalent(field.Name, field.Observed.Require(), desired) ? InheritedOriginal(state, identity, target, desired) : null;
                        if (field.Name == "ioPriority" && RuntimeIo(field.Name, desired) && inherited is null) using (new PrivilegeScope("High I/O priority", "SeIncreaseBasePriorityPrivilege")) { }
                        var folder = Path.Combine(root, "games", identity.ProcessId + "-" + identity.CreationTimeFileTimeUtc, field.Name);
                        var path = Path.Combine(folder, "preview.json");
                        var preview = controls.Preview(processId, new() { [field.Name] = desired });
                        if (inherited is not null) preview = preview with { Original = new(preview.Original, StringComparer.Ordinal) { [field.Name] = inherited } };
                        identity.Verify(preview.Identity); OperationFiles.Write(path, preview);
                        var hash = OperationFiles.HashFile(path); field.PreviewHash = hash;
                        field.Status = "pending"; field.JournalPath = Path.Combine(folder, "journal.json"); Save(root, state);
                        var result = inherited is null ? controls.Apply(path, hash, field.JournalPath) : controls.Adopt(path, hash, field.JournalPath);
                        if (result.Status != "applied")
                        {
                            var failed = result.Changes.Where(change => change.Error is not null).ToArray();
                            var message = string.Join("; ", failed.Select(change => change.Error));
                            throw failed.Length != 0 && failed.All(change => change.ErrorKind == "denied") ? new UnauthorizedAccessException(message) : new InvalidOperationException(message);
                        }
                        if (field.Route == "launch") field.Reapplications++;
                    }
                    else if (!ProcessTarget.Equivalent(field.Name, field.Observed.Require(), desired))
                    {
                        var journal = OperationFiles.Read<ProcessControlJournal>(field.JournalPath);
                        var preview = OperationFiles.Read<ProcessControlPreview>(journal.PreviewPath, journal.ReviewHash);
                        identity.Verify(preview.Identity);
                        if (!ProcessTarget.Equivalent(field.Name, field.Observed.Require(), preview.Original[field.Name].Require())) throw new InvalidOperationException("The observed control differs from both the original and requested values.");
                        using var writable = retained?.Borrow([field.Name]) ?? new ProcessTarget(processId, [field.Name]); identity.Verify(writable.Identity());
                        field.Status = "reapplyIntent"; Save(root, state);
                        if (!ProcessTarget.Equivalent(field.Name, writable.Read(field.Name).Require(), preview.Original[field.Name].Require())) throw new InvalidOperationException("The control changed before reapplication.");
                        writable.Write(field.Name, desired); field.Reapplications++;
                    }
                    field.Observed = reader.Read(field.Name);
                    if (!ProcessTarget.Equivalent(field.Name, field.Observed.Require(), desired)) throw new InvalidOperationException("Native readback differs from requested priority.");
                    field.Status = "applied"; field.Error = null;
                }
                catch (Exception error) when (ProcessFailures.Refused(error))
                {
                    field.Status = "unavailable"; field.Error = error is ProcessControlBlockedException ? ProcessTarget.WriteBlocked : error.Message;
                }
                catch (Exception error) { field.Status = "conflict"; field.Error = error.Message; }
                Save(root, state);
            }
        }
    }

    private static ControlRead? InheritedOriginal(ProtectedSessionState state, RunningProcess identity, ProcessTarget target, JsonElement desired)
    {
        int parentId;
        try { parentId = target.ParentProcessId(); }
        catch (ProcessTarget.NtFailure) { return null; }
        var created = Created(identity);
        var tuned = state.Games.Where(game => game.Identity != identity && Created(game.Identity) < created)
            .Select(game => (Game: game, Original: SessionOriginal(game, desired))).Where(item => item.Original is not null).ToArray();
        if (tuned.Length == 0) return null;
        var parent = tuned.FirstOrDefault(item => item.Game.Identity.ProcessId == parentId && !Replaced(item.Game.Identity));
        if (parent.Original is not null) return parent.Original;
        return LauncherMayHave(state.Preview.Launcher, desired) ? null : tuned.MaxBy(item => Created(item.Game.Identity)).Original;
    }

    private static long Created(RunningProcess identity) => long.Parse(identity.CreationTimeFileTimeUtc, System.Globalization.CultureInfo.InvariantCulture);

    private static ControlRead? SessionOriginal(ProtectedGameState game, JsonElement desired)
    {
        var field = game.Fields.SingleOrDefault(item => item.Name == "ioPriority");
        if (field?.JournalPath is null || !OperationFiles.WriteStarted<ProcessControlJournal>(field.JournalPath)) return null;
        var journal = OperationFiles.Read<ProcessControlJournal>(field.JournalPath);
        game.Identity.Verify(journal.Preview.Identity);
        var change = journal.Changes.SingleOrDefault(item => item.Name == "ioPriority");
        return change is { Status: "applied" } && ProcessTarget.Equivalent("ioPriority", change.Desired, desired) ? ControlRead.From(change.Original) : null;
    }

    private static bool Replaced(RunningProcess identity)
    {
        try { using var live = new ProcessTarget(identity.ProcessId); return ReadIdentity(live).CreationTimeFileTimeUtc != identity.CreationTimeFileTimeUtc; }
        catch (ProcessEndedException) { return false; }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { return false; }
    }

    private static bool LauncherMayHave(RunningProcess launcher, JsonElement desired)
    {
        try
        {
            using var live = new ProcessTarget(launcher.ProcessId, readControls: ["ioPriority"]);
            if (ReadIdentity(live).CreationTimeFileTimeUtc != launcher.CreationTimeFileTimeUtc) return false;
            var read = live.Read("ioPriority");
            return !read.Known || ProcessTarget.Equivalent("ioPriority", read.Require(), desired);
        }
        catch (ProcessEndedException) { return false; }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { return false; }
        catch (Exception error) when (ProcessFailures.Refused(error)) { return true; }
    }

    private void Release(string root, ProtectedSessionState state, ProcessJob? job, LaunchGpuHandles? gpuHandles)
    {
        var engine = Controls();
        var errors = new List<string>();
        foreach (var game in state.Games)
        {
            var exited = false;
            try { game.Exited = exited = !Alive(game.Identity); }
            catch (Exception error) { errors.Add(error.Message); }
            foreach (var field in game.Fields.Where(field => field.JournalPath is not null))
                try {
                    if (!OperationFiles.WriteStarted<ProcessControlJournal>(field.JournalPath!))
                    {
                        if (exited) { field.Status = "expired"; field.Error = null; }
                        else if (field.Status is ("pending" or "conflict" or "unavailable") && field.PreviewHash is { } hash)
                        {
                            var preview = OperationFiles.Read<ProcessControlPreview>(Path.Combine(Path.GetDirectoryName(field.JournalPath!)!, "preview.json"), hash);
                            preview.Owner.Verify(); game.Identity.Verify(preview.Identity);
                            if (preview.SchemaVersion != 1 || preview.Desired.Count != 1 || !preview.Desired.TryGetValue(field.Name, out var desired) ||
                                !ProcessTarget.Equivalent(field.Name, desired, state.Preview.Controls[field.Name]) || preview.Original.Count != 1 ||
                                !preview.Original.TryGetValue(field.Name, out var original) || !original.Known)
                                throw new InvalidDataException("Native recovery belongs to another control.");
                            using var target = new ProcessTarget(game.Identity.ProcessId, readControls: [field.Name]);
                            game.Identity.Verify(target.Identity());
                            var current = target.Read(field.Name);
                            if (current.Known && ProcessTarget.Equivalent(field.Name, current.Require(), original.Require()))
                            { field.Status = "restored"; field.Observed = current; field.Error = null; }
                        }
                        continue;
                    }
                    var saved = OperationFiles.Read<ProcessControlJournal>(field.JournalPath!); game.Identity.Verify(saved.Preview.Identity);
                    if (saved.Preview.Desired.Count != 1 || !saved.Preview.Desired.TryGetValue(field.Name, out var savedDesired) || !ProcessTarget.Equivalent(field.Name, savedDesired, state.Preview.Controls[field.Name])) throw new InvalidDataException("Native recovery belongs to another control.");
                    var retained = field.Name is "gpuPriority" or "ioPriority" ? gpuHandles?.Find(game.Identity) : null;
                    var result = (retained is null ? engine : engine.WithTarget(retained)).Restore(field.JournalPath!); field.Status = result.Status;
                    var last = result.Changes.Single(change => change.Name == field.Name);
                    if (result.Status == "restored" && last.Status == "unchanged") field.Status = "leftAsIs";
                    field.Observed = last.Observed is { } observed ? ControlRead.From(observed) : null; field.Error = last.Error; if (result.Status is not ("restored" or "expired")) errors.Add("Native restoration needs reconciliation: " + field.Name); }
                catch (Exception error) { errors.Add(error.Message); }
            foreach (var field in game.Fields.Where(field => field.Route == "launch" && field.JournalPath is null)) field.Status = game.Exited ? "expired" : "restartRequired";
        }
        try
        {
            if (state.RegistryStatus is not ("pending" or "restored")) new LaunchPriorities(state.Preview.GamePath, LaunchControls(state.Preview.Controls)).Restore(state.Preview.OriginalLaunchSettings);
            state.RegistryStatus = "restored";
        }
        catch (Exception error) { errors.Add(error.Message); }
        try
        {
            if (job is not null) job.Clear(ProcessTarget.ParseMask(state.Preview.OriginalAffinity.Mask));
            else if ((state.JobStatus is "attachIntent" or "applied") && (Alive(state.Preview.Launcher) || !EarlierBoot(root, state) && LimitedGame(state))) throw new InvalidOperationException("The session job is unavailable; recovery cannot confirm its limits were cleared.");
            state.JobStatus = "cleared";
            foreach (var field in state.Games.SelectMany(game => game.Fields).Where(field => field.Route == "job")) field.Status = "released";
        }
        catch (Exception error) { errors.Add(error.Message); }
        if (state.LauncherJournal is { } journal && OperationFiles.WriteStarted<ProcessControlJournal>(journal))
            try { var result = engine.Restore(journal); if (result.Status is not ("restored" or "expired")) errors.Add("Launcher restoration needs reconciliation."); }
            catch (Exception error) { errors.Add(error.Message); }
        state.Errors = state.Errors.Concat(errors).Distinct(StringComparer.Ordinal).ToList();
        state.Status = errors.Count != 0 ? "recoveryRequired" : state.Errors.Count != 0 ? "stoppedWithErrors" : "stopped";
        if (state.Status != "recoveryRequired" && !IsRestored(state))
        {
            state.Errors.Add("A native control still needs recovery; its saved state was kept.");
            state.Status = "recoveryRequired";
        }
        Save(root, state);
    }
    private bool ReadCommand(string root, ProtectedSessionState state, ProcessJob job)
    {
        if (!File.Exists(CommandPath(root))) return false;
        using var lease = TryCommandLease(CommandPath(root));
        if (lease is null) return false;
        ProtectedSessionCommand command;
        try
        {
            command = OperationFiles.Read<ProtectedSessionCommand>(CommandPath(root)); command.Owner.Verify();
            if (command.OperationId != state.Preview.OperationId || command.Host != state.Host) throw new InvalidDataException("Session command identity changed.");
            if (command.Action is not ("stop" or "affinity")) throw new InvalidDataException("Invalid session command.");
            if (command.Action == "affinity")
            {
                if (!state.Preview.Controls.ContainsKey("affinity") || command.Affinity is null) throw new InvalidDataException("Affinity was not reviewed for this session.");
                ValidateAffinity(command.Affinity, state.Preview.OriginalAffinity);
            }
        }
        catch (Exception error) when (error is InvalidDataException or JsonException or FormatException or OverflowException)
        {
            OperationFiles.Write(Path.Combine(root, "command-rejected.json"), new { state.Preview.OperationId, error = error.Message, atUtc = DateTime.UtcNow });
            File.Delete(CommandPath(root)); return false;
        }
        if (command.Action == "stop") { File.Delete(CommandPath(root)); return true; }
        foreach (var field in state.Games.SelectMany(game => game.Fields).Where(field => field.Name == "affinity")) field.Status = "pending";
        state.DesiredAffinity = command.Affinity!; Save(root, state);
        job.SetAffinity(ProcessTarget.ParseMask(command.Affinity!.Mask)); File.Delete(CommandPath(root)); return false;
    }
    private void VerifyLaunch(ProtectedSessionPreview plan)
    {
        ValidatePlan(plan);
        if (!Alive(plan.Launcher)) throw new InvalidOperationException(LauncherClosed);
        using var launcher = new ProcessTarget(plan.Launcher.ProcessId); plan.Launcher.Verify(launcher.Identity()); launcher.RequireUnprotected();
        if (launcher.UserSid() != plan.Owner.UserSid || CpuSelection.Fingerprint(launcher.Topology()) != plan.TopologyHash || _excluded(plan.Launcher)) throw new InvalidDataException("Launcher ownership, topology or exclusion changed.");
        if (OperationFiles.HashFile(plan.GamePath) != plan.GameHash || OperationFiles.HashFile(plan.Launcher.ExecutablePath) != plan.LauncherHash) throw new InvalidDataException("An executable changed after review.");
        if (Processes(plan.GamePath).Length != 0) throw new InvalidOperationException("The game started before the session was armed.");
        new LaunchPriorities(plan.GamePath, LaunchControls(plan.Controls)).VerifyOriginal(plan.OriginalLaunchSettings);
        if (!ProcessTarget.Equivalent("affinity", launcher.Read("affinity").Require(), Value(plan.OriginalAffinity))) throw new InvalidOperationException("The launcher affinity changed after review.");
    }
    private static void ValidatePlan(ProtectedSessionPreview plan)
    {
        if (plan.Owner is null || plan.Launcher is null || plan.Controls is null || plan.OriginalAffinity is null || plan.OriginalLaunchSettings?.Values is null ||
            string.IsNullOrWhiteSpace(plan.GamePath) || plan.GameHash is not { Length: 64 } || plan.LauncherHash is not { Length: 64 } || plan.TopologyHash is not { Length: 64 })
            throw new InvalidDataException("Required session identity or original state is missing.").WithReason(GovernorReason.NoSessionIdentity);
        plan.Owner.Verify();
        if (plan.SchemaVersion != 1 || !Guid.TryParseExact(plan.OperationId, "N", out _) || !plan.AcceptLauncherScope || !Path.IsPathFullyQualified(plan.GamePath) || plan.Controls.Count == 0)
            throw new InvalidDataException("Incomplete protected-session preview.").WithReason(GovernorReason.IncompleteSessionPreview);
        foreach (var pair in plan.Controls)
        {
            if (!StartupFields.Concat(NativeFields).Append("affinity").Contains(pair.Key)) throw new InvalidDataException("Unknown protected-session control.").WithReason(GovernorReason.UnknownSessionControl);
            ProcessControlEngine.ValidateValue(pair.Key, pair.Value);
        }
        if (plan.GameLength <= 0 || plan.GameModifiedAtUtc == default) throw new InvalidDataException("Unsupported game image or GPU priority.").WithReason(GovernorReason.UnsupportedGameImage);
        if (plan.Controls.TryGetValue("gpuPriority", out var gpu) && gpu.GetInt32() == 5) throw new InvalidDataException("Unsupported game image or GPU priority.").WithReason(GovernorReason.RealtimeGpuPriority);
        var launcherFields = LauncherDefaults(plan.Controls);
        if (launcherFields.Count == 0 && plan.LauncherChanges is not null || launcherFields.Count != 0 && plan.LauncherChanges is null)
            throw new InvalidDataException("Launcher defaults disagree with the reviewed game controls.").WithReason(GovernorReason.LauncherDefaultsDisagree);
        if (plan.LauncherChanges is { } launcher)
        {
            plan.Launcher.Verify(launcher.Identity); launcher.Owner.Verify();
            if (launcher.TopologyHash != plan.TopologyHash || launcher.Desired.Count != launcherFields.Count || launcherFields.Any(pair =>
                !launcher.Desired.TryGetValue(pair.Key, out var requested) || !ProcessTarget.Equivalent(pair.Key, pair.Value, requested)))
                throw new InvalidDataException("Launcher defaults were changed independently of the reviewed game policy.").WithReason(GovernorReason.LauncherDefaultsChanged);
        }
        _ = new LaunchPriorities(plan.GamePath, LaunchControls(plan.Controls));
        ValidateAffinity(plan.OriginalAffinity, plan.OriginalAffinity);
    }
    private static ProtectedSessionState ReadState(string root)
    {
        var state = OperationFiles.Read<ProtectedSessionState>(StatePath(root));
        if (state.Preview is null || state.Host is null || state.Games is null || state.Errors is null || string.IsNullOrWhiteSpace(state.PreviewPath) || string.IsNullOrWhiteSpace(state.ReviewHash)) throw new InvalidDataException("Incomplete session recovery state.").WithReason(GovernorReason.IncompleteSessionState);
        ValidatePlan(state.Preview);
        var plan = OperationFiles.Read<ProtectedSessionPreview>(state.PreviewPath, state.ReviewHash);
        if (state.SchemaVersion != 1 || JsonSerializer.Serialize(plan, OperationFiles.Json) != JsonSerializer.Serialize(state.Preview, OperationFiles.Json)) throw new InvalidDataException("Session recovery no longer matches its reviewed source.").WithReason(GovernorReason.SessionSourceChanged);
        ValidateState(root, state);
        return state;
    }
    // Save runs the same checks before it writes, so the watcher and recovery can always read back the last saved state.
    private static void ValidateState(string root, ProtectedSessionState state)
    {
        var plan = state.Preview;
        if (state.LauncherJournal is not null && !string.Equals(Path.GetFullPath(state.LauncherJournal), Path.Combine(Path.GetFullPath(root), "launcher-journal.json"), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Launcher recovery path escaped this session.").WithReason(GovernorReason.LauncherPathEscaped);
        foreach (var game in state.Games)
        {
            if (game.Identity is null || game.Fields is null) throw new InvalidDataException("Game recovery identity is missing.").WithReason(GovernorReason.NoGameIdentity);
            if (!string.Equals(game.Identity.ExecutablePath, plan.GamePath, StringComparison.OrdinalIgnoreCase) ||
                game.Fields.Select(field => field.Name).Distinct().Count() != plan.Controls.Count || game.Fields.Count != plan.Controls.Count)
                throw new InvalidDataException("Game recovery fields or identity are incomplete.").WithReason(GovernorReason.IncompleteGameFields);
            foreach (var field in game.Fields)
            {
                if (!plan.Controls.ContainsKey(field.Name)) throw new InvalidDataException("An unreviewed game control was added.").WithReason(GovernorReason.UnreviewedControl);
                var route = Route(field.Name, plan.Controls[field.Name]);
                var expectedPath = Path.Combine(Path.GetFullPath(root), "games", game.Identity.ProcessId + "-" + game.Identity.CreationTimeFileTimeUtc, field.Name, "journal.json");
                if (field.Status == "applied")
                {
                    var expected = field.Name == "affinity" ? Value(state.DesiredAffinity) : plan.Controls[field.Name];
                    if (field.Observed is null || !field.Observed.Known || !ProcessTarget.Equivalent(field.Name, field.Observed.Require(), expected))
                        throw new InvalidDataException("An applied control lacks matching independent readback.").WithReason(GovernorReason.NoApplyReadback);
                }
                if (field.Route != route || field.JournalPath is not null && (route == "job" || !string.Equals(Path.GetFullPath(field.JournalPath), expectedPath, StringComparison.OrdinalIgnoreCase)))
                    throw new InvalidDataException("A recovery control or path escaped the reviewed game session.").WithReason(GovernorReason.RecoveryPathEscaped);
            }
        }
        ValidateAffinity(state.DesiredAffinity, plan.OriginalAffinity);
        if (state.Status == "active" && (state.Games.All(game => game.Exited) || state.Games.Where(game => !game.Exited).Any(game => game.Fields.Any(field => field.Status != "applied")))) throw new InvalidDataException("Active session status disagrees with its control evidence.").WithReason(GovernorReason.StatusDisagrees);
    }
    private static void CheckWatch(string root, ProtectedSessionState state)
    {
        var ready = OperationFiles.Read<ProtectedWatchReady>(Path.Combine(root, "watch.json")); ready.Owner.Verify();
        if (!ready.HoldingJob || ready.OperationId != state.Preview.OperationId || ready.Host != state.Host || ready.Watcher.ProcessId == state.Host.ProcessId ||
            ready.Watcher.ExecutablePath != state.Host.ExecutablePath || !Alive(ready.Watcher))
            throw new InvalidOperationException("The recovery watcher is no longer protecting this session.");
    }
    private static void AwaitWatch(string root, ProtectedSessionState state, bool holdingJob)
    {
        var clock = Stopwatch.StartNew(); var path = Path.Combine(root, "watch.json");
        while (clock.Elapsed < TimeSpan.FromSeconds(15))
        {
            if (File.Exists(path))
            {
                var ready = OperationFiles.Read<ProtectedWatchReady>(path); ready.Owner.Verify();
                if (ready.OperationId != state.Preview.OperationId || ready.Host != state.Host) throw new InvalidDataException("Recovery watcher identity mismatch.");
                if (ready.HoldingJob == holdingJob && Alive(ready.Watcher)) return;
            }
            Thread.Sleep(50);
        }
        throw new TimeoutException("The recovery watcher did not acknowledge the session job.");
    }
    private static bool EarlierBoot(string root, ProtectedSessionState state)
    {
        if (ProcessPolicyHost.BootId() is not { } now || DateTime.UtcNow - TimeSpan.FromMilliseconds(Environment.TickCount64) <= DateTime.FromFileTimeUtc(Created(state.Host))) return false;
        try { return OperationFiles.Read<ProtectedSessionBoot>(BootPath(root)).BootId != now; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException or JsonException) { return false; }
    }
    private static bool LimitedGame(ProtectedSessionState state)
    {
        var desired = ProcessTarget.ParseMask(state.DesiredAffinity.Mask);
        if (desired == ProcessTarget.ParseMask(state.Preview.OriginalAffinity.Mask)) return false;
        foreach (var processId in Processes(state.Preview.GamePath))
        {
            try
            {
                using var game = new ProcessTarget(processId);
                if ((ProcessTarget.ParseMask(game.Read("affinity").Require().Deserialize<AffinityState>(OperationFiles.Json)!.Mask) & ~desired) == 0) return true;
            }
            catch (ProcessEndedException) { }
            catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { }
        }
        return false;
    }
    private static int[] Processes(string path)
    {
        var processes = Process.GetProcessesByName(Path.GetFileNameWithoutExtension(path));
        try { return processes.Select(process => process.Id).ToArray(); }
        finally { foreach (var process in processes) process.Dispose(); }
    }
    private static bool Alive(RunningProcess identity)
    {
        try { using var process = new ProcessTarget(identity.ProcessId); var actual = ReadIdentity(process); if (actual.CreationTimeFileTimeUtc != identity.CreationTimeFileTimeUtc) return false; identity.Verify(actual); return true; }
        catch (ProcessEndedException) { return false; }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error) when (error.Api == "OpenProcess" && error.NativeErrorCode == 87) { return false; }
    }
    internal static RunningProcess ReadIdentity(ProcessTarget process)
    {
        try { return process.Identity(); }
        catch (RooIndustries.Optimization.CpuSets.NativeFailure error)
        {
            if (error.Api == "QueryFullProcessImageName" && error.NativeErrorCode == 5)
            {
                // Windows can deny the image query during teardown before signaling the process handle.
                var timer = Stopwatch.StartNew();
                while (!process.HasExited && timer.Elapsed < TimeSpan.FromSeconds(2)) Thread.Sleep(20);
            }
            if (process.HasExited) throw new ProcessEndedException();
            throw;
        }
    }
    private static void ValidateAffinity(AffinityState value, AffinityState original)
    {
        if (value is null || original is null || string.IsNullOrWhiteSpace(value.Mask) || string.IsNullOrWhiteSpace(original.Mask)) throw new InvalidDataException("Affinity evidence is missing.").WithReason(GovernorReason.NoAffinityEvidence);
        var mask = ProcessTarget.ParseMask(value.Mask); var allowed = ProcessTarget.ParseMask(original.Mask);
        if (value.Group != original.Group || mask == 0 || (mask & ~allowed) != 0) throw new InvalidDataException("Affinity must be a nonempty subset of the launcher's reviewed processor group.").WithReason(GovernorReason.AffinityOutsideGroup);
    }
    private static Mutex ImageMutex(string gamePath) => new(false, BrandCompatibility.LaunchMutexPrefix + OperationFiles.Hash(System.Text.Encoding.UTF8.GetBytes(Path.GetFileName(gamePath).ToUpperInvariant())));
    private static void AcquireImage(Mutex mutex, bool recovering)
    {
        try
        {
            if (!mutex.WaitOne(recovering ? TimeSpan.FromSeconds(10) : TimeSpan.Zero))
                throw new InvalidOperationException("Another session owns this game's launch settings.");
        }
        catch (AbandonedMutexException)
        {
            if (!recovering) { mutex.ReleaseMutex(); throw new InvalidOperationException("The previous launch-policy owner exited; recover its saved session before starting another."); }
        }
    }
    private static FileStream? TryCommandLease(string path)
    {
        try { return OperationFiles.Lock(path); }
        catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { return null; }
    }
    private static FileStream RecoveryLease(string path)
    {
        var timer = Stopwatch.StartNew();
        while (true)
        {
            try { return OperationFiles.Lock(path); }
            catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33 && timer.Elapsed < TimeSpan.FromSeconds(10)) { Thread.Sleep(100); }
        }
    }
    private void Save(string root, ProtectedSessionState state)
    {
        if (state.Status is "armed" or "active" or "partial")
            state.Status = state.Games.All(game => game.Exited) ? "armed" : state.Games.Where(game => !game.Exited).All(game => game.Fields.All(field => field.Status == "applied")) ? "active" : "partial";
        ValidateState(root, state);
        var path = StatePath(root);
        var bytes = JsonSerializer.SerializeToUtf8Bytes(state, OperationFiles.Json);
        if (_lastStatePath == path && _lastSavedState is not null && bytes.AsSpan().SequenceEqual(_lastSavedState) && DateTime.UtcNow - state.UpdatedAtUtc < TimeSpan.FromSeconds(5)) return;
        state.UpdatedAtUtc = DateTime.UtcNow; OperationFiles.Write(path, state);
        _lastStatePath = path; _lastSavedState = JsonSerializer.SerializeToUtf8Bytes(state, OperationFiles.Json);
    }
}
