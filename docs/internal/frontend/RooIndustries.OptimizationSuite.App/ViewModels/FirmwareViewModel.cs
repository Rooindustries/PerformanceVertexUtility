using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Globalization;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.Optimizer;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class FirmwareViewModel : ObservableObject
{
    public static string? WriteTestsPath { get; set; }
#if ROO_INDUSTRIES_TEST_HOOKS
    public static string Root => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_FIRMWARE_ROOT") is { Length: > 0 } fixture ? fixture : Path.Combine(RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot, "firmware");
#else
    public static string Root => Path.Combine(RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot, "firmware");
#endif
    private static FirmwareViewModel? _page;
    public static FirmwareViewModel ForPage() => _page ??= new();
    private bool _initialized;
    private bool _boardUnreadable;
    private string? _packageDirectory;
    private string? _sessionDirectory;
    private string? _reviewHash;
    private CancellationTokenSource? _setupCancellation;
    private readonly List<FirmwareSettingRow> _all = new();
    private readonly Dictionary<string, FirmwareVerificationMatch> _verificationMatches = new();
    [ObservableProperty] private string _board = "Reading motherboard details…";
    [ObservableProperty] private string _bios = "";
    [ObservableProperty] private string _packageText = "";
    [ObservableProperty] private string _message = "";
    [ObservableProperty] private string _search = "";
    [ObservableProperty] private bool _busy;
    [ObservableProperty] private bool _changedOnly;
    [ObservableProperty] private string _stage = "setup";
    [ObservableProperty] private string _resultStatus = "";
    [ObservableProperty] private int _changedCount;
    [ObservableProperty] private ObservableCollection<FirmwareSettingRow> _settings = new();
    [ObservableProperty] private ObservableCollection<FirmwareSettingRow> _experimentalSettings = new();
    [ObservableProperty] private bool _allowExperimentalEdits;
    public ObservableCollection<FirmwareChange> Changes { get; } = new();
    public ObservableCollection<FirmwareHistoryRow> History { get; } = new();
    public bool IsSetup => Stage == "setup";
    public bool IsEditing => Stage == "edit";
    public bool IsReview => Stage == "review";
    public bool IsResult => Stage == "result";
    public bool CanLoad => !Busy && (_packageDirectory is not null || !_boardUnreadable);
    public bool CanCancelSetup => _setupCancellation is not null;
    public string LoadLabel => _packageDirectory is null ? "Download tool (140 MB) and load BIOS" : "Load BIOS";
    public bool CanReview => !Busy && IsEditing && ChangedCount > 0;
    public bool CanApply => !Busy && IsReview && _reviewHash is not null;
    public bool CanRestart => !Busy && ResultStatus == "restartRequired";
    public bool CanVerify => !Busy && IsResult;
    public bool CanOpenFiles => !Busy && _sessionDirectory is not null;
    public bool HasFooter => CanOpenFiles || (!IsResult && Message.Length > 0);
    public bool CanStartOver => !Busy && !IsSetup;
    public bool HasUnsavedPicks => (IsEditing && ChangedCount > 0) || IsReview;
    public string? SessionDirectory => _sessionDirectory;
    public string ResultHeadline => Busy ? "Checking BIOS settings…" : ResultStatus switch
    {
        "restartRequired" => "Changes saved. Restart when ready.",
        "applied" => "Settings confirmed after restart.",
        "needsAttention" => "BIOS update needs attention.",
        "returned" => "Every setting already has its old value.",
        "importing" => "The last BIOS update was interrupted.",
        _ => "Couldn't finish checking your BIOS settings."
    };
    public string ChangesSummary => ChangedCount + (ChangedCount == 1 ? " change" : " changes");
    public string StepText => Stage switch { "setup" => "1\u00a0\u00a0Set\u00a0up\u00a0\u00a0·  2\u00a0\u00a0Edit\u00a0\u00a0·  3\u00a0\u00a0Review\u00a0\u00a0·  4\u00a0\u00a0Restart", "edit" => "2  Edit settings", "review" => "3  Review changes", _ => "4  Restart and check" };
    public string HistoryHelp => History.Count == 0 ? "No saved sessions yet" : "";
    public string ApplyLabel => "Apply " + Changes.Count + (Changes.Count == 1 ? " change" : " changes");
    public bool HasExperimentalSettings => ExperimentalSettings.Count > 0;
    public string ExperimentalSummary => "Experimental (" + ExperimentalSettings.Count + (ExperimentalSettings.Count == 1 ? " setting)" : " settings)");
    partial void OnAllowExperimentalEditsChanged(bool value)
    {
        foreach (var row in _all) row.CanEdit = !row.IsReadOnly && (value || !IsExperimentalRow(row));
        _reviewHash = null;
    }
    partial void OnBusyChanged(bool value) { RefreshActions(); OnPropertyChanged(nameof(ResultHeadline)); }
    partial void OnStageChanged(string value)
    {
        foreach (var name in new[] { nameof(IsSetup), nameof(IsEditing), nameof(IsReview), nameof(IsResult), nameof(StepText) }) OnPropertyChanged(name);
        RefreshActions();
    }
    partial void OnResultStatusChanged(string value) { RefreshActions(); OnPropertyChanged(nameof(ResultHeadline)); }
    partial void OnChangedCountChanged(int value) { OnPropertyChanged(nameof(ChangesSummary)); RefreshActions(); }
    partial void OnSearchChanged(string value) => Filter();
    partial void OnChangedOnlyChanged(bool value) => Filter();
    partial void OnMessageChanged(string value)
    {
        OnPropertyChanged(nameof(HasFooter));
        if (AppLog.Refusal(value) is not { } refusal) return;
        AppLog.Write("firmware", value);
        Message = refusal;
    }
    public void ShowError(string message)
    {
        if (message == Message) OnPropertyChanged(nameof(Message));
        else Message = message;
    }
    private void RefreshActions()
    {
        foreach (var name in new[] { nameof(CanLoad), nameof(CanCancelSetup), nameof(LoadLabel), nameof(CanReview), nameof(CanApply), nameof(CanRestart), nameof(CanVerify), nameof(CanOpenFiles), nameof(HasFooter), nameof(CanStartOver), nameof(HasUnsavedPicks), nameof(ApplyLabel) }) OnPropertyChanged(name);
    }
    private FirmwareWorkflow Workflow() => new(new ScewinProvider(_packageDirectory ?? throw new InvalidOperationException($"Select {LoadLabel} first to set up the tool.")), Path.Combine(Root, "sessions"));

    public async Task InitializeAsync() => await RunAsync(async () =>
    {
        if (_initialized) return;
        var identityRead = false;
        string? refusal = null;
        try
        {
            var identity = await Task.Run(ScewinProvider.CurrentIdentity);
            Board = identity.Board;
            var stamp = Regex.Match(identity.Bios, @" (?<date>\d{4}-\d{2}-\d{2})T[^ ]+$");
            Bios = stamp.Success && DateTime.TryParse(stamp.Groups["date"].Value, CultureInfo.InvariantCulture, DateTimeStyles.None, out var released)
                ? identity.Bios[..stamp.Index] + " · " + released.ToString("d MMM yyyy", CultureInfo.CurrentCulture) : identity.Bios;
            identityRead = true;
            _boardUnreadable = false;
        }
        catch (Exception error)
        {
            AppLog.Write("Motherboard details", error.Message);
            _boardUnreadable = true;
            Board = "Couldn't read your motherboard details";
            refusal = AppLog.Refusal(error.Message);
        }
        var config = Path.Combine(Root, "workspace.json");
        var workspace = await Task.Run(() =>
        {
            var saved = OperationFiles.ReadIfPresent<FirmwareWorkspace>(config);
            if (saved is null) return ((string Directory, FirmwarePackage Package)?)null;
            _ = new ScewinProvider(saved.PackageDirectory).PackageFingerprint;
            return (saved.PackageDirectory, OperationFiles.Read<FirmwarePackage>(Path.Combine(saved.PackageDirectory, "package.json")));
        });
        if (workspace is { } found)
        {
            _packageDirectory = found.Directory;
            PackageText = PackageStatus(found.Package);
            RefreshActions();
        }
        await LoadHistoryAsync();
        if (refusal is not null) Message = refusal;
        _initialized = identityRead;
    }, repeatErrors: false);

    public async Task SetUpAsync(string directory, FirmwarePackage reviewed) => await RunAsync(async () =>
    {
        _packageDirectory = await Task.Run(() => ScewinProvider.SetUp(directory, reviewed, Path.Combine(Root, "packages")));
        OperationFiles.Write(Path.Combine(Root, "workspace.json"), new FirmwareWorkspace(_packageDirectory));
        PackageText = PackageStatus(reviewed);
        Stage = "setup"; _sessionDirectory = null; _reviewHash = null;
        Message = "Package saved. Select Load BIOS to check your motherboard and save a backup.";
        RefreshActions();
    });

    public async Task LoadAsync() => await RunAsync(async () =>
    {
        if (_packageDirectory is null)
        {
            await LanguageCheck.RequireFullLanguageAsync();
            _setupCancellation = new CancellationTokenSource();
            RefreshActions();
            try
            {
                var setupCancellation = _setupCancellation;
                var progress = new Progress<string>(status => { if (_setupCancellation == setupCancellation) Message = status; });
                var directory = await new ScewinSetup().InstallAsync(Path.Combine(Root, "packages"), progress, _setupCancellation.Token);
                OperationFiles.Write(Path.Combine(Root, "workspace.json"), new FirmwareWorkspace(directory));
                _packageDirectory = directory;
                var package = OperationFiles.Read<FirmwarePackage>(Path.Combine(directory, "package.json"));
                PackageText = PackageStatus(package);
                _setupCancellation.Token.ThrowIfCancellationRequested();
            }
            finally
            {
                _setupCancellation.Dispose();
                _setupCancellation = null;
                RefreshActions();
            }
        }
        Message = "Reading your BIOS and saving a backup…";
        var workflow = Workflow();
        _sessionDirectory = await Task.Run(workflow.Load);
        var session = _sessionDirectory;
        await LoadEditorAsync(await Task.Run(() => workflow.Read(session)));
        Message = "Pick only the settings you want to change. Your original BIOS is backed up.";
        await LoadHistoryAsync();
    });
    public void CancelSetup() => _setupCancellation?.Cancel();
    private static string PackageStatus(FirmwarePackage package) => (package.Version == "Not specified" ? "SCEWIN" : "SCEWIN " + package.Version) + " · Ready";
    private async Task LoadEditorAsync(FirmwareScript script)
    {
        _reviewHash = null;
        foreach (var row in _all) row.PropertyChanged -= SettingChanged;
        _all.Clear();
        _verificationMatches.Clear();
        foreach (var question in script.Questions)
        {
            var row = new FirmwareSettingRow(question);
            row.PropertyChanged += SettingChanged;
            _all.Add(row);
        }
        foreach (var skipped in script.ExcludedQuestions) _all.Add(FirmwareSettingRow.ReadOnly(skipped));
        ApplyWriteTests(_all, await Task.Run(() => ReadWriteTests(_sessionDirectory)));
        AllowExperimentalEdits = false;
        ChangedCount = 0; Stage = "edit"; ResultStatus = ""; Search = ""; ChangedOnly = false; Filter();
        await LoadVerificationAsync(script, _sessionDirectory);
    }
    private void SettingChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(FirmwareSettingRow.Selection)) return;
        _reviewHash = null;
        ChangedCount = _all.Count(r => r.Changed);
        foreach (var row in _all)
        {
            if (row.IsExperimental) continue;
            if (row.Changed)
                row.SetVerification("Not tested", "This selected value has not been tested.", false);
            else if (_verificationMatches.TryGetValue(row.Question.Id, out var match))
                ApplyVerification(row, match);
            row.CanEdit = !row.IsReadOnly && (AllowExperimentalEdits || !IsExperimentalRow(row));
        }
    }
    private void Filter()
    {
        var settings = new List<FirmwareSettingRow>();
        var experimental = new List<FirmwareSettingRow>();
        foreach (var row in _all.Where(row => MatchesFilter(row, Search, ChangedOnly)))
        {
            row.CanEdit = !row.IsReadOnly && (AllowExperimentalEdits || !IsExperimentalRow(row));
            if (IsExperimentalRow(row)) experimental.Add(row);
            else settings.Add(row);
        }
        if (!Settings.SequenceEqual(settings)) Settings = new(settings);
        if (!ExperimentalSettings.SequenceEqual(experimental)) ExperimentalSettings = new(experimental);
        OnPropertyChanged(nameof(HasExperimentalSettings));
        OnPropertyChanged(nameof(ExperimentalSummary));
    }
    private static FirmwareWriteTestMatch? ReadWriteTests(string? sessionDirectory)
    {
        try
        {
            if (WriteTestsPath is null || sessionDirectory is null || !File.Exists(WriteTestsPath)) return null;
            var session = OperationFiles.Read<FirmwareSession>(Path.Combine(sessionDirectory, "session.json"));
            return FirmwareWriteTests.Read(WriteTestsPath).For(session.Identity);
        }
        catch (Exception error) when (error is IOException or InvalidDataException or System.Text.Json.JsonException or UnauthorizedAccessException) { return null; }
    }
    public static void ApplyWriteTests(IEnumerable<FirmwareSettingRow> rows, FirmwareWriteTestMatch? tests)
    {
        if (tests is null) return;
        var all = rows.ToArray();
        var unique = all.GroupBy(row => FirmwareScript.NamePattern(row.Name), StringComparer.Ordinal).Where(group => group.Count() == 1).Select(group => group.Key).ToHashSet(StringComparer.Ordinal);
        foreach (var row in all)
        {
            if (row.IsReadOnly) continue;
            var pattern = FirmwareScript.NamePattern(row.Name);
            if (!tests.ById.TryGetValue(row.Question.Id, out var result) && !tests.ByName.TryGetValue(row.Name.Trim(), out result)
                && !(tests.ByNamePattern is { } drifting && pattern != row.Name.Trim() && unique.Contains(pattern) && drifting.TryGetValue(pattern, out result))) continue;
            var where = tests.SameBoard ? "on this motherboard and BIOS version" : "on the motherboards tested so far (" + tests.Source + "); this motherboard has not been tested";
            var (status, reason) = result.Outcome switch
            {
                FirmwareWriteOutcomes.SideEffects => ("Changes other settings", "Changing this also changed or hid " + result.AffectedCount + " other " + (result.AffectedCount == 1 ? "setting" : "settings") + " " + where + ": " + string.Join(", ", result.Affects ?? []) + (result.AffectedCount > (result.Affects?.Length ?? 0) ? " and more." : ".")),
                FirmwareWriteOutcomes.Risky => ("Too risky to test", "This was not tested because a wrong value could lock the PC, clear security keys or damage the firmware."),
                FirmwareWriteOutcomes.Protected => ("Can't be changed here", "This motherboard locks this setting behind its BIOS password, so SCEWIN cannot write it."),
                FirmwareWriteOutcomes.Rejected => ("Can't be changed here", "SCEWIN refused a test value for this setting " + where + "."),
                _ => ("Did not change", "A test value was accepted but the BIOS kept the old value " + where + "."),
            };
            row.SetVerification(status, reason, false);
            row.IsExperimental = true;
        }
    }
    public static bool IsExperimentalRow(FirmwareSettingRow row) => row.IsExperimental || ShouldCollapse(row);
    public static (FirmwareSettingRow[] Normal, FirmwareSettingRow[] Experimental) Split(IEnumerable<FirmwareSettingRow> rows)
    {
        var all = rows.ToArray();
        return (all.Where(row => !IsExperimentalRow(row)).ToArray(), all.Where(IsExperimentalRow).ToArray());
    }
    public static Dictionary<string, string> ReviewSelections(IEnumerable<FirmwareSettingRow> rows, Func<FirmwareSettingRow, bool> changed, bool allowExperimental)
        => rows.Where(row => !row.IsReadOnly && (allowExperimental || !row.IsExperimental) && changed(row)).ToDictionary(row => row.Question.Id, row => row.Selection);
    public static bool MatchesFilter(FirmwareSettingRow row, string search, bool changedOnly)
        => (!changedOnly || row.Changed) && (row.Name + " " + row.Help).Contains(search.Trim(), StringComparison.OrdinalIgnoreCase);
    public static bool ShouldCollapse(FirmwareSettingRow row) => row.IsTestedUnchanged && !row.Changed;

    public async Task ReviewAsync() => await RunAsync(async () =>
    {
        if (_sessionDirectory is null) return;
        var workflow = Workflow();
        var script = workflow.Read(_sessionDirectory);
        var selected = ReviewSelections(_all, r => script.Validate(r.Question, r.Selection) != script.Validate(r.Question, r.Question.Current), AllowExperimentalEdits);
        _reviewHash = await Task.Run(() => workflow.Review(_sessionDirectory, selected));
        ShowReview();
    });
    private void ShowReview()
    {
        var review = OperationFiles.Read<FirmwareReview>(Path.Combine(_sessionDirectory!, "review.json"), _reviewHash);
        Changes.Clear(); foreach (var change in review.Changes) Changes.Add(change);
        Stage = "review";
        Message = "These settings will be written to your motherboard. A wrong BIOS setting can stop your PC from starting; your backup can only be restored while your PC can start and the BIOS tool still works.";
        RefreshActions();
    }
    public void EditAgain() { if (Busy) return; Stage = "edit"; _reviewHash = null; Message = "Edit your picks, then select Review changes again."; RefreshActions(); }
    public async Task StartOverAsync() => await RunAsync(async () =>
    {
        foreach (var row in _all) row.PropertyChanged -= SettingChanged;
        _all.Clear();
        _verificationMatches.Clear();
        Changes.Clear();
        _sessionDirectory = null; _reviewHash = null;
        AllowExperimentalEdits = false;
        ChangedCount = 0; ResultStatus = ""; Search = ""; ChangedOnly = false; Filter();
        Stage = "setup";
        Message = "";
        await LoadHistoryAsync();
    });
    public async Task ApplyAsync() => await RunAsync(async () =>
    {
        if (!IsReview || _sessionDirectory is null || _reviewHash is null) return;
        using (RunningChanges.Begin())
        {
            Message = "Writing the reviewed changes to the BIOS. Keep the app open until it's done. You can use other pages while it runs.";
            var journal = await Task.Run(() => Workflow().Apply(_sessionDirectory, _reviewHash));
            ShowResult(journal);
        }
        await LoadHistoryAsync();
    });
    public async Task VerifyAsync() => await RunAsync(async () =>
    {
        if (_sessionDirectory is null) return;
        ResultStatus = "";
        Message = "Reading the current BIOS values…";
        ShowResult(await Task.Run(() => Workflow().Verify(_sessionDirectory))); await LoadHistoryAsync();
    });
    public async Task UndoAsync() => await RunAsync(async () =>
    {
        if (_sessionDirectory is null) return;
        var workflow = Workflow();
        if (await Task.Run(() => workflow.ReviewUndo(_sessionDirectory)) is not { } directory)
        {
            ResultStatus = "returned"; Message = "Nothing was written.";
            return;
        }
        _sessionDirectory = directory;
        await LoadEditorAsync(await Task.Run(() => workflow.Read(directory)));
        _reviewHash = OperationFiles.HashFile(Path.Combine(_sessionDirectory, "review.json"));
        var review = OperationFiles.Read<FirmwareReview>(Path.Combine(_sessionDirectory, "review.json"), _reviewHash);
        foreach (var change in review.Changes) _all.Single(r => r.Question.Id == change.Id).Selection = change.After;
        _reviewHash = OperationFiles.HashFile(Path.Combine(_sessionDirectory, "review.json"));
        ShowReview(); await LoadHistoryAsync();
    });
    public async Task OpenHistoryAsync(FirmwareHistoryRow row) => await RunAsync(async () =>
    {
        _sessionDirectory = row.Directory;
        var workflow = Workflow();
        var script = await Task.Run(() => workflow.Read(row.Directory));
        var journal = Path.Combine(_sessionDirectory, "journal.json");
        if (OperationFiles.ReadIfPresent<FirmwareJournal>(journal) is { } saved) ShowResult(saved);
        else { await LoadEditorAsync(script); Message = "Loaded your saved backup. Current BIOS settings will be checked before applying."; }
    });
    private void ShowResult(FirmwareJournal journal)
    {
        ResultStatus = journal.Status;
        Message = journal.Status == "importing" ? "The last BIOS update was interrupted. Select Check current settings before making another change." : journal.Message;
        Stage = "result";
    }
    public async Task OpenSettingsAsync() => await RunAsync(async () =>
    {
        if (_sessionDirectory is null) return;
        var workflow = Workflow(); var directory = _sessionDirectory;
        await LoadEditorAsync(await Task.Run(() => workflow.Read(directory)));
        Message = "Pick only the settings you want to change. Settings that couldn't be changed are in the Experimental section below.";
    });
    private async Task LoadVerificationAsync(FirmwareScript script, string? sessionDirectory)
    {
        if (sessionDirectory is null || _packageDirectory is null) return;
        var verificationRoot = Path.Combine(Root, "verification");
        if (!Directory.Exists(verificationRoot)) return;
        var packageDirectory = _packageDirectory;
        IReadOnlyList<FirmwareVerificationMatch> matching;
        try
        {
            matching = await Task.Run(async () =>
            {
                var session = OperationFiles.Read<FirmwareSession>(Path.Combine(sessionDirectory, "session.json"));
                var originalPath = Path.Combine(sessionDirectory, "original.txt");
                if (OperationFiles.HashFile(originalPath) != session.BackupHash) return Array.Empty<FirmwareVerificationMatch>();
                var currentIdentity = ScewinProvider.CurrentIdentity();
                var packageFingerprint = new ScewinProvider(packageDirectory).PackageFingerprint;
                return await new FirmwareVerificationStore(verificationRoot).ReadMatchingTrialsAsync(currentIdentity, packageFingerprint, originalPath);
            });
        }
        catch { matching = Array.Empty<FirmwareVerificationMatch>(); }
        _verificationMatches.Clear();
        foreach (var match in matching)
        {
            var trial = match.Trial;
            var binding = trial.Binding;
            var question = script.Questions.SingleOrDefault(item => item.Id == (match.CurrentQuestionId.Length > 0 ? match.CurrentQuestionId : binding.QuestionId));
            if (question is null || trial.BaselineValue == trial.TestValue || script.Validate(question, question.Current) != trial.BaselineValue) continue;
            _verificationMatches[question.Id] = match;
        }
        foreach (var row in _all)
        {
            if (!row.Changed && _verificationMatches.TryGetValue(row.Question.Id, out var match))
                ApplyVerification(row, match);
            else if (row.Changed)
                row.SetVerification("Not tested", "This selected value has not been tested.", false);
        }
        Filter();
    }
    private static void ApplyVerification(FirmwareSettingRow row, FirmwareVerificationMatch match)
    {
        var description = DescribeVerification(match, row.Question);
        row.SetVerification(description.Status, description.Reason, description.CanCollapse && !row.Changed);
        row.IsExperimental = description.Experimental;
    }
    public static FirmwareVerificationPresentation DescribeVerification(FirmwareVerificationMatch match, FirmwareQuestion question)
    {
        if (!match.Matches) return new("Not tested", MatchReason(match.CurrentStatus), false);
        var trial = match.Trial;
        var value = question.DisplayValue(trial.TestValue);
        var behavior = trial.Evidence.LastOrDefault(e => e.Phase == FirmwareEvidencePhases.Behavior);
        return trial.Status switch
        {
            FirmwareTrialStatuses.ValueStored => new("Value saved", "Tested " + value + "; the value was read back before restart. The effect is untested.", false),
            FirmwareTrialStatuses.PersistedAfterRestart => new("Restart checked", "Tested " + value + "; the value remained after restart. The effect is untested.", false),
            FirmwareTrialStatuses.ActualBehaviorVerified when trial.ConfirmedUnchanged => new("Did not change", "Tested " + value + "; no behavior change was observed and the original value was restored.", true),
            FirmwareTrialStatuses.ActualBehaviorVerified when trial.EffectVerified => new("Effect verified", "Tested " + value + ". " + (string.IsNullOrWhiteSpace(behavior?.Output) ? "The observed effect was recorded." : behavior.Output), false),
            FirmwareTrialStatuses.ActualBehaviorVerified => new("Not tested", "The behavior evidence was incomplete or inconclusive.", false),
            FirmwareTrialStatuses.UnchangedImmediately when trial.RestorationComplete => new("Did not change", "Tested " + value + "; SCEWIN accepted it but the BIOS kept the old value.", false, true),
            FirmwareTrialStatuses.UnchangedImmediately => new("Not tested", "Tested " + value + "; the value did not change before restart, so testing is incomplete.", false),
            FirmwareTrialStatuses.WriteRejected when trial.RestorationComplete => new("Can't be changed here", "SCEWIN could not write tested value " + value + " on this motherboard.", false, true),
            FirmwareTrialStatuses.WriteRejected => new("Not tested", "The write for tested value " + value + " was rejected.", false),
            FirmwareTrialStatuses.Inconclusive => new("Not tested", "The test for value " + value + " was inconclusive.", false),
            _ => new("Not tested", "This setting has not been tested.", false)
        };
    }
    private static string MatchReason(string status) => status switch
    {
        FirmwareVerificationMatchStatuses.DifferentMachine => "This test belongs to a different PC.",
        FirmwareVerificationMatchStatuses.DifferentBoard => "This test belongs to a different motherboard.",
        FirmwareVerificationMatchStatuses.DifferentBios => "This test belongs to a different BIOS.",
        FirmwareVerificationMatchStatuses.DifferentPackage => "This test belongs to a different SCEWIN package.",
        FirmwareVerificationMatchStatuses.DifferentProfile => "Your current BIOS settings don't match the tested setup.",
        FirmwareVerificationMatchStatuses.Unavailable => "The saved BIOS backup for this test is missing or can't be read.",
        _ => "Couldn't match your current BIOS to this test."
    };
    private async Task LoadHistoryAsync()
    {
        History.Clear();
        var rows = await Task.Run(() =>
        {
            var found = new List<FirmwareHistoryRow>();
            var sessions = Path.Combine(Root, "sessions");
            if (!Directory.Exists(sessions)) return found;
            foreach (var directory in Directory.GetDirectories(sessions).OrderByDescending(Directory.GetCreationTimeUtc))
            {
                var sessionFile = Path.Combine(directory, "session.json");
                var session = OperationFiles.ReadIfPresent<FirmwareSession>(sessionFile);
                if (session is null) continue;
                var journalFile = Path.Combine(directory, "journal.json");
                var journal = OperationFiles.ReadIfPresent<FirmwareJournal>(journalFile);
                var state = journal?.Status switch { "restartRequired" => "Restart pending", "applied" => "Confirmed after restart", "importing" => "Update interrupted", "needsAttention" => "Needs checking", _ => "Original backup" };
                found.Add(new(directory, session.CreatedAt.ToLocalTime().ToString("g") + " · " + state));
            }
            return found;
        });
        foreach (var row in rows) History.Add(row);
        OnPropertyChanged(nameof(HistoryHelp));
    }
    private async Task RunAsync(Func<Task> operation, bool repeatErrors = true)
    {
        if (Busy) return;
        Busy = true;
        try { await operation(); }
        catch (OperationCanceledException) { ShowError($"Download canceled. Select {LoadLabel} when you're ready to try again."); }
        catch (Exception ex) when (repeatErrors) { ShowError(ex.Message); }
        catch (Exception ex) { Message = ex.Message; }
        finally { Busy = false; }
    }
}
public sealed record FirmwareWorkspace(string PackageDirectory);
public sealed record FirmwareHistoryRow(string Directory, string Label)
{
    public override string ToString() => Label;
}
public sealed record FirmwareVerificationPresentation(string Status, string Reason, bool CanCollapse, bool Experimental = false);

public partial class FirmwareSettingRow : ObservableObject
{
    public FirmwareQuestion Question { get; }
    public string Name => Question.Name;
    public string Help => Question.Help;
    public override string ToString() => Name + ": " + Current + " · " + VerificationStatus;
    public string Current => Question.DisplayValue(Question.Current);
    public FirmwareOption[] Options => Question.Options;
    public FirmwareOption? SelectedOption
    {
        get => Options.FirstOrDefault(option => option.Value == Selection);
        set { if (IsChoice && value is not null) Selection = value.Value; }
    }
    partial void OnSelectionChanged(string value) => OnPropertyChanged(nameof(SelectedOption));
    public bool IsChoice => Question.Kind == "choice";
    public bool IsNumeric => !IsChoice;
    public string NumberHint => Question.Kind == "decimal" ? "Decimal" : "Hexadecimal";
    public bool Changed => !string.Equals(Selection?.Trim(), Question.Current, StringComparison.OrdinalIgnoreCase);
    [ObservableProperty] private string _verificationStatus = "Not tested";
    [ObservableProperty] private string _verificationReason = "This setting has not been tested.";
    [ObservableProperty] private bool _isTestedUnchanged;
    [ObservableProperty] private bool _isExperimental;
    [ObservableProperty] private bool _canEdit = true;
    public bool IsReadOnly { get; private init; }
    [ObservableProperty] private string _selection;
    public FirmwareSettingRow(FirmwareQuestion question) { Question = question; _selection = question.Current; }
    public static FirmwareSettingRow ReadOnly(FirmwareExcludedQuestion skipped)
    {
        var row = new FirmwareSettingRow(new FirmwareQuestion("excluded:" + skipped.Name, skipped.Name, skipped.Help, "Not available", "hex", 1, [], "", "")) { IsReadOnly = true };
        row.SetVerification("Can't be changed here", skipped.Reason, false);
        row.IsExperimental = true; row.CanEdit = false;
        return row;
    }
    public void SetVerification(string status, string reason, bool testedUnchanged)
    {
        VerificationStatus = status;
        VerificationReason = reason;
        IsTestedUnchanged = testedUnchanged;
    }
}
