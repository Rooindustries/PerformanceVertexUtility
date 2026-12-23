using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.Input;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class PerformanceProfilesViewModel : PageViewModelBase
{
    [ObservableProperty] private string _gameStatus = "No game running";
    [ObservableProperty] private string _gameStatusLevel = "neutral";
    [ObservableProperty] private int _appsCount;
    [ObservableProperty] private int _keepCount;
    [ObservableProperty] private int _quietCount;
    [ObservableProperty] private string _searchText = string.Empty;
    [ObservableProperty] private string _actionTitle = "Background priorities";
    [ObservableProperty] private string _actionDetail = "";
    [ObservableProperty] private string _restoreHint = "Nothing to undo";
    [NotifyPropertyChangedFor(nameof(CanRunProcessAction))]
    [NotifyPropertyChangedFor(nameof(CanApplyProcessProfile))]
    [ObservableProperty] private int _processPresetIndex;
    [ObservableProperty] private string _placementLabel = "Background apps on E-cores or CCD1, normal priority";
    [NotifyPropertyChangedFor(nameof(CanRunProcessAction))]
    [NotifyPropertyChangedFor(nameof(CanApplyProcessProfile))]
    [ObservableProperty] private bool _placementAvailable;
    [ObservableProperty] private string _placementReason = "Checking your CPU cores…";
    [NotifyPropertyChangedFor(nameof(CanRunProcessAction))]
    [NotifyPropertyChangedFor(nameof(CanApplyProcessProfile))]
    [NotifyPropertyChangedFor(nameof(CanSelectPreset))]
    [NotifyPropertyChangedFor(nameof(CanRestoreProfile))]
    [NotifyPropertyChangedFor(nameof(CanCheckMatchTune))]
    [NotifyPropertyChangedFor(nameof(CanStartMatchTune))]
    [NotifyPropertyChangedFor(nameof(CanRestoreMatchTune))]
    [NotifyPropertyChangedFor(nameof(CanCheckGovernor))]
    [NotifyPropertyChangedFor(nameof(CanStartGovernor))]
    [NotifyPropertyChangedFor(nameof(CanRestoreGovernor))]
    [ObservableProperty] private bool _actionBusy;
    [NotifyPropertyChangedFor(nameof(CanRestoreProfile))]
    [NotifyPropertyChangedFor(nameof(CanApplyProcessProfile))]
    [ObservableProperty] private bool _restoreAvailable;
    [NotifyPropertyChangedFor(nameof(CanStartMatchTune))]
    [ObservableProperty] private bool _hasGameRunning;
    [NotifyPropertyChangedFor(nameof(CanStartMatchTune))]
    [ObservableProperty] private bool _matchTuneReviewed;
    [ObservableProperty] private string _matchTuneStatus = "Not checked yet";
    [ObservableProperty] private string _matchTuneDetail =
        "";
    [ObservableProperty] private string _governorStatus = "Not checked yet";
    [ObservableProperty] private string _governorDetail =
        "";
    [NotifyPropertyChangedFor(nameof(CanRestoreMatchTune))]
    [ObservableProperty] private bool _matchTuneRestoreAvailable;
    [NotifyPropertyChangedFor(nameof(CanRestoreGovernor))]
    [ObservableProperty] private bool _governorRestoreAvailable;

    private string? _lastBackupPath;
    private string? _lastBackupId;
    private string? _lastBackupGeneration;
    private SessionRestoreEvidence? _matchTuneRestore;
    private GameTuneReview? _matchTuneReview;
    private (string Status, string Detail)? _matchTuneRefusal;
    private SessionRestoreEvidence? _governorRestore;

    private sealed record SessionRestoreEvidence(
        string Kind,
        string SessionId,
        string ProfileId,
        string SessionPath,
        string BackupManifestPath);

    private readonly List<GameAppRow> _all = new();
    private List<ProcessItem> _loadedProcesses = new();
    private string ProcessPreset => ProcessPresetIndex == 1 ? "placement" : "lower";
    public ObservableCollection<GameAppRow> Rows { get; } = new();
    [ObservableProperty] private bool recoverySetAside;
    public bool CanSelectPreset => !ActionBusy;
    public bool CanRunProcessAction => !ActionBusy && (ProcessPresetIndex == 0 || PlacementAvailable);
    public bool CanApplyProcessProfile => CanRunProcessAction && !RestoreAvailable && !App.Live.ProcessProfileRestorePending;
    public bool CanRestoreProfile => !ActionBusy && RestoreAvailable;
    public bool CanCheckMatchTune => !ActionBusy;
    public bool CanStartMatchTune => !ActionBusy && HasGameRunning && MatchTuneReviewed;
    public bool CanRestoreMatchTune => !ActionBusy && MatchTuneRestoreAvailable;
    public bool CanCheckGovernor => !ActionBusy;
    public bool CanStartGovernor => !ActionBusy;
    public bool CanRestoreGovernor => !ActionBusy && GovernorRestoreAvailable;

    protected override async Task LoadCoreAsync()
    {
        var placement = await App.Live.GetBackgroundPlacementResultAsync();
        if (placement.Error is null && !string.IsNullOrWhiteSpace(placement.Value))
        {
            using var placementDocument = JsonDocument.Parse(placement.Value);
            var value = placementDocument.RootElement;
            PlacementAvailable = value.TryGetProperty("available", out var available) && available.ValueKind == JsonValueKind.True;
            var failed = value.TryGetProperty("failed", out var unread) && unread.ValueKind == JsonValueKind.True;
            PlacementLabel = ExtractString(value, "label") + (PlacementAvailable || failed ? "" : " · Not available here");
            PlacementReason = failed ? ExtractString(value, "reason") ?? "Couldn't check your CPU cores." : "";
            if (failed) AppLog.Write("backend", PlacementReason);
        }
        else
        {
            PlacementAvailable = false;
            PlacementReason = placement.Error ?? "Couldn't check your CPU cores.";
        }
        var classificationResult = await App.Live.GetProcessClassificationResultAsync();
        var processes = classificationResult.Value?.Processes;
        if (processes is null || processes.Count == 0)
        {
            ErrorMessage = AppLog.Refusal(classificationResult.Error) ?? "Couldn't list running apps. Close and reopen the app to try again.";
            return;
        }

        var game = processes.FirstOrDefault(p => p.Category == "foregroundGame");
        if (game is not null)
        {
            HasGameRunning = true;
            GameStatus = Naming.FriendlyName(game.Name) + " running";
            GameStatusLevel = "safe";
        }
        else
        {
            HasGameRunning = false;
            GameStatus = "No game running";
            GameStatusLevel = "neutral";
        }

        _loadedProcesses = processes;
        BuildRows();
        var wasAvailable = RestoreAvailable;
        ReadRecovery();
        if (wasAvailable && !RestoreAvailable && !ActionBusy) (ActionTitle, ActionDetail) = ("Background priorities", "");
        if (!App.Live.ProcessProfileRestorePending && App.Live.TakeProcessRecoverySetAsideNotice()) RecoverySetAside = true;
        if (App.Live.TakeProcessApplyRecoveredNotice() && RestoreAvailable && !ActionBusy)
        {
            ActionTitle = "Last apply didn't finish";
            ActionDetail = "Some apps may still have the changes it made. Select Undo to put them back.";
        }
        if (!Quiet || wasAvailable != RestoreAvailable)
            RestoreHint = App.Live.ProcessProfileApplyFinishing ? "The last apply is still finishing"
                : App.Live.ProcessProfileRestorePending ? "Undo the last change first" : "";
        await RefreshSessionStatusesAsync();

        ApplyFilter();
        IsEmpty = _all.Count == 0;
    }

    private void ReadRecovery()
    {
        var savedRecovery = App.Live.ProcessProfileRecovery;
        _lastBackupPath = savedRecovery?.Path;
        _lastBackupId = savedRecovery?.Id;
        _lastBackupGeneration = savedRecovery?.Generation;
        RestoreAvailable = _lastBackupPath is not null;
        OnPropertyChanged(nameof(CanApplyProcessProfile));
    }

    internal async Task<(string Status, string Detail)> UndoAsync(UndoKind kind)
    {
        if (kind == UndoKind.BackgroundPriorities)
        {
            ReadRecovery();
            await RestoreProfileAsync();
            return (ActionTitle, ActionDetail);
        }
        await RefreshSessionStatusesAsync();
        if (kind == UndoKind.GamePriority)
        {
            if (CanRestoreMatchTune) await RestoreMatchTuneAsync();
            return (MatchTuneStatus, MatchTuneDetail);
        }
        if (CanRestoreGovernor) await RestoreGovernorAsync();
        return (GovernorStatus, GovernorDetail);
    }

    private void BuildRows()
    {
        _all.Clear();
        foreach (var p in _loadedProcesses
            .Where(p => p.Category != "windowsCore" && !Naming.IsNonActionable(p.Name)
                        && !LocalDisplayFilter.Default.IsHidden(Naming.FriendlyName(p.Name), p.Name, null))
            .OrderByDescending(p => p.WorkingSetBytes))
        {
            var (plan, state) = PlanFor(p);
            _all.Add(new GameAppRow(
                Naming.FriendlyName(p.Name),
                Naming.CategoryLabel(p.Category),
                FriendlyPriority(p.PriorityClass) + " · Memory " + (p.MemoryPriorityAvailable ? FriendlyMemoryPriority(p.MemoryPriority) : "unavailable"),
                p.CpuPercent.ToString("0.#", CultureInfo.InvariantCulture) + "%",
                Format.Bytes(p.WorkingSetBytes),
                plan,
                state));
        }

        AppsCount = _all.Count;
        KeepCount = _all.Count(r => r.Plan == "Excluded");
        QuietCount = _all.Count(r => r.PlanState == "low");
        ApplyFilter();
    }

    [RelayCommand]
    private async Task PreviewPlanAsync()
    {
        if (!CanRunProcessAction) return;
        ActionBusy = true;
        ActionTitle = "Reviewing changes";
        ActionDetail = "Checking running apps to see what will change.";
        try
        {
            var response = await App.Live.PreviewProcessProfileResultAsync(preset: ProcessPreset);
            if (response.Value is null || response.Error is not null)
            {
                ActionTitle = "Couldn't review changes";
                ActionDetail = response.Error ?? "Couldn't read the plan. Try again.";
                return;
            }
            if (!TryProcessPreview(response.Value, out var error))
            {
                ActionTitle = "Couldn't review changes";
                ActionDetail = error;
                return;
            }
            ActionTitle = "Ready to apply";
            ActionDetail = SummarizeProcessAction(response.Value, "Review is ready. Nothing has changed yet.");
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task ApplyProfileAsync()
    {
        if (!CanApplyProcessProfile) return;
        ActionBusy = true;
        ActionTitle = "Applying changes";
        ActionDetail = "Updating priorities for running apps.";
        try
        {
            using var running = RunningChanges.Begin();
            var response = await App.Live.ApplyProcessProfileResultAsync(preset: ProcessPreset);
            var recovery = response.RecoveryPath is null ? null : App.Live.ProcessProfileRecovery;
            if (recovery is not null && PathsEqual(response.RecoveryPath, recovery.Path))
            {
                _lastBackupPath = recovery.Path;
                _lastBackupId = recovery.Id;
                _lastBackupGeneration = recovery.Generation;
                RestoreAvailable = true;
                RestoreHint = "Undo the last change first";
            }
            else recovery = null;
            if (response.Value is null)
            {
                ActionTitle = "Couldn't confirm changes";
                ActionDetail = (response.Error ?? "Didn't get a result. Try again.")
                    + (recovery is null ? string.Empty : "\nSelect Undo to put back any apps that changed.");
                return;
            }
            if (!TryProcessAction(response.Value, "performance.applyProfile", out var result, out var error))
            {
                ActionTitle = "Couldn't confirm changes";
                ActionDetail = error;
                return;
            }
            var changed = CountArray(result, "result", "changedItems");
            var status = ExtractString(result, "status") ?? "unknown";
            if (response.Error is not null || changed is null || ProcessOutcomeBlocked(result))
            {
                ActionTitle = "Couldn't confirm changes";
                ActionDetail = response.Error ?? ExtractIssue(result, "errors") ?? "Couldn't confirm which apps changed. Check the list or select Undo.";
                return;
            }
            if (status == "success" && changed == 0)
            {
                ActionTitle = "Nothing needed changing";
                ActionDetail = SummarizeProcessAction(response.Value, "All matching apps already had these priorities.");
                return;
            }
            if (status == "success" && recovery is not null)
            {
                ActionTitle = "Changes applied";
                ActionDetail = SummarizeProcessAction(response.Value, "Applied the reviewed priority changes.");
                return;
            }
            ActionTitle = "Changes need attention";
            ActionDetail = SummarizeProcessAction(response.Value, "Some changes couldn't be confirmed. Select Undo to put them back.");
        }
        catch (InvalidOperationException error) when (error.Message == RunningChanges.Installing)
        {
            ActionTitle = "Couldn't confirm changes";
            ActionDetail = error.Message;
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task RestoreProfileAsync()
    {
        if (ActionBusy) return;
        var backup = _lastBackupPath;
        var recovery = string.IsNullOrWhiteSpace(backup) || string.IsNullOrWhiteSpace(_lastBackupId)
            ? null
            : new ProcessProfileRecovery(backup, _lastBackupId, _lastBackupGeneration);
        if (recovery is null || !recovery.Valid())
        {
            ActionTitle = "Nothing to undo";
            ActionDetail = "Apply changes first. Undo puts apps back to their original settings.";
            RestoreAvailable = false;
            RestoreHint = "Nothing to undo";
            return;
        }

        ActionBusy = true;
        ActionTitle = "Undoing changes";
        ActionDetail = "Putting changed apps back to their original priorities.";
        try
        {
            using var running = RunningChanges.Begin();
            var response = await App.Live.RestoreProcessProfileResultAsync(recovery);
            if (PathsEqual(response.RecoveryPath, recovery.Path) && !string.IsNullOrWhiteSpace(response.RecoveryGeneration))
            {
                _lastBackupGeneration = response.RecoveryGeneration;
                recovery = recovery with { Generation = response.RecoveryGeneration };
            }
            if (response.Value is null || response.Error is not null)
            {
                ActionTitle = "Couldn't confirm undo";
                ActionDetail = PageWords(response.Error ?? "Didn't get a result. Try again.", profile: true);
                return;
            }
            if (!TryProcessAction(response.Value, "performance.rollbackProfile", out var result, out var error))
            {
                ActionTitle = "Couldn't confirm undo";
                ActionDetail = error;
                return;
            }
            ActionDetail = SummarizeProcessAction(response.Value, "Some apps may not have been put back. Try Undo again.");
            if (recovery.RestoreCompleted(response.Value) && response.RecoveryPath is null)
            {
                ActionTitle = "Changes undone";
                _lastBackupPath = null;
                _lastBackupId = null;
                _lastBackupGeneration = null;
                RestoreAvailable = false;
                RestoreHint = "Nothing to undo";
            }
            else
            {
                ActionTitle = "Undo needs attention";
                RestoreAvailable = true;
                RestoreHint = "Backup is still saved so you can try Undo again";
            }
        }
        catch (InvalidOperationException error) when (error.Message == RunningChanges.Installing)
        {
            ActionTitle = "Couldn't confirm undo";
            ActionDetail = error.Message;
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task CheckMatchTuneAsync()
    {
        if (ActionBusy) return;
        ActionBusy = true;
        MatchTuneStatus = "Reviewing game priority";
        MatchTuneDetail = "Checking what will change. Nothing is changing yet.";
        SetMatchTuneReview(null);
        _matchTuneRefusal = null;
        try
        {
            var (response, review) = await App.Live.ReviewGameTuneSessionResultAsync(3, 1);
            if (response.Value is null || response.Error is not null || review is null
                || !SessionEnvelopeMatches(response.Value, "performance.gameTune.startSession", true))
            {
                MatchTuneStatus = "Couldn't review game priority";
                MatchTuneDetail = response.Error ?? "Couldn't read the review result. Try again.";
                return;
            }
            MatchTuneStatus = "Game priority ready";
            MatchTuneDetail = SummarizeSessionAction(response.Value, "Reviewed game priority. Nothing has changed yet.");
            SetMatchTuneReview(review);
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task StartMatchTuneAsync()
    {
        var review = _matchTuneReview;
        if (!CanStartMatchTune || review is null)
        {
            MatchTuneStatus = HasGameRunning ? "Review changes first" : "Start a game first";
            MatchTuneDetail = HasGameRunning
                ? "Select Review changes first so you can see what will change."
                : "You can review anytime, but game priority only starts while a game is running.";
            return;
        }

        SetMatchTuneReview(null);
        _matchTuneRefusal = null;
        ActionBusy = true;
        MatchTuneStatus = "Starting game priority";
        MatchTuneDetail = "Raising your game's priority while leaving streaming apps alone.";
        try
        {
            var response = await App.Live.StartGameTuneSessionResultAsync(review, 12, 2);
            var observedRecovery = ReadSessionRestoreEvidence(response.Value, "gameTune");
            if (response.Value is null || response.Error is not null
                || !SessionEnvelopeMatches(response.Value, "performance.gameTune.startSession", false))
            {
                MatchTuneStatus = "Couldn't start game priority";
                MatchTuneDetail = response.Error ?? "Couldn't confirm the session started. Try again.";
                SetMatchTuneRestore(observedRecovery ?? (_matchTuneRestore is not null && ValidateSessionRestoreEvidence(_matchTuneRestore) ? _matchTuneRestore : null));
                return;
            }
            MatchTuneStatus = SessionStatusTitle(response.Value, "Game priority finished");
            MatchTuneDetail = SummarizeSessionAction(response.Value, "Game priority ran and saved a backup of anything that changed.");
            if (ExtractString(response.Value, "status") == "refused")
            {
                _matchTuneRefusal = (MatchTuneStatus, MatchTuneDetail);
                SetMatchTuneRestore(_matchTuneRestore is not null && ValidateSessionRestoreEvidence(_matchTuneRestore) ? _matchTuneRestore : null);
                return;
            }
            SetMatchTuneRestore(observedRecovery);
            RestoreHint = MatchTuneRestoreAvailable ? "Undo is available" : "Nothing to undo";
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task RestoreMatchTuneAsync()
    {
        if (!CanRestoreMatchTune)
        {
            MatchTuneStatus = "Nothing to undo";
            MatchTuneDetail = "Start game priority first. Undo unlocks once anything changes.";
            MatchTuneRestoreAvailable = false;
            return;
        }

        var evidence = _matchTuneRestore;
        if (evidence is null || !ValidateSessionRestoreEvidence(evidence))
        {
            MatchTuneStatus = "Can't undo game priority";
            MatchTuneDetail = "Couldn't read the saved backup. Close and reopen the app to check again.";
            SetMatchTuneRestore(null);
            return;
        }

        ActionBusy = true;
        MatchTuneStatus = "Undoing game priority";
        MatchTuneDetail = "Putting your game and apps back to their original priorities.";
        try
        {
            var response = await App.Live.RestoreGameTuneSessionResultAsync(evidence.SessionId, evidence.SessionPath, evidence.BackupManifestPath);
            if (response.Value is null)
            {
                MatchTuneStatus = "Couldn't confirm undo";
                MatchTuneDetail = PageWords(response.Error ?? "Didn't get a result. Try again.", profile: false);
                SetMatchTuneRestore(ValidateSessionRestoreEvidence(evidence) ? evidence : null);
                return;
            }
            MatchTuneDetail = SummarizeSessionAction(response.Value, "Some apps may not be back to normal. Try Undo again.");
            if (response.Error is null && SessionRestoreCompleted(response.Value, evidence, "performance.gameTune.stopSession"))
            {
                MatchTuneStatus = "Game priority undone";
                SetMatchTuneRestore(null);
            }
            else
            {
                MatchTuneStatus = "Undo needs attention";
                if (DescribeGameTuneSkips(response.Value) is { } skips) MatchTuneDetail = skips;
                SetMatchTuneRestore(ValidateSessionRestoreEvidence(evidence) ? evidence : null);
            }
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task CheckGovernorAsync()
    {
        if (!CanCheckGovernor) return;
        ActionBusy = true;
        GovernorStatus = "Reviewing background limits";
        GovernorDetail = "Checking what will change. Nothing is changing yet.";
        try
        {
            var response = await App.Live.RunProcessGovernorSessionResultAsync(false, 3, 1, 250);
            if (response.Value is null || response.Error is not null
                || !SessionEnvelopeMatches(response.Value, "performance.governor.startSession", true))
            {
                GovernorStatus = "Couldn't review background limits";
                GovernorDetail = response.Error ?? "Couldn't read the review result. Try again.";
                return;
            }
            GovernorStatus = "Background limits ready";
            GovernorDetail = SummarizeSessionAction(response.Value, "Reviewed background limits. Nothing has changed yet.");
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task StartGovernorAsync()
    {
        if (!CanStartGovernor) return;
        ActionBusy = true;
        GovernorStatus = "Running background limits";
        GovernorDetail = "Watching for background apps using heavy CPU and lowering their priority.";
        try
        {
            var response = await App.Live.RunProcessGovernorSessionResultAsync(true, 12, 2, 250);
            var observedRecovery = ReadSessionRestoreEvidence(response.Value, "governor");
            if (response.Value is null || response.Error is not null
                || !SessionEnvelopeMatches(response.Value, "performance.governor.startSession", false))
            {
                GovernorStatus = "Couldn't start background limits";
                GovernorDetail = response.Error ?? "Couldn't confirm the session started. Try again.";
                SetGovernorRestore(observedRecovery ?? (_governorRestore is not null && ValidateSessionRestoreEvidence(_governorRestore) ? _governorRestore : null));
                return;
            }
            GovernorStatus = SessionStatusTitle(response.Value, "Background limits finished");
            GovernorDetail = SummarizeSessionAction(response.Value, "Background limits ran and put priorities back once CPU use dropped.");
            SetGovernorRestore(observedRecovery);
        }
        finally
        {
            ActionBusy = false;
        }
    }

    [RelayCommand]
    private async Task RestoreGovernorAsync()
    {
        if (!CanRestoreGovernor)
        {
            GovernorStatus = "Nothing to undo";
            GovernorDetail = "Start background limits first. Undo unlocks once anything changes.";
            GovernorRestoreAvailable = false;
            return;
        }

        var evidence = _governorRestore;
        if (evidence is null || !ValidateSessionRestoreEvidence(evidence))
        {
            GovernorStatus = "Can't undo background limits";
            GovernorDetail = "Couldn't read the saved backup. Close and reopen the app to check again.";
            SetGovernorRestore(null);
            return;
        }

        ActionBusy = true;
        GovernorStatus = "Undoing background limits";
        GovernorDetail = "Putting limited apps back to their original priorities.";
        try
        {
            var response = await App.Live.RestoreProcessGovernorSessionResultAsync(evidence.SessionId, evidence.SessionPath, evidence.BackupManifestPath);
            if (response.Value is null)
            {
                GovernorStatus = "Couldn't confirm undo";
                GovernorDetail = PageWords(response.Error ?? "Didn't get a result. Try again.", profile: false);
                SetGovernorRestore(ValidateSessionRestoreEvidence(evidence) ? evidence : null);
                return;
            }
            GovernorDetail = SummarizeSessionAction(response.Value, "Some apps may not be back to normal. Try Undo again.");
            if (response.Error is null && SessionRestoreCompleted(response.Value, evidence, "performance.governor.stopSession"))
            {
                GovernorStatus = "Background limits undone";
                SetGovernorRestore(null);
            }
            else
            {
                GovernorStatus = "Undo needs attention";
                SetGovernorRestore(ValidateSessionRestoreEvidence(evidence) ? evidence : null);
            }
        }
        finally
        {
            ActionBusy = false;
        }
    }

    private (string plan, string state) PlanFor(ProcessItem p)
    {
        if (p.Protected || p.Blocked || p.Protection == "protected") return ("Excluded", "neutral");
        if (ProcessPresetIndex == 1)
            return p.BackgroundPlacementEligible && PlacementAvailable ? ("Normal CPU + memory; background CPUs", "low") : ("Excluded", "neutral");
        if (p.Classification == "gameTarget") return ("Boost CPU · Memory Normal", "safe");
        if (p.Classification == "demotionCandidate") return ("Lower CPU · Memory Low", "low");
        return ("Watch", "neutral");
    }

    private static string FriendlyMemoryPriority(int? priority) => priority switch
    {
        1 => "Very low", 2 => "Low", 3 => "Medium", 4 => "Below normal", 5 => "Normal", _ => "unavailable"
    };

    partial void OnProcessPresetIndexChanged(int value)
    {
        ActionTitle = "Background priorities";
        ActionDetail = "";
        BuildRows();
    }

    private static string FriendlyPriority(string? priorityClass) => priorityClass switch
    {
        "AboveNormal" => "Above normal",
        "BelowNormal" => "Below",
        "RealTime" => "Realtime",
        "High" => "High",
        "Idle" => "Idle",
        null or "" => "Normal",
        _ => priorityClass!,
    };

    partial void OnSearchTextChanged(string value) => ApplyFilter();

    private void ApplyFilter()
    {
        var query = SearchText?.Trim();
        IEnumerable<GameAppRow> source = _all;
        if (!string.IsNullOrEmpty(query))
        {
            source = source.Where(r =>
                r.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                r.Role.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                r.Plan.Contains(query, StringComparison.OrdinalIgnoreCase));
        }

        Rows.SyncWith(source);
    }

    private async Task RefreshSessionStatusesAsync()
    {
        SetMatchTuneReview(null);
        var game = await App.Live.GetGameTuneSessionStatusResultAsync();
        var gameValid = game.Value is not null && game.Error is null
            && SessionEnvelopeMatches(game.Value, "performance.gameTune.sessionStatus", null);
        MatchTuneStatus = gameValid ? SessionStatusTitle(game.Value, "No active game priorities") : "Game priorities unavailable";
        MatchTuneDetail = gameValid
            ? SummarizeSessionAction(game.Value, "No game priority changes yet.")
            : game.Error ?? "Couldn't read game priority status. Try refreshing.";
        if (gameValid && ExtractString(game.Value, "sessionStatus") == "failed" && DescribeGameTuneSkips(game.Value) is { } skips)
            MatchTuneDetail = skips;
        if (_matchTuneRefusal is { } refusal)
        {
            (MatchTuneStatus, MatchTuneDetail) = refusal;
            _matchTuneRefusal = null;
        }
        var gameRecovery = ReadSessionRestoreEvidence(game.Value, "gameTune");
        SetMatchTuneRestore(gameRecovery ?? (!gameValid && _matchTuneRestore is not null && ValidateSessionRestoreEvidence(_matchTuneRestore) ? _matchTuneRestore : null));

        var governor = await App.Live.GetProcessGovernorSessionStatusResultAsync();
        var governorValid = governor.Value is not null && governor.Error is null
            && SessionEnvelopeMatches(governor.Value, "performance.governor.sessionStatus", null);
        GovernorStatus = governorValid ? SessionStatusTitle(governor.Value, "No active background limits") : "Background limits unavailable";
        GovernorDetail = governorValid
            ? SummarizeSessionAction(governor.Value, "No background limit changes yet.")
            : governor.Error ?? "Couldn't read background limits status. Try refreshing.";
        var governorRecovery = ReadSessionRestoreEvidence(governor.Value, "governor");
        SetGovernorRestore(governorRecovery ?? (!governorValid && _governorRestore is not null && ValidateSessionRestoreEvidence(_governorRestore) ? _governorRestore : null));
    }

    private static bool TryProcessAction(string json, string expectedAction, out JsonElement result, out string error)
    {
        result = default;
        error = "Couldn't read the result. Try again.";
        try
        {
            using var document = JsonDocument.Parse(json);
            result = document.RootElement.Clone();
            if (ExtractString(result, "actionId") != expectedAction) { error = "Got an unexpected response. Try again."; return false; }
            if (!TryExtractBool(result, out var dryRun, "dryRun") || dryRun)
            {
                error = "Couldn't confirm the changes. Check Undo or try again.";
                return false;
            }
            return true;
        }
        catch (Exception exception)
        {
            error = exception.Message;
            return false;
        }
    }

    private static bool TryProcessPreview(string json, out string error)
    {
        error = "Couldn't read the review result. Try again.";
        try
        {
            using var document = JsonDocument.Parse(json);
            var result = document.RootElement;
            if (ExtractString(result, "actionId") != "performance.previewProfile")
            {
                error = "Got an unexpected review response. Try again.";
                return false;
            }
            if (!TryExtractBool(result, out var dryRun, "dryRun") || !dryRun)
            {
                error = "Couldn't confirm the review. Try again.";
                return false;
            }
            if (string.Equals(ExtractString(result, "status"), "failed", StringComparison.OrdinalIgnoreCase))
            {
                error = ExtractIssue(result, "errors") ?? "Couldn't build the review. Try again.";
                return false;
            }
            return true;
        }
        catch (Exception exception)
        {
            error = exception.Message;
            return false;
        }
    }

    private static bool ProcessOutcomeBlocked(JsonElement root)
    {
        var status = ExtractString(root, "status");
        if (ExtractString(root, "result", "status") != status) return true;
        return root.TryGetProperty("errors", out var errors) &&
            (errors.ValueKind != JsonValueKind.Array || errors.EnumerateArray().Any(issue => ExtractBool(issue, "blocking")));
    }

    private static string SummarizeProcessAction(string? json, string fallback) => PageWords(ProcessSummary(json, fallback), profile: true);

    private static string SummarizeSessionAction(string? json, string fallback) => PageWords(SessionSummary(json, fallback), profile: false);

    private static string PageWords(string text, bool profile) => text
        .Replace("Run Undo again..", "Run Undo again.", StringComparison.Ordinal)
        .Replace("Run Undo again.", profile ? "Try Undo again once that app closes. Apply unlocks when Undo finishes." : "Try Undo again once that app closes.", StringComparison.Ordinal)
        .Replace("It resets when that app restarts.", profile ? "It resets when that app restarts. Try Undo again after that to unlock Apply." : "It resets when that app restarts. Try Undo again after that.", StringComparison.Ordinal);

    private static string ProcessSummary(string? json, string fallback)
    {
        if (string.IsNullOrWhiteSpace(json)) return fallback;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var resultSummary = ExtractString(root, "result", "summary");
            if (!string.IsNullOrWhiteSpace(resultSummary)) return resultSummary! + SummarizeControls(root);

            var status = ExtractString(root, "status");
            if (status is "failed" or "partial")
            {
                var issue = ExtractIssue(root, "errors") ?? ExtractIssue(root, "warnings");
                if (issue is not null) return issue;
            }
            var previewCount = root.TryGetProperty("preview", out var preview) && preview.ValueKind == JsonValueKind.Array ? preview.GetArrayLength() : 0;
            if (previewCount > 0) return (status ?? "Ready") + ": " + previewCount.ToString(CultureInfo.InvariantCulture) + " process control item" + (previewCount == 1 ? "" : "s") + " reviewed." + SummarizeControls(root);
        }
        catch
        {
        }

        return fallback;
    }

    private static string SummarizeControls(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object) return string.Empty;
        var isPreview = root.TryGetProperty("dryRun", out var dryRun) && dryRun.ValueKind == JsonValueKind.True;
        var actionId = ExtractString(root, "actionId");
        var isGameStatus = !isPreview && actionId == "performance.gameTune.sessionStatus";
        if (!isPreview && !isGameStatus && actionId?.EndsWith(".sessionStatus", StringComparison.Ordinal) == true) return string.Empty;
        var result = isGameStatus ? root : root.TryGetProperty("result", out var value) && value.ValueKind == JsonValueKind.Object ? value : default;
        JsonElement items;
        if (isPreview)
        {
            if (!root.TryGetProperty("preview", out items) || items.ValueKind != JsonValueKind.Array)
                root.TryGetProperty("skippedItems", out items);
        }
        else if (result.ValueKind == JsonValueKind.Object)
        {
            if (isGameStatus)
            {
                if (!result.TryGetProperty("restoredItems", out items) || items.ValueKind != JsonValueKind.Array || items.GetArrayLength() == 0)
                {
                    items = default;
                    var hasKept = result.TryGetProperty("leftAsSetItems", out var keptStatus) && keptStatus.ValueKind == JsonValueKind.Array && keptStatus.GetArrayLength() > 0;
                    var canShowApplied = ExtractString(root, "status") is "active" or "restorable" && !hasKept
                        && (!result.TryGetProperty("restoreAttempted", out var attempted) || attempted.ValueKind == JsonValueKind.False);
                    if (canShowApplied) result.TryGetProperty("changedItems", out items);
                }
            }
            else if (!result.TryGetProperty("changedItems", out items)) result.TryGetProperty("restoredItems", out items);
        }
        else root.TryGetProperty("changedItems", out items);
        var lines = new List<string>();
        if (items.ValueKind == JsonValueKind.Array)
        foreach (var item in items.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) continue;
            var fields = new List<string>();
            JsonElement changes;
            if (isPreview) item.TryGetProperty("controlChanges", out changes);
            else if (!item.TryGetProperty("restoredControls", out changes) || changes.ValueKind != JsonValueKind.Array)
            {
                if (!item.TryGetProperty("appliedControls", out changes) || changes.ValueKind != JsonValueKind.Array)
                    item.TryGetProperty("controlChanges", out changes);
            }
            if (changes.ValueKind == JsonValueKind.Array)
            foreach (var change in changes.EnumerateArray())
            {
                if (change.ValueKind != JsonValueKind.Object) continue;
                var blocked = change.TryGetProperty("blocked", out var block) && block.ValueKind == JsonValueKind.True;
                var outcome = ExtractString(change, "outcome");
                if (!isPreview && (blocked || outcome is { Length: > 0 } && outcome != "applied")) continue;
                var control = ExtractString(change, "control");
                var label = ControlLabel(control);
                var current = change.TryGetProperty("currentValue", out var from) ? ControlValue(control, from) : "unavailable";
                var proposed = change.TryGetProperty("proposedValue", out var to) ? ControlValue(control, to) : "unavailable";
                fields.Add(label + " " + current + " → " + proposed + (blocked ? " (skipped: " + ExtractString(change, "blockedReason") + ")" : string.Empty));
            }
            if (isPreview && item.TryGetProperty("leftAsSet", out var kept) && kept.ValueKind == JsonValueKind.Array)
            foreach (var left in kept.EnumerateArray())
            {
                if (left.ValueKind != JsonValueKind.Object) continue;
                var control = ExtractString(left, "control");
                fields.Add(ControlLabel(control) + " " + (left.TryGetProperty("currentValue", out var keptValue) ? ControlValue(control, keptValue) : "unavailable") + " (left as another program set it)");
            }
            if (fields.Count > 0) lines.Add((ExtractString(item, "processName") ?? "App") + ": " + string.Join("; ", fields));
            else if (isPreview && (ExtractString(item, "classification") == "protectedCompanion" ||
                item.TryGetProperty("reasonCodes", out var codes) && codes.ValueKind == JsonValueKind.Array && codes.EnumerateArray().Any(code => code.ValueKind == JsonValueKind.String && code.GetString() == "GAME_LAUNCHER_PROTECTED")) &&
                ExtractString(item, "reason") is { Length: > 0 } reason)
                lines.Add((ExtractString(item, "processName") ?? "App") + ": " + reason);
        }
        if (!isPreview && result.ValueKind == JsonValueKind.Object)
        {
            var summaryText = result.TryGetProperty("summary", out var summaryValue) && summaryValue.ValueKind == JsonValueKind.String
                ? summaryValue.GetString() ?? string.Empty : string.Empty;
            if (result.TryGetProperty("leftAsSetItems", out var kept) && kept.ValueKind == JsonValueKind.Array)
            {
                var entries = new List<string>();
                var complete = kept.GetArrayLength() > 0;
                foreach (var left in kept.EnumerateArray())
                {
                    if (left.ValueKind != JsonValueKind.Object || !left.TryGetProperty("processName", out var name) || name.ValueKind != JsonValueKind.String
                        || !left.TryGetProperty("control", out var controlValue) || controlValue.ValueKind != JsonValueKind.String
                        || !left.TryGetProperty("currentValue", out var current) || current.ValueKind is not (JsonValueKind.String or JsonValueKind.Number))
                    { complete = false; break; }
                    var control = controlValue.GetString();
                    var label = control switch { "priorityClass" => "CPU priority", "affinityMask" => "CPU affinity", "ioPriority" => "I/O priority",
                        "memoryPriority" => "memory priority", "gpuPriority" => "GPU priority", _ => control };
                    entries.Add(name.GetString() + " " + label + " (" + current.ToString() + ")");
                }
                if (!complete || !summaryText.Contains(" Left as another program set it: " + string.Join(", ", entries) + ".", StringComparison.Ordinal))
                foreach (var left in kept.EnumerateArray())
                {
                    if (left.ValueKind != JsonValueKind.Object) continue;
                    var control = ExtractString(left, "control");
                    lines.Add((ExtractString(left, "processName") ?? "App") + ": " + ControlLabel(control) + " " +
                        (left.TryGetProperty("currentValue", out var keptValue) ? ControlValue(control, keptValue) : "unavailable") + " (left as another program set it)");
                }
            }
            if (result.TryGetProperty("skippedItems", out var skipped) && skipped.ValueKind == JsonValueKind.Array)
            foreach (var item in skipped.EnumerateArray())
                if (item.ValueKind == JsonValueKind.Object && ExtractString(item, "reason") is { Length: > 0 } reason)
                {
                    var name = ExtractString(item, "processName");
                    if (name is { Length: > 0 } && item.TryGetProperty("processId", out var processId) && processId.ValueKind == JsonValueKind.Number
                        && processId.TryGetInt64(out var id) && summaryText.Contains(name + " (PID " + id.ToString(CultureInfo.InvariantCulture) + "): " + reason, StringComparison.Ordinal)) continue;
                    lines.Add((name ?? "App") + ": " + reason);
                }
        }
        return lines.Count == 0 ? string.Empty : "\n" + string.Join("\n", lines.Take(20)) + (lines.Count > 20 ? "\n" + (lines.Count - 20) + " more apps; see the list below." : string.Empty);
    }

    private static string ControlLabel(string? control)
        => control switch { "priorityClass" => "CPU", "memoryPriority" => "Memory", "ioPriority" => "I/O", "affinityMask" => "CPUs", "gpuPriority" => "GPU", _ => control ?? "Control" };

    private static string ControlValue(string? control, JsonElement value)
        => control == "memoryPriority" && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var memory) ? FriendlyMemoryPriority(memory) : value.ToString();

    private static string SessionStatusTitle(string? json, string fallback)
    {
        if (string.IsNullOrWhiteSpace(json)) return fallback;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var status = ExtractString(doc.RootElement, "status") ?? ExtractString(doc.RootElement, "sessionStatus");
            return status switch
            {
                "active" or "running" => "Running now",
                "restorable" => "Ready to undo",
                "completed" => "Last run finished",
                "failed" => "Needs attention",
                "notFound" => fallback,
                "preview" => "Plan ready",
                "refused" => "Not started",
                "rolledBack" or "restored" => "Undone",
                null or "" => fallback,
                _ => status!,
            };
        }
        catch
        {
            return fallback;
        }
    }

    private static string SessionSummary(string? json, string fallback)
    {
        if (string.IsNullOrWhiteSpace(json)) return fallback;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var resultSummary = ExtractString(root, "result", "summary");
            if (!string.IsNullOrWhiteSpace(resultSummary)) return resultSummary! + SummarizeControls(root);

            var status = ExtractString(root, "status") ?? ExtractString(root, "sessionStatus") ?? "ready";
            if (status == "notFound")
            {
                return "";
            }

            var changed = ExtractInt(root, "summary", "changedItemCount") ?? CountArray(root, "changedItems") ?? CountArray(root, "result", "changedItems") ?? 0;
            var restored = ExtractInt(root, "summary", "restoredItemCount") ?? CountArray(root, "restoredItems") ?? CountArray(root, "result", "restoredItems") ?? 0;
            var skipped = ExtractInt(root, "summary", "skippedItemCount") ?? CountArray(root, "skippedItems") ?? CountArray(root, "result", "skippedItems") ?? 0;
            var polls = ExtractInt(root, "summary", "pollCount") ?? CountArray(root, "polls") ?? 0;
            var kept = CountArray(root, "leftAsSetItems") ?? CountArray(root, "result", "leftAsSetItems") ?? 0;
            if (changed > 0 || restored > 0 || skipped > 0 || polls > 0 || kept > 0)
            {
                var label = status switch
                {
                    "preview" => "Review",
                    "completed" => "Finished",
                    "restorable" => "Ready to undo",
                    "rolledBack" or "restored" => "Undone",
                    "partial" => "Partly applied",
                    _ => char.ToUpperInvariant(status[0]) + status[1..],
                };
                return label + ": " +
                    changed.ToString(CultureInfo.InvariantCulture) + " changed, " +
                    restored.ToString(CultureInfo.InvariantCulture) + " restored, " +
                    skipped.ToString(CultureInfo.InvariantCulture) + " skipped across " +
                    polls.ToString(CultureInfo.InvariantCulture) + " checks." + SummarizeControls(root);
            }

            return ExtractIssue(root, "errors") ?? ExtractIssue(root, "warnings") ?? fallback;
        }
        catch
        {
        }

        return fallback;
    }

    private static string? DescribeGameTuneSkips(string? json)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (!root.TryGetProperty("skippedItems", out var skipped) || skipped.ValueKind != JsonValueKind.Array) return null;
            var lines = new List<string>();
            foreach (var item in skipped.EnumerateArray())
            {
                if (ExtractString(item, "outcome") == "alreadyClosed" || ExtractString(item, "reason") is not { Length: > 0 } reason) continue;
                var game = ExtractString(item, "processName") is { Length: > 0 } name ? name : "The game";
                foreach (var part in Regex.Split(PageWords(reason, profile: false), @"; (?=\w+: )"))
                {
                    var match = Regex.Match(part, @"^(priorityClass|affinityMask|ioPriority|memoryPriority|gpuPriority): (.+)$");
                    if (!match.Success)
                    {
                        lines.Add(game + ": " + part);
                        continue;
                    }
                    var setting = match.Groups[1].Value switch
                    {
                        "priorityClass" => "CPU priority",
                        "affinityMask" => "CPU affinity",
                        "ioPriority" => "I/O priority",
                        "memoryPriority" => "memory priority",
                        _ => "GPU priority",
                    };
                    lines.Add(game + " (" + setting + "): " + match.Groups[2].Value);
                }
            }
            return lines.Count == 0 ? null : string.Join("\n", lines);
        }
        catch
        {
            return null;
        }
    }

    private static string? ExtractIssue(JsonElement root, string property)
    {
        if (!root.TryGetProperty(property, out var issues) || issues.ValueKind != JsonValueKind.Array) return null;

        string? nextAction = null;
        foreach (var issue in issues.EnumerateArray())
        {
            var message = issue.ValueKind == JsonValueKind.String ? issue.GetString() : ExtractString(issue, "message");
            if (!string.IsNullOrWhiteSpace(message)) return message;
            var action = ExtractString(issue, "nextAction");
            if (!string.IsNullOrWhiteSpace(action)) nextAction ??= action;
        }
        return nextAction;
    }

    private void SetMatchTuneRestore(SessionRestoreEvidence? evidence)
    {
        _matchTuneRestore = evidence;
        MatchTuneRestoreAvailable = evidence is not null;
    }

    private void SetMatchTuneReview(GameTuneReview? review)
    {
        _matchTuneReview = review;
        MatchTuneReviewed = review is not null;
    }

    private void SetGovernorRestore(SessionRestoreEvidence? evidence)
    {
        _governorRestore = evidence;
        GovernorRestoreAvailable = evidence is not null;
    }

    private static bool SessionEnvelopeMatches(string json, string expectedAction, bool? expectedDryRun)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (ExtractString(root, "actionId") != expectedAction) return false;
            var status = ExtractString(root, "status") ?? ExtractString(root, "sessionStatus");
            if (string.IsNullOrWhiteSpace(status)) return false;
            if (status == "notFound" && expectedDryRun is null) return true;
            return TryExtractBool(root, out var dryRun, "dryRun")
                && (expectedDryRun is null || dryRun == expectedDryRun.Value);
        }
        catch
        {
            return false;
        }
    }

    private static SessionRestoreEvidence? ReadSessionRestoreEvidence(string? json, string kind)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var actionId = ExtractString(root, "actionId");
            var startAction = kind == "gameTune" ? "performance.gameTune.startSession" : "performance.governor.startSession";
            var statusAction = kind == "gameTune" ? "performance.gameTune.sessionStatus" : "performance.governor.sessionStatus";
            if (actionId != startAction && actionId != statusAction) return null;
            if (!TryExtractBool(root, out var dryRun, "dryRun") || dryRun) return null;
            if (!TryExtractBool(root, out var restorable, "restorable") || !restorable) return null;
            var sessionId = ExtractString(root, "sessionId");
            var profileId = ExtractString(root, "profileId");
            var sessionPath = ExtractString(root, "sessionPath");
            var backupPath = ExtractString(root, "backupManifestPath") ?? ExtractString(root, "backup", "location");
            if (string.IsNullOrWhiteSpace(sessionId)
                || string.IsNullOrWhiteSpace(profileId)
                || string.IsNullOrWhiteSpace(sessionPath)
                || string.IsNullOrWhiteSpace(backupPath)) return null;

            var evidence = new SessionRestoreEvidence(kind, sessionId, profileId, sessionPath, backupPath);
            return ValidateSessionRestoreEvidence(evidence) ? evidence : null;
        }
        catch
        {
            return null;
        }
    }

    private static bool ValidateSessionRestoreEvidence(SessionRestoreEvidence evidence)
    {
        if (!System.IO.File.Exists(evidence.SessionPath) || !System.IO.File.Exists(evidence.BackupManifestPath)) return false;
        try
        {
            using var sessionDoc = JsonDocument.Parse(RooIndustries.Optimizer.OperationFiles.ReadAllText(evidence.SessionPath));
            var session = sessionDoc.RootElement;
            if (ExtractString(session, "sessionId") != evidence.SessionId
                || ExtractString(session, "profileId") != evidence.ProfileId
                || !TryExtractBool(session, out var sessionDryRun, "dryRun") || sessionDryRun
                || !TryExtractBool(session, out var restorable, "restorable") || !restorable
                || !PathsEqual(ExtractString(session, "backupManifestPath"), evidence.BackupManifestPath)) return false;

            using var backupDoc = JsonDocument.Parse(RooIndustries.Optimizer.OperationFiles.ReadAllText(evidence.BackupManifestPath));
            var backup = backupDoc.RootElement;
            var expectedAction = evidence.Kind == "gameTune"
                ? "performance.gameTune.startSession"
                : "performance.governor.startSession";
            return ExtractString(backup, "actionId") == expectedAction
                && ExtractString(backup, "sessionId") == evidence.SessionId
                && ExtractString(backup, "profileId") == evidence.ProfileId
                && !string.IsNullOrWhiteSpace(ExtractString(backup, "backupId"))
                && TryExtractBool(backup, out var backupDryRun, "dryRun")
                && !backupDryRun
                && CountArray(backup, "snapshots") is > 0;
        }
        catch
        {
            return false;
        }
    }

    private static bool SessionRestoreCompleted(string json, SessionRestoreEvidence evidence, string expectedAction)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var resultStatus = ExtractString(root, "result", "status") ?? ExtractString(root, "status");
            return ExtractString(root, "actionId") == expectedAction
                && ExtractString(root, "sessionId") == evidence.SessionId
                && PathsEqual(ExtractString(root, "sessionPath"), evidence.SessionPath)
                && PathsEqual(ExtractString(root, "backupManifestPath"), evidence.BackupManifestPath)
                && TryExtractBool(root, out var dryRun, "dryRun")
                && !dryRun
                && resultStatus is "rolledBack" or "restored";
        }
        catch
        {
            return false;
        }
    }

    private static bool PathsEqual(string? left, string right)
    {
        if (string.IsNullOrWhiteSpace(left)) return false;
        try
        {
            return string.Equals(System.IO.Path.GetFullPath(left), System.IO.Path.GetFullPath(right), StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    private static int? ExtractInt(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return null;
            }
        }

        if (current.ValueKind == JsonValueKind.Number && current.TryGetInt32(out var value)) return value;
        if (current.ValueKind == JsonValueKind.String && int.TryParse(current.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out value)) return value;
        return null;
    }

    private static int? CountArray(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return null;
            }
        }

        return current.ValueKind == JsonValueKind.Array ? current.GetArrayLength() : null;
    }

    private static bool ExtractBool(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current)) return false;
        }
        return current.ValueKind == JsonValueKind.True || current.ValueKind == JsonValueKind.String && bool.TryParse(current.GetString(), out var value) && value;
    }

    private static bool TryExtractBool(JsonElement root, out bool value, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                value = false;
                return false;
            }
        }

        if (current.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            value = current.GetBoolean();
            return true;
        }
        if (current.ValueKind == JsonValueKind.String && bool.TryParse(current.GetString(), out value)) return true;
        value = false;
        return false;
    }

    private static string? ExtractString(string? json, params string[] path)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var doc = JsonDocument.Parse(json);
            return ExtractString(doc.RootElement, path);
        }
        catch
        {
            return null;
        }
    }

    private static string? ExtractString(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return null;
            }
        }

        return current.ValueKind == JsonValueKind.String ? current.GetString() : current.ToString();
    }
}
