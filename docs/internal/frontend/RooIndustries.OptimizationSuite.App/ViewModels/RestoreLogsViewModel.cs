using System;
using RooIndustries.Optimizer;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Threading.Tasks;
using System.IO;
using System.Linq;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class RestoreLogsViewModel : PageViewModelBase
{
    [ObservableProperty] private string _restoreHeadline = "Checking what you can undo…";
    [ObservableProperty] private string _restoreState = "neutral";
    [ObservableProperty] private bool _undoing;
    [ObservableProperty] private string _undoStatus = "";
    [ObservableProperty] private string _undoDetail = "";
    protected override bool IsWorking => Undoing;
    public bool CanUndo => !Undoing;
    public bool ShowHeadline => RestoreState != "safe";
    partial void OnRestoreStateChanged(string value) => OnPropertyChanged(nameof(ShowHeadline));
    partial void OnUndoingChanged(bool value) => OnPropertyChanged(nameof(CanUndo));

    public ObservableCollection<UndoRow> RestoreRows { get; } = new();
    public ObservableCollection<AuditRow> HistoryRows { get; } = new();
    public bool HasHistory => HistoryRows.Count > 0;

    public static Func<bool> BiosChanged { get; set; } = () => FirmwareWorkflow.HasChanges(Path.Combine(FirmwareViewModel.Root, "sessions"), ScewinProvider.CurrentIdentity);
    private string? _refusal, _sessionRefusal, _governorRefusal, _windowsRefusal, _rulesRefusal;

    protected override async Task LoadCoreAsync()
    {
        _windowsRefusal = _rulesRefusal = null;
        var sessionRead = App.Live.GetGameTuneSessionStatusAsync();
        var governorRead = App.Live.GetProcessGovernorSessionStatusAsync();
        var gamesRead = App.Operations.ReadGameSessionsAsync();
        var windowsRead = ReadWindowsAsync();
        var rulesRead = ReadRulesAsync();
        var biosRead = ReadBiosAsync();
        var windows = await windowsRead;
        var rules = await rulesRead;
        var sessionResult = await sessionRead;
        var governorResult = await governorRead;
        var session = sessionResult.Value;
        var governor = governorResult.Value;
        var games = await gamesRead;
        var bios = await biosRead;
        _sessionRefusal = AppLog.Refusal(sessionResult.Error);
        _governorRefusal = AppLog.Refusal(governorResult.Error);
        _refusal = _windowsRefusal ?? _rulesRefusal ?? _sessionRefusal ?? _governorRefusal ?? games.Select(game => AppLog.Refusal(game.Worker.Error)).FirstOrDefault(text => text is not null);

        BuildRestore(
            session?.DryRun == false || session?.Status == "notFound" ? RecoveryAvailable(session.Status, session.Restorable) : null,
            governor?.DryRun == false || governor?.Status == "notFound" ? RecoveryAvailable(governor.Status, governor.Restorable) : null, games, windows, rules, bios);
        BuildHistory(session, governor, games, windows, rules);
        IsEmpty = false;
    }

    private async Task<TweakRecovery?> ReadWindowsAsync()
    {
        try { return await App.Operations.ReadWindowsRecoveryAsync(); } catch (Exception error) { _windowsRefusal = AppLog.Refusal(error.Message); return null; }
    }

    private static async Task<bool?> ReadBiosAsync()
    {
        try { return await Task.Run(BiosChanged); } catch (Exception error) { AppLog.Write("firmware", "Saved BIOS changes couldn't be read: " + error.Message); return null; }
    }

    private async Task<GovernorSnapshot?> ReadRulesAsync()
    {
        try { return await App.Operations.ReadGovernorAsync(); } catch (Exception error) { _rulesRefusal = AppLog.Refusal(error.Message); return null; }
    }

    private void BuildRestore(bool? gameRecovery, bool? governorRecovery, GameSessionEntry[] games, TweakRecovery? windows, GovernorSnapshot? rules, bool? bios)
    {
        RestoreRows.Clear();
        void Row(string label, string value, UndoKind kind = UndoKind.None, string? target = null, string state = "safe") => RestoreRows.Add(new UndoRow(label, value, state, kind, target));

        foreach (var game in games.Where(game => !GameSessionDisplay.Restored(game.Worker)))
        {
            var kind = game.Worker is { State: not null, Error: null } ? game.Worker.HostRunning switch { true => UndoKind.StopGame, false => UndoKind.RecoverGame, null => UndoKind.OpenGames } : UndoKind.OpenGames;
            Row(game.Worker.State is { } state ? GameName(state) : "Game session", SessionText(game.Worker), kind, game.SessionRoot, kind == UndoKind.StopGame ? "safe" : "medium");
        }

        if (gameRecovery != false) Row("Game priority", gameRecovery == true ? "CPU priority changed" : Unchecked(_sessionRefusal), gameRecovery == true ? UndoKind.GamePriority : UndoKind.None, state: gameRecovery == true ? "safe" : "medium");
        if (governorRecovery != false) Row("Background limits", governorRecovery == true ? "Background apps limited" : Unchecked(_governorRefusal), governorRecovery == true ? UndoKind.BackgroundLimits : UndoKind.None, state: governorRecovery == true ? "safe" : "medium");
        if (App.Live.ProcessProfileRecovery is not null) Row("Background priorities", "Background apps lowered", UndoKind.BackgroundPriorities);
        AddRules(rules);
        AddProcessChanges();

        var restart = windows?.Pending is { Phase: "awaiting-restart" } pending && windows.State?.History.Any(item => item.OperationId == pending.Plan.OperationId) == true;
        if (windows is null) Row("Windows", Unchecked(_windowsRefusal), state: "medium");
        else if (windows.Pending is not null) Row("Windows", restart ? "Restart your PC, then select Review recovery in Windows" : "A change didn't finish · select Review recovery in Windows", UndoKind.OpenWindowsRecovery, state: "medium");
        foreach (var profile in windows?.State?.Profiles ?? [])
            Row(ProfileName(profile.Id, profile.Controls?.Select(claim => claim.Target)), "Windows · " + profile.Selections.Length + (profile.Selections.Length == 1 ? " setting" : " settings"),
                windows!.Pending is null ? UndoKind.OpenWindowsProfile : UndoKind.None, profile.Id);

        if (bios != false) Row("BIOS", bios == true ? "BIOS settings changed" : CouldNotCheck, UndoKind.OpenBios, state: bios == true ? "safe" : "medium");

        var unavailable = windows is null || bios is null || gameRecovery is null || governorRecovery is null || rules is null || GovernorDisplay.State(rules) == "notResponding" || rules.Worker.HostRunning is null || rules.Summary.UnreadableRules is { Length: > 0 } || rules.Summary.RulesError is not null || rules.Summary.SecurityProblem is not (null or "missing")
            || games.Any(game => game.Worker.HostRunning is null);
        RestoreHeadline = restart ? "A Windows feature change needs a restart. After restarting, select Review recovery in Windows." : windows?.Pending is not null ? "A Windows change didn't finish. Select Review recovery in Windows."
            : unavailable ? _refusal ?? "Couldn't check everything. Reopen Undo to try again."
                : RestoreRows.Count > 0 ? "You have changes you can undo." : Nothing;
        RestoreState = windows?.Pending is not null || unavailable ? "medium" : RestoreRows.Count > 0 ? "safe" : "neutral";
    }

    private void AddRules(GovernorSnapshot? rules)
    {
        if (rules is null) { RestoreRows.Add(new UndoRow(AppRules, Unchecked(_rulesRefusal), "medium")); return; }
        var state = GovernorDisplay.State(rules);
        var changed = GovernorDisplay.Changed(rules);
        var kept = GovernorDisplay.Kept(rules);
        var leftover = GovernorDisplay.Apps(GovernorDisplay.Holding(rules));
        var retry = GovernorDisplay.CanRetry(rules, state) ? UndoKind.RetryRules : UndoKind.OpenProcesses;
        (string Text, UndoKind Kind)? row = state switch
        {
            "running" when changed > 0 => ("Running · " + GovernorDisplay.Count(changed) + " changed · Undo pauses every rule", UndoKind.PauseRules),
            "pausing" => ("Pausing · " + GovernorDisplay.StillHave(changed) + " rule settings", UndoKind.OpenProcesses),
            "paused" when kept > 0 => ("Paused · " + GovernorDisplay.Count(kept) + " kept a setting that couldn't be put back", retry),
            "off" when rules.Worker.HostRunning is null => ("Off · couldn't check that every app got its old settings back", UndoKind.OpenProcesses),
            "off" or "paused" when leftover > 0 => ((state == "off" ? "Off · " : "Paused · ") + GovernorDisplay.StillHave(leftover) + " rule settings", retry),
            "stopped" when leftover > 0 => ("Stopped · " + GovernorDisplay.StillHave(leftover) + " rule settings" + (rules.ScheduledTask?.Restarts == true ? " · starts again by itself within a minute" : "") + " · Undo pauses every rule", UndoKind.PauseRules),
            "notResponding" => ("Not responding" + (leftover > 0 ? " · " + GovernorDisplay.StillHave(leftover) + " rule settings" : ""), UndoKind.OpenProcesses),
            _ => null,
        };
        if (row is { } shown) RestoreRows.Add(new UndoRow(AppRules, shown.Text, state == "running" ? "safe" : "medium", shown.Kind));
    }

    private void AddProcessChanges()
    {
        try
        {
            if (App.Operations.FindLastJournal("process") is { } journal && ProcessControlEngine.ReadJournal(journal) is { Status: not ("restored" or "expired") } change)
                RestoreRows.Add(new UndoRow(Naming.FriendlyName(Path.GetFileNameWithoutExtension(change.Preview.Identity.ExecutablePath)), "Changed once in Running apps", "safe", UndoKind.ProcessChange, journal));
        }
        catch (Exception) { RestoreRows.Add(new UndoRow("Running app", "An earlier change can be undone", "medium", UndoKind.OpenProcesses)); }
        try
        {
            if (App.Operations.FindLastJournal("cpu") is not null) RestoreRows.Add(new UndoRow("Earlier CPU settings", "CPU cores changed", "safe", UndoKind.OpenProcesses));
        }
        catch (Exception) { RestoreRows.Add(new UndoRow("Earlier CPU settings", CouldNotCheck, "medium", UndoKind.OpenProcesses)); }
    }

    public async Task UndoAsync(UndoRow row)
    {
        if (Undoing || !row.HasAction || row.Opens) return;
        Undoing = true;
        UndoStatus = "Undoing " + row.Label;
        UndoDetail = "";
        try { (UndoStatus, UndoDetail) = await RunAsync(row); }
        catch (Exception error) { UndoStatus = "Couldn't undo " + row.Label; UndoDetail = error.Message; }
        finally { Undoing = false; }
        MarkStale();
        await RevalidateAsync();
    }

    private async Task<(string Status, string Detail)> RunAsync(UndoRow row)
    {
        var done = (row.Label + " is back to its old settings", "");
        switch (row.Kind)
        {
            case UndoKind.StopGame or UndoKind.RecoverGame:
                var session = row.Kind == UndoKind.StopGame ? await App.Operations.StopGameSessionAsync(row.Target!) : await App.Operations.RecoverGameSessionAsync(row.Target!);
                return GameSessionDisplay.Restored(session) ? done : (row.Label + ": " + SessionText(session), session.Error ?? string.Join("\n", session.State?.Errors ?? []));
            case UndoKind.PauseRules:
                await App.Operations.PolicyWorkerAsync("Pause");
                return ("App rules paused", "");
            case UndoKind.RetryRules:
                await App.Operations.RetryGovernorRestoreAsync();
                return GovernorDisplay.Holding(await App.Operations.ReadGovernorAsync()).Length > 0 ? ("Some settings still couldn't be put back", "") : done;
            case UndoKind.ProcessChange:
                using (RunningChanges.Begin())
                    return (await App.Operations.RestoreControlsAsync(row.Target!)).Status is "restored" or "expired" ? done
                        : ("Couldn't undo everything for " + row.Label, "Another app changed the settings or Windows blocked it.");
            default:
                return await new PerformanceProfilesViewModel().UndoAsync(row.Kind);
        }
    }

    private void BuildHistory(GameTuneSessionStatus? session, ProcessGovernorSessionStatus? governor, GameSessionEntry[] games, TweakRecovery? windows, GovernorSnapshot? rules)
    {
        HistoryRows.Clear();

        foreach (var group in (rules is null ? [] : GovernorDisplay.LeftAsSet(rules)).GroupBy(instance => (instance.RuleId, Key: GovernorDisplay.Key(instance.Process))))
        {
            var instance = group.First();
            HistoryRows.Add(new AuditRow("Recent", AppRules, "neutral", Naming.FriendlyName(Path.GetFileNameWithoutExtension(instance.Process.ExecutablePath)),
                ProcessControlEngine.LeftAsSet, Nothing, "neutral"));
        }

        var running = rules is not null && GovernorDisplay.State(rules) == "running";
        foreach (var group in (rules is null ? [] : GovernorDisplay.Holding(rules)).GroupBy(instance => (instance.RuleId, Key: GovernorDisplay.Key(instance.Process))))
        {
            var instance = group.First();
            var rule = rules!.Rules.FirstOrDefault(item => item.RuleId == instance.RuleId);
            var outcomes = group.Select(item => GovernorDisplay.Outcome(item, running && rule?.Enabled == true)).ToArray();
            HistoryRows.Add(new AuditRow("Now", AppRules, "neutral", Naming.FriendlyName(Path.GetFileNameWithoutExtension(instance.Process.ExecutablePath)),
                (rule?.Name ?? "Saved rule") + (outcomes.Contains("notPutBack") ? " · a setting couldn't be put back" : outcomes.All(item => item == "steppedBack") ? " · another app changed it, so the rule left it alone"
                    : outcomes.Contains("steppedBack") ? " · another app changed some of its settings, so the rule left those alone" : " · on for this app"), "Undo in Running apps", "low"));
        }

        var tuneUndo = session is null ? CouldNotCheck : RecoveryAvailable(session.Status, session.Restorable) switch { true => "Undo in Background limits", false => Nothing, null => CouldNotCheck };
        var restored = (session?.RestoredItems ?? []).Select(item => item.ProcessId).ToHashSet();
        foreach (var item in session is { DryRun: false } ? session.ChangedItems ?? [] : [])
        {
            HistoryRows.Add(new AuditRow("Recent", "Game priority", "low", DisplayName(item),
                "CPU priority " + Priority(item.OriginalPriorityClass) + " → " + Priority(item.AppliedPriorityClass),
                restored.Contains(item.ProcessId) ? "Done" : tuneUndo, "low"));
        }

        foreach (var item in session is { DryRun: false } ? session.RestoredItems ?? [] : [])
        {
            HistoryRows.Add(new AuditRow("Recent", "Game priority", "safe", DisplayName(item),
                "CPU priority back to " + Priority(item.RestoredPriorityClass),
                "Done", "safe"));
        }

        var restraints = governor is { DryRun: false } ? governor.ActiveRestraints?.Count ?? 0 : 0;
        if (restraints > 0)
        {
            HistoryRows.Add(new AuditRow("Recent", "Background limits", "medium",
                restraints + (restraints == 1 ? " background app" : " background apps"),
                "Lower priority while your game runs", RecoveryAvailable(governor!.Status, governor.Restorable) switch { true => "Undo in Background limits", false => Nothing, null => CouldNotCheck }, "low"));
        }

        foreach (var game in games.Where(game => game.Worker.State is not null))
        {
            var state = game.Worker.State!;
            HistoryRows.Add(new AuditRow(state.UpdatedAtUtc.ToLocalTime().ToString("g"), "Game session", "neutral",
                GameName(state), SessionText(game.Worker), GameSessionDisplay.Restored(game.Worker) ? "Done" : "Undo in Games", "neutral"));
        }

        foreach (var entry in (windows?.State?.History ?? []).AsEnumerable().Reverse())
        {
            var changes = entry.Changes.Length + (entry.Controls?.Length ?? 0);
            var active = windows!.State!.Profiles.FirstOrDefault(profile => profile.Id == entry.ProfileId);
            HistoryRows.Add(new AuditRow(entry.AtUtc.ToLocalTime().ToString("g"), "Windows", "neutral", "Windows",
                ProfileName(entry.ProfileId, active?.Controls?.Select(claim => claim.Target) ?? entry.Controls?.Select(change => change.Before)) + " · " + changes + (changes == 1 ? " change" : " changes"),
                active is not null ? "Undo in Windows" : Nothing, "neutral"));
        }
        OnPropertyChanged(nameof(HasHistory));
    }

    private const string Nothing = "Nothing to undo";
    private const string AppRules = "App rules";
    private const string CouldNotCheck = "Couldn't check";
    private static string Unchecked(string? refusal) => refusal ?? CouldNotCheck;

    private static string GameName(ProtectedSessionState state) => Naming.FriendlyName(Path.GetFileNameWithoutExtension(state.Preview.GamePath));

    private static string SessionText(ProtectedSessionStatus status)
    {
        if (AppLog.Refusal(status.Error) is { } refusal) return refusal;
        if (status.State is not { } state) return status.HostRunning == true ? "Preparing the session" : CouldNotCheck;
        if (status.HostRunning is null || status.Error is not null) return "Couldn't check this session";
        if (GameSessionDisplay.Restored(status)) return state.Games.Any(game => !game.Exited && game.Fields.Any(field => field.Status == "restartRequired"))
            ? "Settings put back · restart the game to clear its launch priorities" : "Settings put back";
        return status.HostRunning == false ? "Didn't finish undoing" : "Boost is on";
    }

    private static string ProfileName(string id, IEnumerable<TweakControlRead>? targets)
    {
        var file = targets?.FirstOrDefault(target => target.Address.Kind == "file-ownership")?.Address.Target;
        if (file is not null) return "File ownership: " + Path.GetFileName(file.StartsWith("selected:", StringComparison.Ordinal) ? file[9..] : file);
        if (id.StartsWith("file-permissions-", StringComparison.Ordinal)) return "File ownership";
        if (id.StartsWith("restore-point-", StringComparison.Ordinal)) return "Restore point limit";
        return id;
    }

    private static string DisplayName(SessionChangedItem item)
        => string.IsNullOrWhiteSpace(item.DisplayName) ? Naming.FriendlyName(item.ProcessName) : item.DisplayName!;

    private static string Priority(string? value) => value switch
    {
        "AboveNormal" => "Above normal",
        "BelowNormal" => "Below normal",
        "RealTime" => "Realtime",
        null or "" => "Normal",
        _ => value!,
    };

    private static bool? RecoveryAvailable(string? status, bool? restorable) => (status, restorable) switch
    {
        ("active" or "restorable" or "failed", true) => true,
        ("notFound" or "completed" or "active", false) => false,
        _ => null,
    };
}
