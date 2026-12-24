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
    private GovernorSnapshot? _shownRules;
    private string? _refusal, _sessionRefusal, _governorRefusal, _windowsRefusal, _rulesRefusal;

    private bool _closed, _unseen;

    public void Opened() { _closed = false; _unseen |= Undoing; }
    public void Closed() { _closed = true; _unseen = false; }

    protected override async Task LoadCoreAsync()
    {
        if (!Undoing && !_unseen) UndoStatus = UndoDetail = "";
        _windowsRefusal = _rulesRefusal = null;
        var sessionRead = App.Live.GetGameTuneSessionStatusAsync();
        var governorRead = App.Live.GetProcessGovernorSessionStatusAsync();
        var gamesRead = App.Operations.ReadGameSessionsAsync();
        var windowsRead = ReadWindowsAsync();
        var rulesRead = ReadRulesAsync();
        var biosRead = ReadBiosAsync();
        var savedRead = Task.Run(ReadSaved);
        var choicesRead = ReadChoicesAsync();
        var windows = await windowsRead;
        var rules = await rulesRead;
        var sessionResult = await sessionRead;
        var governorResult = await governorRead;
        var session = sessionResult.Value;
        var governor = governorResult.Value;
        var games = await gamesRead;
        var bios = await biosRead;
        var saved = await savedRead;
        var profiles = WindowsTweakPresentation.ProfileIds(await choicesRead, windows);
        _shownRules = rules;
        _sessionRefusal = AppLog.Refusal(sessionResult.Error);
        _governorRefusal = AppLog.Refusal(governorResult.Error);
        _refusal = _windowsRefusal ?? _rulesRefusal ?? _sessionRefusal ?? _governorRefusal ?? games.Select(game => AppLog.Refusal(game.Worker.Error)).FirstOrDefault(text => text is not null);

        BuildRestore(
            session?.DryRun == false || session?.Status == "notFound" ? RecoveryAvailable(session.Status, session.Restorable) : null,
            governor?.DryRun == false || governor?.Status == "notFound" ? RecoveryAvailable(governor.Status, governor.Restorable) : null, games, windows, rules, bios, saved, profiles);
        BuildHistory(session, governor, games, windows, rules, profiles);
        IsEmpty = false;
    }

    private async Task<TweakRecovery?> ReadWindowsAsync()
    {
        try { return await App.Operations.ReadWindowsRecoveryAsync(); } catch (Exception error) { _windowsRefusal = AppLog.Refusal(error.Message); return null; }
    }

    private static async Task<TweakChoiceFile?> ReadChoicesAsync()
    {
        try { return await App.Operations.ReadWindowsChoicesAsync(); } catch (Exception error) { AppLog.Write("undo", "Saved Windows choices couldn't be read: " + error.Message); return null; }
    }

    private static async Task<bool?> ReadBiosAsync()
    {
        try { return await Task.Run(BiosChanged); } catch (Exception error) { AppLog.Write("firmware", "Saved BIOS changes couldn't be read: " + error.Message); return null; }
    }

    private async Task<GovernorSnapshot?> ReadRulesAsync()
    {
        try { return await App.Operations.ReadGovernorAsync(); } catch (Exception error) { _rulesRefusal = AppLog.Refusal(error.Message); return null; }
    }

    private void BuildRestore(bool? gameRecovery, bool? governorRecovery, GameSessionEntry[] games, TweakRecovery? windows, GovernorSnapshot? rules, bool? bios, SavedRows saved, string[]? profiles)
    {
        RestoreRows.Clear();
        void Row(string label, string value, UndoKind kind = UndoKind.None, string? target = null, string state = "safe") => RestoreRows.Add(new UndoRow(label, value, state, kind, target));

        foreach (var game in games.Where(game => !GameSessionDisplay.Restored(game.Worker)))
        {
            var kind = game.Worker is { State: not null, HostRunning: not null } ? UndoKind.StopGame : UndoKind.OpenGames;
            Row(game.Worker.State is { } state ? GameName(state) : "Game session", SessionText(game.Worker), kind, game.SessionRoot, game.Worker is { HostRunning: true, Error: null } ? "safe" : "medium");
        }

        if (gameRecovery != false) Row("Game priority", gameRecovery == true ? "CPU priority changed" : Unchecked(_sessionRefusal), gameRecovery == true ? UndoKind.GamePriority : UndoKind.None, state: gameRecovery == true ? "safe" : "medium");
        if (governorRecovery != false) Row("Background limits", governorRecovery == true ? "Background apps limited" : Unchecked(_governorRefusal), governorRecovery == true ? UndoKind.BackgroundLimits : UndoKind.None, state: governorRecovery == true ? "safe" : "medium");
        if (saved.Priorities) Row("Background priorities", "Background apps lowered", UndoKind.BackgroundPriorities);
        AddRules(rules);
        foreach (var row in saved.Apps) RestoreRows.Add(row);

        var restart = windows?.Pending is { Phase: "awaiting-restart" } pending && windows.State?.History.Any(item => item.OperationId == pending.Plan.OperationId) == true;
        if (windows is null) Row("Windows", Unchecked(_windowsRefusal), state: "medium");
        else if (windows.Pending is not null) Row("Windows", restart ? "Restart your PC, then select Review recovery in Windows" : "A change didn't finish · select Review recovery in Windows", UndoKind.OpenWindowsRecovery, state: "medium");
        var owned = WindowsTweakPresentation.OwnedPaths(windows?.State);
        foreach (var profile in windows?.State?.Profiles ?? [])
        {
            var targets = profile.Controls?.Select(claim => claim.Target);
            var path = WindowsTweakPresentation.OwnedPaths(targets).FirstOrDefault();
            RestoreRows.Add(new UndoRow(WindowsTweakPresentation.ProfileName(profile.Id, profiles, targets), "Windows · " + profile.Selections.Length + (profile.Selections.Length == 1 ? " setting" : " settings")
                + (path is null ? "" : " · " + WindowsTweakPresentation.Folder(path, owned)), "safe", windows!.Pending is null ? UndoKind.OpenWindowsProfile : UndoKind.None, profile.Id, path));
        }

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
        var notPutBack = GovernorDisplay.NotPutBack(rules);
        var signIn = GovernorDisplay.SignIn(rules);
        var leftover = GovernorDisplay.Apps(GovernorDisplay.Holding(rules));
        var retry = GovernorDisplay.CanRetry(rules, state) ? UndoKind.RetryRules : UndoKind.OpenProcesses;
        (string Text, UndoKind Kind)? row = state switch
        {
            "running" when changed > 0 || notPutBack > 0 || signIn != "yes" => ("Running"
                + (changed > 0 ? " · " + GovernorDisplay.Count(changed) + " changed" : "")
                + (notPutBack > 0 ? " · " + GovernorDisplay.Count(notPutBack) + " kept a setting that couldn't be put back" : "")
                + (changed > 0 ? " · Undo pauses every rule" : "")
                + signIn switch { "yes" => "", "no" => " · won't start at sign-in" + StartRules, _ => " · couldn't confirm sign-in start" + StartRules },
                changed > 0 ? UndoKind.PauseRules : UndoKind.OpenProcesses),
            "pausing" => ("Pausing · " + GovernorDisplay.StillHave(changed) + " rule settings", UndoKind.OpenProcesses),
            "paused" when kept > 0 => ("Paused · " + GovernorDisplay.Count(kept) + " kept a setting that couldn't be put back", retry),
            "off" when rules.Worker.HostRunning is null => ("Off · couldn't check that every app got its old settings back", UndoKind.OpenProcesses),
            "off" or "paused" when leftover > 0 => ((state == "off" ? "Off · " : "Paused · ") + GovernorDisplay.StillHave(leftover) + " rule settings", retry),
            "stopped" when leftover > 0 => ("Stopped · " + GovernorDisplay.StillHave(leftover) + " rule settings" + (rules.ScheduledTask?.Restarts == true ? " · starts again by itself within a minute" : "") + " · Undo pauses every rule", UndoKind.PauseRules),
            "notResponding" => ("Not responding" + (leftover > 0 ? " · " + GovernorDisplay.StillHave(leftover) + " rule settings" : ""), UndoKind.OpenProcesses),
            _ => null,
        };
        if (row is { } shown) RestoreRows.Add(new UndoRow(AppRules, shown.Text, state == "running" && notPutBack == 0 && signIn == "yes" ? "safe" : "medium", shown.Kind));
    }

    private sealed record SavedRows(bool Priorities, UndoRow[] Apps);

    private static SavedRows ReadSaved()
    {
        var rows = new List<UndoRow>();
        try
        {
            if (App.Operations.FindLastJournal("process") is { } journal && ProcessControlEngine.ReadJournal(journal) is { Status: not ("restored" or "expired") } change)
                rows.Add(new UndoRow(Naming.FriendlyName(Path.GetFileNameWithoutExtension(change.Preview.Identity.ExecutablePath)), "Changed once in Running apps", "safe", UndoKind.ProcessChange, journal));
        }
        catch (Exception) { rows.Add(new UndoRow("Running app", "An earlier change can be undone", "medium", UndoKind.OpenProcesses)); }
        try
        {
            if (App.Operations.FindLastJournal("cpu") is not null) rows.Add(new UndoRow("Earlier CPU settings", "CPU cores changed", "safe", UndoKind.OpenProcesses));
        }
        catch (Exception) { rows.Add(new UndoRow("Earlier CPU settings", CouldNotCheck, "medium", UndoKind.OpenProcesses)); }
        return new SavedRows(App.Live.ProcessProfileRecovery is not null, rows.ToArray());
    }

    public async Task UndoAsync(UndoRow row)
    {
        if (Undoing || !row.HasAction || row.Opens) return;
        Undoing = true;
        UndoStatus = "Undoing " + row.Label;
        UndoDetail = "";
        try
        {
            try { (UndoStatus, UndoDetail) = await RunAsync(row); }
            catch (Exception error)
            {
                UndoStatus = "Couldn't undo " + row.Label;
                UndoDetail = row.Kind == UndoKind.StopGame ? GameSessionDisplay.Reason(error.Message) : error.Message;
                AppLog.Write("undo", error.Message);
            }
            await ReloadQuietlyAsync();
        }
        finally { _unseen |= _closed; Undoing = false; }
    }

    private async Task<(string Status, string Detail)> RunAsync(UndoRow row)
    {
        switch (row.Kind)
        {
            case UndoKind.StopGame:
                var session = await App.Operations.StopGameSessionAsync(row.Target!);
                var text = SessionText(session);
                return (text == PutBack ? row.Label + " is back to its old settings" : row.Label + ": " + text, GameSessionDisplay.Reason(session, "Undo"));
            case UndoKind.PauseRules:
                await App.Operations.PolicyWorkerAsync("Pause");
                var paused = await App.Operations.ReadGovernorAsync();
                return paused.Summary.Paused ? Titled(AppRules + " paused", GovernorDisplay.UndoResult(paused, _shownRules)) : ("Couldn't confirm app rules paused", "");
            case UndoKind.RetryRules:
                await App.Operations.RetryGovernorRestoreAsync();
                return Titled(row.Label, GovernorDisplay.UndoResult(await App.Operations.ReadGovernorAsync(), _shownRules));
            case UndoKind.ProcessChange:
                using (RunningChanges.Begin()) return Titled(row.Label, ProcessControlsViewModel.UndoResult(await App.Operations.RestoreControlsAsync(row.Target!)));
            default:
                return await new PerformanceProfilesViewModel().UndoAsync(row.Kind);
        }
    }

    private static (string Status, string Detail) Titled(string label, (string Status, string Detail) result) => (label + ": " + result.Status, result.Detail);

    private void BuildHistory(GameTuneSessionStatus? session, ProcessGovernorSessionStatus? governor, GameSessionEntry[] games, TweakRecovery? windows, GovernorSnapshot? rules, string[]? profiles)
    {
        HistoryRows.Clear();

        foreach (var group in (rules is null ? [] : GovernorDisplay.LeftAsSet(rules)).GroupBy(instance => (instance.RuleId, Key: GovernorDisplay.Key(instance.Process))))
        {
            var instance = group.First();
            HistoryRows.Add(new AuditRow("Recent", AppRules, "neutral", Naming.FriendlyName(Path.GetFileNameWithoutExtension(instance.Process.ExecutablePath)),
                ProcessControlEngine.LeftAsSet, Nothing, "neutral"));
        }

        foreach (var group in (rules is null ? [] : GovernorDisplay.Holding(rules)).GroupBy(instance => (instance.RuleId, Key: GovernorDisplay.Key(instance.Process))))
        {
            var instance = group.First();
            var rule = rules!.Rules.FirstOrDefault(item => item.RuleId == instance.RuleId);
            var outcomes = group.Select(item => GovernorDisplay.Outcome(item, GovernorDisplay.Enforces(rules!, item))).ToArray();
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

        var owned = WindowsTweakPresentation.OwnedPaths(windows?.State);
        foreach (var entry in (windows?.State?.History ?? []).AsEnumerable().Reverse())
        {
            var changes = entry.Changes.Length + (entry.Controls?.Length ?? 0);
            var active = windows!.State!.Profiles.FirstOrDefault(profile => profile.Id == entry.ProfileId);
            var targets = entry.Controls is { Length: > 0 } recorded ? recorded.Select(change => change.Before) : active?.Controls?.Select(claim => claim.Target);
            var path = WindowsTweakPresentation.OwnedPaths(targets).FirstOrDefault();
            HistoryRows.Add(new AuditRow(entry.AtUtc.ToLocalTime().ToString("g"), "Windows", "neutral", "Windows",
                WindowsTweakPresentation.ProfileName(entry.ProfileId, profiles, targets) + " · " + changes + (changes == 1 ? " change" : " changes") + (path is null ? "" : " · " + WindowsTweakPresentation.Folder(path, owned)),
                active is not null ? "Undo in Windows" : Nothing, "neutral", path));
        }
        OnPropertyChanged(nameof(HasHistory));
    }

    private const string Nothing = "Nothing to undo";
    private const string AppRules = "App rules";
    private const string PutBack = "Settings put back";
    private const string StartRules = " · select Start rules in Games > Running apps";
    private const string CouldNotCheck = "Couldn't check";
    private static string Unchecked(string? refusal) => refusal ?? CouldNotCheck;

    private static string GameName(ProtectedSessionState state) => Naming.FriendlyName(Path.GetFileNameWithoutExtension(state.Preview.GamePath));

    private static string SessionText(ProtectedSessionStatus status)
    {
        if (AppLog.Refusal(status.Error) is { } refusal) return refusal;
        if (status.State is not { } state) return status.HostRunning == true ? "Preparing the session" : GameSessionDisplay.OtherOwner(status.Error) ?? (status.Error is not null && GameSessionDisplay.Reason(status).Length == 0 ? GameSessionDisplay.Unreadable : CouldNotCheck);
        if (status.HostRunning is null) return "Couldn't check this session";
        if (GameSessionDisplay.Restored(status)) return (GameSessionDisplay.LeftAsSet(state) ? "Some settings were left as another program set them" : PutBack)
            + (GameSessionDisplay.NeedsRestart(state) ? " · restart the game to clear its launch priorities" : "");
        return status.HostRunning == false ? state.Status == "recoveryRequired" ? "Didn't finish undoing" : GameSessionDisplay.StoppedEarly
            : GameSessionDisplay.Unresponsive(status) ? GameSessionDisplay.NotResponding : GameSessionDisplay.BoostOn;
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
