using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public sealed record LaunchProfile(int SchemaVersion, string ProfileId, OperationOwner Owner, bool Enabled, string ReviewHash);
public sealed record LaunchProfileState(RunningProcess Launcher, string Status, string? SessionRoot, string? Message, int Attempts, DateTime UpdatedAtUtc);
public sealed record SignInStart(string TaskName, bool Registered);
public sealed record LaunchProfileEntry(string Root, LaunchProfile Profile, ProtectedSessionPreview Saved, LaunchProfileState? State)
{
    public string Title => Path.GetFileName(Saved.GamePath) + " via " + Path.GetFileName(Saved.Launcher.ExecutablePath);
}

public sealed partial class OptimizerService
{
    public const string SavedSettingsArgument = "--saved-settings";
    private const string ProfileMarker = "launch-profile.txt";
    private const int ProfileAttempts = 6;
    private static readonly TimeSpan ProfileRetry = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan ProfileLockLimit = TimeSpan.FromMinutes(2);
    private readonly SemaphoreSlim _profileGate = new(1, 1);
    private readonly Dictionary<string, string> _profileErrors = new(StringComparer.OrdinalIgnoreCase);
    public event Action? GameSessionsChanged;
    // The program the sign-in start runs with SavedSettingsArgument: this app.
    public string? SignInProgram { get; init; } = Environment.ProcessPath;

    public void WatchGameSessions(CancellationToken stop) => _ = Task.Run(async () =>
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(3));
        try
        {
            try { if (await RecoverStaleGameSessionsAsync().ConfigureAwait(false)) GameSessionsChanged?.Invoke(); }
            catch (Exception error) { AppLog.Write("games", "Game sessions couldn't be checked at startup: " + error.Message); }
            string? lastError = null;
            while (await timer.WaitForNextTickAsync(stop).ConfigureAwait(false))
                try { if (await RearmLaunchProfilesAsync().ConfigureAwait(false)) GameSessionsChanged?.Invoke(); lastError = null; }
                catch (Exception error) when (error is not OperationCanceledException)
                {
                    if (lastError != error.Message) AppLog.Write("profiles", "Saved launch settings couldn't be checked this time: " + error.Message);
                    lastError = error.Message;
                }
        }
        catch (OperationCanceledException) { }
    }, CancellationToken.None);

    public async Task<bool> RearmLaunchProfilesAsync()
    {
        var changed = false;
        foreach (var root in ProfileRoots())
        {
            try { changed |= await RearmAsync(root).ConfigureAwait(false); _profileErrors.Remove(root); }
            catch (Exception error)
            {
                if (_profileErrors.TryGetValue(root, out var last) && last == error.Message) continue;
                _profileErrors[root] = error.Message;
                AppLog.Write("profiles", "Saved launch settings in " + Path.GetFileName(root) + " were skipped: " + error.Message);
            }
        }
        return changed;
    }

    private IEnumerable<LaunchProfileEntry> LaunchProfiles()
    {
        foreach (var root in ProfileRoots())
        {
            LaunchProfileEntry entry;
            try { entry = ReadLaunchProfile(root); }
            catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException or FileNotFoundException or DirectoryNotFoundException) { continue; }
            yield return entry;
        }
    }

    public Task<LaunchProfileEntry[]> ReadLaunchProfilesAsync() => Task.Run(() => LaunchProfiles().ToArray());

    public void RequireNoLaunchProfile(ProtectedSessionPreview plan)
    {
        foreach (var entry in LaunchProfiles())
        {
            if (entry.Profile.Enabled && (string.Equals(entry.Saved.Launcher.ExecutablePath, plan.Launcher.ExecutablePath, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(Path.GetFileName(entry.Saved.GamePath), Path.GetFileName(plan.GamePath), StringComparison.OrdinalIgnoreCase)))
                throw new InvalidOperationException(entry.Title + " is already listed under " + GameSessionDisplay.AutomaticSection + ". Select " + GameSessionDisplay.TurnOff(DescribeLaunchProfile(entry)) + " there first.");
        }
    }

    public async Task<LaunchProfileEntry> SaveLaunchProfileAsync(GameSessionReview review)
    {
        await ScriptStorageAsync().ConfigureAwait(false);
        var root = Path.Combine(await EnsureStorageAsync().ConfigureAwait(false), "launch-profile-" + review.Plan.OperationId);
        using (await HoldProfilesAsync().ConfigureAwait(false))
        {
            RequireNoLaunchProfile(review.Plan);
            var bytes = OperationFiles.ReadAllBytes(review.PreviewPath);
            if (!string.Equals(OperationFiles.Hash(bytes), review.Hash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The reviewed game settings changed. Select Review changes again.");
            // Saved settings also turn on after a restart: the app starts at sign-in, without a window, to watch for the launcher.
            await SetSignInStartAsync(true).ConfigureAwait(false);
            Directory.CreateDirectory(root);
            await File.WriteAllBytesAsync(Path.Combine(root, "reviewed-preview.json"), bytes).ConfigureAwait(false);
            await File.WriteAllTextAsync(Path.Combine(Path.GetDirectoryName(review.SessionRoot)!, ProfileMarker), review.Plan.OperationId).ConfigureAwait(false);
            SaveProfileState(root, new(review.Plan.Launcher, "armed", review.SessionRoot, null, 0, DateTime.UtcNow));
            OperationFiles.Write(Path.Combine(root, "profile.json"), new LaunchProfile(1, review.Plan.OperationId, review.Plan.Owner, true, review.Hash));
            return ReadLaunchProfile(root);
        }
    }

    public async Task<string?> DisableLaunchProfileAsync(string root)
    {
        await LanguageCheck.RequireFullLanguageAsync().ConfigureAwait(false);
        using (await HoldProfilesAsync().ConfigureAwait(false))
        {
            var entry = ReadLaunchProfile(root);
            await LanguageCheck.RequireFullLanguageAsync().ConfigureAwait(false);
            OperationFiles.Write(Path.Combine(root, "profile.json"), entry.Profile with { Enabled = false });
            var problems = new List<string>();
            foreach (var session in (await ReadGameSessionsAsync().ConfigureAwait(false)).Where(session => session.ProfileId == entry.Profile.ProfileId && !GameSessionDisplay.Restored(session.Worker)))
            {
                try
                {
                    var result = session.Worker.HostRunning == true ? await StopGameSessionAsync(session.SessionRoot).ConfigureAwait(false) : await RecoverGameSessionAsync(session.SessionRoot).ConfigureAwait(false);
                    if (!GameSessionDisplay.Restored(result)) problems.Add(result.LauncherOpen ? GameSessionDisplay.Reason(result) : GameSessionDisplay.Title(result) + ": " + session);
                }
                catch (Exception error) { AppLog.Write("games", error.Message); problems.Add(GameSessionDisplay.Reason(error.Message) is { Length: > 0 } reason ? reason : "Couldn't stop the boost: " + session); }
            }
            if (problems.Count != 0) return string.Join("\n", problems);
            Directory.Delete(root, true);
            if (!HasSavedLaunchSettings())
                try { await SetSignInStartAsync(false).ConfigureAwait(false); }
                catch (Exception error) { AppLog.Write("profiles", "The sign-in start for saved launch settings couldn't be removed; it ends itself at the next sign-in: " + error.Message); }
            return null;
        }
    }

    private enum SavedLaunchSettings { None, Some, Unknown }

    // Unknown when the folder or a saved profile couldn't be read this time, such as a file another program holds for a moment.
    private SavedLaunchSettings SavedLaunchSettingsState()
    {
        // Listing directly tells a missing folder (none saved) from one that can't be read; Directory.Exists says false for both.
        string[] roots;
        try { roots = ProfileRoots(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return SavedLaunchSettings.Unknown; }
        var unknown = false;
        foreach (var root in roots)
        {
            try { if (ReadLaunchProfile(root).Profile.Enabled) return SavedLaunchSettings.Some; }
            // A damaged, half-written or other-PC profile can never turn on; only a read that could work next time is unknown.
            catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException or FileNotFoundException or DirectoryNotFoundException) { }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { unknown = true; }
            catch (Exception) { }
        }
        return unknown ? SavedLaunchSettings.Unknown : SavedLaunchSettings.None;
    }

    // True unless there are certainly none: a read that failed keeps the app and its sign-in start as they are.
    public bool HasSavedLaunchSettings() => SavedLaunchSettingsState() != SavedLaunchSettings.None;

    // On while any saved settings are on, so they turn on after a restart too; off once there are certainly none.
    public async Task KeepSavedSettingsAtSignInAsync()
    {
        await ScriptStorageAsync().ConfigureAwait(false);
        await EnsureStorageAsync().ConfigureAwait(false);
        using (await HoldProfilesAsync().ConfigureAwait(false))
            switch (SavedLaunchSettingsState())
            {
                case SavedLaunchSettings.Some: await SetSignInStartAsync(true).ConfigureAwait(false); break;
                case SavedLaunchSettings.None: await SetSignInStartAsync(false).ConfigureAwait(false); break;
            }
    }

    private async Task SetSignInStartAsync(bool on)
    {
        (string Name, object Value)[] action = on
            ? [("-Action", "WatchAtSignIn"), ("-AppPath", SignInProgram ?? throw new InvalidOperationException(AppLog.MissingFiles))]
            : [("-Action", "StopWatchAtSignIn")];
        var result = RequireData(await RunAsync<SignInStart>("Invoke-ProtectedGameSession.ps1", [.. action, ("-OperationsRoot", _storage), ("-ConfirmApply", true)]).ConfigureAwait(false));
        if (result.Registered != on) throw new InvalidDataException(on ? "Windows didn't keep the sign-in start for saved launch settings." : "Windows kept the sign-in start for saved launch settings.");
    }

    // One copy of the app at a time changes saved settings: a sign-in start and a window opened beside it share them.
    private async Task<IDisposable> HoldProfilesAsync()
    {
        await _profileGate.WaitAsync().ConfigureAwait(false);
        try
        {
            var path = Path.Combine(_storage, "launch-profiles.lock");
            for (var clock = Stopwatch.StartNew(); ; await Task.Delay(100).ConfigureAwait(false))
            {
                try { return new ProfileHold(_profileGate, new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None)); }
                catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33 && clock.Elapsed < ProfileLockLimit) { }
                catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { throw new IOException("Another copy of the app is busy with saved launch settings. Try again in a minute.", error); }
            }
        }
        catch { _profileGate.Release(); throw; }
    }

    private sealed class ProfileHold(SemaphoreSlim gate, FileStream file) : IDisposable
    {
        private int _released;
        public void Dispose()
        {
            if (Interlocked.Exchange(ref _released, 1) != 0) return;
            file.Dispose();
            gate.Release();
        }
    }

    public static string DescribeLaunchProfile(LaunchProfileEntry entry)
    {
        var launcher = Path.GetFileName(entry.Saved.Launcher.ExecutablePath);
        var state = entry.State;
        if (!entry.Profile.Enabled) return "Turned off, but a session still needs undoing. Select " + GameSessionDisplay.Stop + " in Games.";
        if (state is null) return "Waiting for " + launcher + " to open.";
        var session = Live(state.SessionRoot);
        if (session is not null && GameSessionDisplay.GameOpen(session)) return GameSessionDisplay.BoostOn;
        var running = Running(state.Launcher);
        var reason = state.Status == "changed" ? state.Message : GameSessionDisplay.Reason(state.Message);
        return state.Status switch
        {
            "armed" when running && session is not null => "Ready. Start the game from " + launcher + " as usual.",
            "armed" when running => "Stopped until " + launcher + " opens again.",
            "retrying" when running => string.IsNullOrEmpty(reason) ? "Not on yet. Trying again." : "Not on yet. Trying again: " + reason,
            "changed" when running => "Not turned on this time. " + reason + " Select " + GameSessionDisplay.TurnOff("") + ", then set the game up again.",
            "failed" when running => ("Not turned on this time. " + reason).TrimEnd(),
            "changed" or "failed" => "Waiting for " + launcher + " to open. Last time they didn't turn on" + (string.IsNullOrEmpty(reason) ? "." : ": " + reason),
            _ => "Waiting for " + launcher + " to open.",
        };
    }

    public LaunchProfileEntry ReadLaunchProfile(string root)
    {
        root = Path.GetFullPath(root);
        if (!Path.GetFileName(root).StartsWith("launch-profile-", StringComparison.Ordinal) ||
            !string.Equals(Path.GetDirectoryName(root), Path.GetFullPath(_storage).TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("These saved launch settings are outside this app's recovery folder.");
        var profile = OperationFiles.Read<LaunchProfile>(Path.Combine(root, "profile.json"));
        profile.Owner.Verify();
        if (profile.SchemaVersion != 1 || !Guid.TryParseExact(profile.ProfileId, "N", out _) || Path.GetFileName(root) != "launch-profile-" + profile.ProfileId)
            throw new InvalidDataException("These saved launch settings are damaged.");
        var saved = OperationFiles.Read<ProtectedSessionPreview>(Path.Combine(root, "reviewed-preview.json"), profile.ReviewHash);
        var state = Path.Combine(root, "state.json");
        return new(root, profile, saved, OperationFiles.ReadIfPresent<LaunchProfileState>(state));
    }

    private string[] ProfileRoots()
    {
        try { return Directory.GetDirectories(_storage, "launch-profile-*"); }
        catch (DirectoryNotFoundException) { return []; }
    }

    private async Task<bool> RearmAsync(string root)
    {
        var entry = ReadLaunchProfile(root);
        if (!entry.Profile.Enabled || (entry.State is { } current && Running(current.Launcher) ? current.Launcher : FindLauncher(entry.Saved)) is not { } launcher || !Due(entry.State, launcher)) return false;
        using (await HoldProfilesAsync().ConfigureAwait(false))
        {
            entry = ReadLaunchProfile(root);
            if (!entry.Profile.Enabled || !Due(entry.State, launcher)) return false;
            var attempts = entry.State?.Launcher == launcher ? entry.State.Attempts + 1 : 1;
            try { SaveProfileState(root, await ArmProfileAsync(entry, launcher).ConfigureAwait(false)); }
            catch (Exception error) { AppLog.Write("profiles", "Saved launch settings didn't turn on: " + error.Message); SaveProfileState(root, new(launcher, attempts < ProfileAttempts && error.Message != AppLog.FullLanguageRequired ? "retrying" : "failed", null, error.Message, attempts, DateTime.UtcNow)); }
            return true;
        }
    }

    private static bool Due(LaunchProfileState? state, RunningProcess launcher)
        => state?.Launcher != launcher || state.Status == "retrying" && DateTime.UtcNow - state.UpdatedAtUtc >= ProfileRetry;

    private async Task<LaunchProfileState> ArmProfileAsync(LaunchProfileEntry entry, RunningProcess launcher)
    {
        var id = entry.Profile.ProfileId;
        foreach (var stale in (await ReadGameSessionsAsync().ConfigureAwait(false)).Where(session => session.ProfileId == id && !GameSessionDisplay.Restored(session.Worker) &&
            (session.Worker.HostRunning == false || session.Worker is { HostRunning: true, State: null })))
            if (await (stale.Worker.HostRunning == true ? StopGameSessionAsync(stale.SessionRoot) : RecoverGameSessionAsync(stale.SessionRoot)).ConfigureAwait(false) is var undone && !GameSessionDisplay.Restored(undone))
                return Ended("failed", "Couldn't undo a saved session. Select " + GameSessionDisplay.Stop + " in Games.");
        var sessions = await ReadGameSessionsAsync().ConfigureAwait(false);
        if (sessions.FirstOrDefault(session => !GameSessionDisplay.Restored(session.Worker)) is { } outstanding)
        {
            if (outstanding.ProfileId == id && outstanding.Worker.HostRunning == true && outstanding.Worker.State?.Preview.Launcher == launcher)
                return new(launcher, "armed", outstanding.SessionRoot, null, 0, DateTime.UtcNow);
            throw new InvalidOperationException(outstanding.Worker.HostRunning == true ? "Another game session is still active. Select Stop and restore on it first."
                : "Another game session needs undoing first. Select " + GameSessionDisplay.Stop + " in Games.");
        }
        var review = await PreviewGameSessionAsync(launcher.ProcessId, entry.Saved.GamePath, entry.Saved.Controls, true).ConfigureAwait(false);
        var mismatch = review.Plan.Launcher == launcher ? ProtectedSessions.ProfileMismatch(entry.Saved, review.Plan) : ProtectedSessions.LauncherClosed;
        if (mismatch is not null)
        {
            Directory.Delete(Path.GetDirectoryName(review.PreviewPath)!, true);
            if (review.Plan.Launcher != launcher) throw new InvalidOperationException(mismatch);
            return Ended("changed", mismatch);
        }
        await File.WriteAllTextAsync(Path.Combine(Path.GetDirectoryName(review.SessionRoot)!, ProfileMarker), id).ConfigureAwait(false);
        await StartGameSessionAsync(review).ConfigureAwait(false);
        foreach (var old in sessions.Where(session => session.ProfileId == id && GameSessionDisplay.Restored(session.Worker)).Skip(2))
            try { await RecoverGameSessionAsync(old.SessionRoot).ConfigureAwait(false); Directory.Delete(Path.GetDirectoryName(old.SessionRoot)!, true); }
            catch (Exception error) { AppLog.Write("profiles", "Couldn't remove an old restored session: " + error.Message); }
        return new(launcher, "armed", review.SessionRoot, null, 0, DateTime.UtcNow);

        LaunchProfileState Ended(string status, string message) => new(launcher, status, null, message, ProfileAttempts, DateTime.UtcNow);
    }

    private static RunningProcess? FindLauncher(ProtectedSessionPreview saved)
    {
        RunningProcess? found = null;
        foreach (var process in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(saved.Launcher.ExecutablePath)))
        {
            using (process)
            {
                try
                {
                    using var target = new ProcessTarget(process.Id);
                    var identity = target.Identity();
                    if (!string.Equals(identity.ExecutablePath, saved.Launcher.ExecutablePath, StringComparison.OrdinalIgnoreCase) || target.UserSid() != saved.Owner.UserSid) continue;
                    if (found is null || long.Parse(identity.CreationTimeFileTimeUtc) < long.Parse(found.CreationTimeFileTimeUtc)) found = identity;
                }
                catch (Exception) { }
            }
        }
        return found;
    }

    private static ProtectedSessionStatus? Live(string? sessionRoot)
    {
        try { return sessionRoot is not null && new ProtectedSessions(_ => false).SavedStatus(sessionRoot) is { HostRunning: true } status ? status : null; }
        catch (Exception error) when (error is not OperationStillFinishingException) { return null; }
    }

    private static bool Running(RunningProcess identity)
    {
        try { using var target = new ProcessTarget(identity.ProcessId); return target.Identity() == identity; }
        catch (Exception) { return false; }
    }

    private static string? ProfileOf(string sessionRoot)
    {
        var marker = Path.Combine(Path.GetDirectoryName(sessionRoot)!, ProfileMarker);
        try { return File.Exists(marker) && File.ReadAllText(marker).Trim() is var id && Guid.TryParseExact(id, "N", out _) ? id : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    private static void SaveProfileState(string root, LaunchProfileState state) => OperationFiles.Write(Path.Combine(root, "state.json"), state);
}
