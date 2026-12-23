using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class GameSessionSetting : ObservableObject
{
    public string Name { get; }
    public string Label => ProcessControlsViewModel.Label(Name);
    public ControlOption[] Options { get; }
    [ObservableProperty] private ControlOption _selected;
    partial void OnSelectedChanged(ControlOption value) { if (value is null) Selected = Options[0]; }
    public GameSessionSetting(string name)
    {
        Name = name;
        Options = new[] { new ControlOption("Keep current", null) }.Concat(ProcessControlsViewModel.Options(name)
            .Where(option => LaunchSupported(name, option.Value)).Select(option => name == "ioPriority" ? option with { Label = option.Label.Split(" · ")[0] } : option)).ToArray();
        _selected = Options[0];
    }

    internal static bool LaunchSupported(string name, JsonElement? value) => value is not { } chosen || name switch
    {
        "cpuPriority" => LaunchPriorities.CpuPriorities.Contains(chosen.GetString()),
        "gpuPriority" => chosen.GetInt32() != 5,
        _ => true,
    };
}

public sealed record GameCoreChoice(string Label, AffinityState Affinity)
{
    public override string ToString() => Label;
}

public sealed class GameCoreBox(byte index, string kind, bool enabled) : ObservableObject
{
    private bool _isChecked;
    public byte Index { get; } = index;
    public ulong Bit => 1UL << Index;
    public string Label => "Core " + (Index + 1);
    public string Kind { get; } = kind;
    public bool Enabled { get; } = enabled;
    public string AutomationId => "GameSessionCore" + (Index + 1);
    public bool IsChecked { get => _isChecked; set => SetProperty(ref _isChecked, value && Enabled); }
}
public sealed record GameLauncherChoice(int Id, string Name, string Label)
{
    public override string ToString() => Label;
}
public sealed record GameSessionField(string Label, string Requested, string Observed, string Result);
public sealed record GameRow(string Name, string Launcher, bool First, GameSessionEntry Entry)
{
    public string BoostName => "Boost " + Name;
    public string Via => "via " + Launcher;
}
public sealed record GameReviewRow(string Label, string Value);
public sealed record LaunchProfileRow(string Root, string Title, string Status)
{
    public string StopText => GameSessionDisplay.TurnOff(Status);
    public string StopName => StopText + " " + Title;
}

public partial class GameSessionViewModel : ObservableObject
{
    public static string? PresetsPath { get; set; }
    public static Func<int, DateTime?> LauncherStarted { get; set; } = ProcessStarted;
    public ObservableCollection<GameLauncherChoice> Launchers { get; } = new();
    public ObservableCollection<GameSessionEntry> Sessions { get; } = new();
    public ObservableCollection<GameRow> Games { get; } = new();
    public ObservableCollection<GameCoreBox> Cores { get; } = new();
    public ObservableCollection<GameCoreChoice> CoreChoices { get; } = new();
    public ObservableCollection<GameSessionField> Fields { get; } = new();
    public ObservableCollection<LaunchProfileRow> Profiles { get; } = new();
    public ObservableCollection<GameReviewRow> ReviewRows { get; } = new();
    public GameSessionSetting[] Settings { get; } = [new("cpuPriority"), new("ioPriority"), new("memoryPriority"), new("gpuPriority"), new("executionQoS"), new("priorityBoost")];
    public LaunchPreset[] Presets { get; private set; } = [];
    [ObservableProperty] private LaunchPreset? _selectedPreset;
    [ObservableProperty] private GameLauncherChoice? _selectedLauncher;
    [ObservableProperty] private GameSessionEntry? _selectedSession;
    [ObservableProperty] private string _gamePath = "";
    [ObservableProperty] private bool _keepArmed;
    [ObservableProperty] private bool _busy;
    [ObservableProperty] private int _step;
    [ObservableProperty] private bool _historyOpen;
    [ObservableProperty] private string _status = "";
    [ObservableProperty] private string _detail = "";
    [ObservableProperty] private string _reviewSummary = "";
    [ObservableProperty] private string _reviewNotes = "";
    [ObservableProperty] private bool _fineTuneOpen;
    [ObservableProperty] private bool _showAdvanced;
    private ProcessControlSnapshot? _launcher;
    private Task _launcherRead = Task.CompletedTask;
    private GameSessionReview? _review;
    private string? _turningOff;
    private (string Status, string Detail, string Error)? _profileFailure;
    private ProtectedSessionStatus? _current;
    private string? _sessionRoot;
    private string? _pendingAffinity;
    private int _version;
    private int _outcomes;
    private bool _observing;
    private bool _matching;
    private bool _customPreset;
    private string? _presetsError;
    private ulong _coreMask;
    private ulong _allowedMask;
    private bool _syncingCores;

    public GameSessionViewModel()
    {
        foreach (var setting in Settings) setting.PropertyChanged += SettingChanged;
        Fields.CollectionChanged += (_, _) => OnPropertyChanged(nameof(ShowFields));
    }

    public bool CanEdit => !Busy && _sessionRoot is null;
    public bool HasLauncher => _launcher is not null || HasSession;
    public bool HasSession => _sessionRoot is not null;
    public bool Active => HasSession && (_current is null || !GameSessionDisplay.Restored(_current));
    public const string AutomaticSection = GameSessionDisplay.AutomaticSection;
    public string StopName => GameSessionDisplay.Stop + " " + Heading;
    public bool ShowList => !Active && Step == 0;
    public bool ShowProfiles => (Active || ShowList) && Profiles.Count > 0;
    public bool ShowGame => !Active && Step == 1;
    public bool ShowSettings => !Active && Step == 2;
    public bool ShowReview => !Active && Step == 3;
    public bool ShowCores => ShowSettings || Active && (Cores.Count > 0 || ShowCoresSummary);
    public bool ShowBack => ShowGame || ShowSettings || ShowReview;
    public bool ShowBar => !ShowList;
    public bool ShowRefresh => ShowList || ShowGame;
    public bool HasMessage => Status.Length + Detail.Length > 0;
    public bool ShowHistory => ShowList && Sessions.Any(entry => entry.Worker.State is null || !GameSessionDisplay.Restored(entry.Worker));
    public bool ShowFields => (Active || ShowHistory && HistoryOpen) && Fields.Count > 0;
    public bool NoGames => !Busy && Games.Count == 0;
    public bool CanContinue => CanEdit && _launcher is not null && SelectedLauncher?.Id == _launcher.Identity.ProcessId && !string.IsNullOrWhiteSpace(GamePath);
    public string Heading => Active ? _current?.State is { } state ? Naming.FriendlyName(Path.GetFileNameWithoutExtension(state.Preview.GamePath)) : "Game boost" : Step switch
    {
        1 => "Close the game, keep its launcher open", 2 => "Set priorities and CPU cores", 3 => "Review and start", _ => "Your games",
    };
    public bool HasReview => _review is not null;
    public bool CanPreview => CanEdit && _launcher is not null && SelectedLauncher?.Id == _launcher.Identity.ProcessId &&
        !string.IsNullOrWhiteSpace(GamePath) && _coreMask != 0;
    public bool CanStart => CanEdit && _review is not null;
    public bool CanStop => !Busy && HasSession && _current?.HostRunning != null && !GameSessionDisplay.Restored(_current);
    private bool SessionTakesCores => !Busy && _pendingAffinity is null && _current is { HostRunning: true, Error: null, State: not null } current &&
        DateTime.UtcNow - current.State.UpdatedAtUtc <= TimeSpan.FromSeconds(15) && current.State.Preview.Controls.ContainsKey("affinity") && _launcher is not null;
    public bool CanSwitch => SessionTakesCores && _coreMask != 0;
    public bool CanChooseCores => CanEdit || SessionTakesCores;
    public bool CanChooseSession => !Busy;
    private bool AnyChosen => Settings.Any(setting => setting.Selected.Value is not null);
    public string PresetPlaceholder => _customPreset || AnyChosen ? LaunchPresetCatalog.Custom : "Choose a preset";
    public string PresetHint => _presetsError ?? "";

    public string AffinityMask => _coreMask == 0 ? "" : "0x" + _coreMask.ToString("X");
    public bool AllCores
    {
        get => Cores.Any(box => box.Enabled) && Cores.Where(box => box.Enabled).All(box => box.IsChecked);
        set
        {
            if (value != AllCores && CanChooseCores) SetCores(value ? _allowedMask : 0);
            else OnPropertyChanged();
        }
    }
    public string CoresText => CoreText(_coreMask, _allowedMask);
    public string CoresSummary => "Cores: " + CoresText;
    public bool ShowCoresSummary => Cores.Count == 0 && _coreMask != 0;
    public string CoreHint => Cores.Count > 0 && _coreMask == 0 ? "Pick at least one core." : "";
    private static string CoreText(ulong mask, ulong allowed) => mask == allowed ? "all" : ProcessControlsViewModel.CoreRanges(mask);
    private static ulong Mask(string? text)
    {
        try { return string.IsNullOrWhiteSpace(text) ? 0 : ProcessTarget.ParseMask(text.Trim()); }
        catch (Exception error) when (error is FormatException or OverflowException or ArgumentException) { return 0; }
    }

    public void UseCoreChoice(GameCoreChoice choice)
    {
        if (!CanChooseCores) return;
        var usable = Cores.Where(box => box.Enabled).Aggregate(0UL, (mask, box) => mask | box.Bit);
        var chosen = Mask(choice.Affinity.Mask) & usable;
        SetCores(chosen != 0 && chosen == usable ? _allowedMask : chosen);
    }

    private void SetCores(ulong mask)
    {
        _coreMask = mask;
        _syncingCores = true;
        try { foreach (var box in Cores) box.IsChecked = (mask & box.Bit) != 0; }
        finally { _syncingCores = false; }
        CoresChanged();
    }

    private void CoreChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (_syncingCores || args.PropertyName != nameof(GameCoreBox.IsChecked)) return;
        var usable = Cores.Where(box => box.Enabled).ToArray();
        _coreMask = usable.Length > 0 && usable.All(box => box.IsChecked) ? _allowedMask : usable.Where(box => box.IsChecked).Aggregate(0UL, (mask, box) => mask | box.Bit);
        CoresChanged();
    }

    private void ClearCores()
    {
        foreach (var box in Cores) box.PropertyChanged -= CoreChanged;
        Cores.Clear(); CoreChoices.Clear(); _coreMask = 0; _allowedMask = 0;
        CoresChanged();
    }

    private void CoresChanged()
    {
        Invalidate();
        foreach (var name in new[] { nameof(AffinityMask), nameof(AllCores), nameof(CoresText), nameof(CoresSummary), nameof(ShowCoresSummary), nameof(CoreHint) }) OnPropertyChanged(name);
    }

    partial void OnSelectedPresetChanged(LaunchPreset? value)
    {
        if (!_matching && value is not null)
        {
            Invalidate();
            _customPreset = false;
            _matching = true;
            try
            {
                foreach (var setting in Settings)
                    setting.Selected = value.Settings.TryGetValue(setting.Name, out var chosen) ? setting.Options.Single(option => option.Value?.GetRawText() == chosen.GetRawText()) : setting.Options[0];
            }
            finally { _matching = false; }
        }
        OnPropertyChanged(nameof(PresetPlaceholder)); OnPropertyChanged(nameof(PresetHint));
    }

    partial void OnBusyChanged(bool value) { _outcomes++; NotifyState(); }
    partial void OnGamePathChanged(string value) => Invalidate();
    partial void OnKeepArmedChanged(bool value) => Invalidate();
    public void NoteChanged()
    {
        Status = "Settings changed elsewhere";
        Detail = "Pick the launcher again to check its current settings.";
    }
    partial void OnSelectedLauncherChanged(GameLauncherChoice? value)
    {
        if (_sessionRoot is not null) return;
        Invalidate(); _launcher = null; ClearCores();
        _launcherRead = ReadLauncherAsync(value, ++_version);
    }
    partial void OnSelectedSessionChanged(GameSessionEntry? value)
    {
        ++_version; ClearReview(); _launcher = null; ClearCores();
        _pendingAffinity = null;
        var opened = value?.SessionRoot != _sessionRoot;
        _sessionRoot = value?.SessionRoot; _current = value?.Worker; KeepArmed = value?.ProfileId is not null;
        if (value is not null)
        {
            Step = 0;
            if (value.Worker.State is { } state)
            {
                GamePath = state.Preview.GamePath;
                var executable = Path.GetFileName(state.Preview.Launcher.ExecutablePath);
                var launcher = Launchers.FirstOrDefault(choice => choice.Id == state.Preview.Launcher.ProcessId) ?? new(state.Preview.Launcher.ProcessId, executable, Naming.FriendlyName(executable));
                if (!Launchers.Contains(launcher)) Launchers.Add(launcher);
                SelectedLauncher = launcher;
                foreach (var setting in Settings)
                {
                    if (!state.Preview.Controls.TryGetValue(setting.Name, out var desired)) { setting.Selected = setting.Options[0]; continue; }
                    if (setting.Name == "executionQoS") desired = JsonSerializer.SerializeToElement(desired.Deserialize<PowerThrottling>(OperationFiles.Json)!.ExecutionMode);
                    setting.Selected = setting.Options.FirstOrDefault(option => option.Value?.GetRawText() == desired.GetRawText()) ?? setting.Options[0];
                }
                _allowedMask = Mask(state.Preview.OriginalAffinity.Mask); SetCores(Mask(state.DesiredAffinity.Mask));
                MatchPreset();
            }
            if (opened) OpenFineTune();
            ShowStatus(value.Worker); _ = ReadSessionLauncherAsync(value, _version);
        }
        NotifyState();
    }

    public async Task InitializeAsync()
    {
        var presets = LoadPresetsAsync();
        await RefreshThrough(TryRefreshAsync);
        await RefreshProfilesAsync();
        await presets;
        if (SelectedSession is null && Sessions.Count > 0 && Untouched)
        {
            SelectedSession = Sessions.FirstOrDefault(entry => !GameSessionDisplay.Restored(entry.Worker)) ?? Sessions[0];
            if (!Active) Status = Detail = "";
        }
    }

    private bool Untouched => !Busy && _review is null && (_sessionRoot is not null || SelectedLauncher is null && string.IsNullOrWhiteSpace(GamePath));

    private async Task LoadPresetsAsync()
    {
        try { Presets = await Task.Run(() => LaunchPresetCatalog.Read(PresetsPath ?? throw new FileNotFoundException("The preset list is missing. Reinstall the app to fix it.")).Presets); _presetsError = null; }
        catch (Exception error) when (error is IOException or InvalidDataException or JsonException or UnauthorizedAccessException)
        {
            Presets = [];
            _presetsError = "Couldn't load presets: " + error.Message; AppLog.Write("games", _presetsError);
        }
        OnPropertyChanged(nameof(Presets)); MatchPreset();
    }

    private void MatchPreset()
    {
        var controls = SettingControls();
        _matching = true;
        try { SelectedPreset = Presets.FirstOrDefault(preset => preset.Matches(controls)); }
        finally { _matching = false; }
        _customPreset = SelectedPreset is null && (AnyChosen || _sessionRoot is not null);
        OnPropertyChanged(nameof(PresetPlaceholder)); OnPropertyChanged(nameof(PresetHint));
    }

    private string PresetLabel(Dictionary<string, JsonElement> controls) => Presets.FirstOrDefault(preset => preset.Matches(controls)) is { } preset ? " · " + preset.Name + " preset" : "";

    private Dictionary<string, JsonElement> SettingControls()
    {
        var controls = Settings.Where(setting => setting.Selected.Value is not null).ToDictionary(setting => setting.Name, setting => setting.Selected.Value!.Value);
        if (controls.TryGetValue("executionQoS", out var qos))
            controls["executionQoS"] = JsonSerializer.SerializeToElement(new PowerThrottling(0, 0).WithExecutionMode(qos.GetString()!), OperationFiles.Json);
        return controls;
    }

    public Func<Func<Task<bool>>, Task<bool>> RefreshThrough { get; set; } = refresh => refresh();

    [RelayCommand]
    private Task RefreshAsync() => ReloadAsync();

    private async Task<bool> ReloadAsync()
    {
        if (!await RefreshThrough(TryRefreshAsync)) return false;
        if (Untouched && !Active && Sessions.FirstOrDefault(entry => !GameSessionDisplay.Restored(entry.Worker)) is { } unfinished) SelectedSession = unfinished;
        return true;
    }

    public async Task CatchUpAsync()
    {
        var shown = (Status, Detail);
        var result = shown != _shown;
        if (await ReloadAsync() && !Active && result) (Status, Detail) = shown;
    }

    private const string RefreshFailed = "Couldn't refresh game sessions. Select Refresh to try again.";

    private static string Reason(Exception error)
    {
        AppLog.Write("games", error.Message);
        return GameSessionDisplay.Reason(error.Message);
    }

    public async Task<bool> TryRefreshAsync()
    {
        if (Busy) return false;
        Busy = true;
        try
        {
            var selected = _sessionRoot;
            var entries = await App.Operations.ReadGameSessionsAsync();
            Sessions.Clear(); foreach (var entry in entries) Sessions.Add(entry);
            ShowGames(entries);
            if (selected is not null) SelectedSession = Sessions.FirstOrDefault(entry => entry.SessionRoot == selected);
            if (_sessionRoot is null && Step == 0) SelectedLauncher = null;
            else if (_sessionRoot is null)
            {
                var inventory = await App.Live.GetProcessInventoryAsync();
                if (inventory?.Processes is null) throw new InvalidOperationException(App.Live.LastError ?? "Couldn't list running launchers. Select Refresh to try again.");
                SelectedLauncher = null; Launchers.Clear();
                foreach (var choice in LauncherChoices(inventory.Processes.Where(process => process.Pid > 0 && process.Pid != Environment.ProcessId && !process.Protected && !process.Blocked && process.Category != "windowsCore")))
                    Launchers.Add(choice);
            }
            if (Status == RefreshFailed) Status = Detail = "";
            return true;
        }
        catch (Exception error) { (Status, Detail) = _shown = (RefreshFailed, Reason(error)); return false; }
        finally { Busy = false; }
    }

    [RelayCommand]
    private async Task NewSessionAsync()
    {
        if (Busy) return;
        await RefreshAsync();
        var outstanding = Sessions.FirstOrDefault(entry => !GameSessionDisplay.Restored(entry.Worker));
        if (outstanding is not null)
        {
            SelectedSession = outstanding;
            Detail = "Select Stop and restore on the active session before starting another.";
            return;
        }
        SelectedSession = null; _sessionRoot = null; _current = null; KeepArmed = false; Fields.Clear(); Step = 1;
        Status = ""; Detail = "";
        await RefreshAsync(); NotifyState();
    }

    [RelayCommand]
    private async Task AddGameAsync()
    {
        await NewSessionAsync();
        if (!ShowGame) return;
        GamePath = "";
        foreach (var setting in Settings) setting.Selected = setting.Options[0];
        MatchPreset();
    }

    public async Task BoostAsync(GameRow row)
    {
        if (Busy || row.Entry.Worker.State is not { } saved) return;
        SelectedSession = Sessions.FirstOrDefault(entry => entry.SessionRoot == row.Entry.SessionRoot);
        await NewSessionAsync();
        if (!ShowGame) return;
        var executable = Path.GetFileName(saved.Preview.Launcher.ExecutablePath);
        var running = Launchers.Where(choice => string.Equals(choice.Name, executable, StringComparison.OrdinalIgnoreCase)).ToArray();
        if (running.Length != 1)
        {
            Status = running.Length == 0 ? row.Launcher + " isn't open" : "More than one " + row.Launcher + " is open";
            Detail = running.Length == 0 ? "Open it, then select Refresh." : "Pick the one this game uses.";
            return;
        }
        SelectedLauncher = running[0];
        await _launcherRead;
        if (!CanContinue) return;
        if (CpuSelection.Fingerprint(_launcher!.Topology) == saved.Preview.TopologyHash && Mask(saved.DesiredAffinity.Mask) != Mask(saved.Preview.OriginalAffinity.Mask) &&
            (Mask(saved.DesiredAffinity.Mask) & _allowedMask) is not 0 and var cores) SetCores(cores);
        await PreviewAsync();
    }

    [RelayCommand] private void Continue() { if (CanContinue) { OpenFineTune(); Step = 2; Status = ""; Detail = ""; } }

    [RelayCommand]
    private void Back()
    {
        if (Busy || !ShowBack) return;
        Invalidate(); Step--;
        if (Step == 0) { SelectedLauncher = null; GamePath = ""; }
        Status = ""; Detail = "";
    }

    partial void OnStepChanged(int value) => NotifyState();
    partial void OnShowAdvancedChanged(bool value) => OpenFineTune();
    private void OpenFineTune() => FineTuneOpen = ShowAdvanced || _customPreset;
    partial void OnHistoryOpenChanged(bool value) => OnPropertyChanged(nameof(ShowFields));
    partial void OnStatusChanged(string value) => OnPropertyChanged(nameof(HasMessage));
    partial void OnDetailChanged(string value) => OnPropertyChanged(nameof(HasMessage));

    private void ShowGames(GameSessionEntry[] entries)
    {
        var rows = entries.Where(entry => entry.Worker.State is not null).DistinctBy(entry => entry.Worker.State!.Preview.GamePath, StringComparer.OrdinalIgnoreCase)
            .Select((entry, index) => new GameRow(Naming.FriendlyName(Path.GetFileNameWithoutExtension(entry.Worker.State!.Preview.GamePath)),
                Naming.FriendlyName(Path.GetFileName(entry.Worker.State!.Preview.Launcher.ExecutablePath)), index == 0, entry)).ToArray();
        if (!rows.SequenceEqual(Games)) { Games.Clear(); foreach (var row in rows) Games.Add(row); }
        OnPropertyChanged(nameof(NoGames)); OnPropertyChanged(nameof(ShowHistory));
    }

    private static IEnumerable<GameLauncherChoice> LauncherChoices(IEnumerable<ProcessItem> processes)
    {
        foreach (var group in processes.GroupBy(process => Naming.FriendlyName(process.Name ?? "Application"), StringComparer.OrdinalIgnoreCase).OrderBy(group => group.Key, StringComparer.OrdinalIgnoreCase))
        {
            var copies = group.Select(process => (process.Pid, Name: process.Name ?? "Application", Opened: group.Count() > 1 ? LauncherStarted(process.Pid) : null))
                .OrderBy(copy => copy.Opened ?? DateTime.MaxValue).ThenBy(copy => copy.Pid).ToArray();
            var times = copies.Select(copy => copy.Opened?.ToString("t", CultureInfo.CurrentCulture)).ToArray();
            var timed = times.All(time => time is not null) && times.Distinct().Count() == times.Length;
            for (var index = 0; index < copies.Length; index++)
                yield return new(copies[index].Pid, copies[index].Name, copies.Length == 1 ? group.Key : group.Key + (timed ? " (opened " + times[index] + ")" : " (copy " + (index + 1) + ")"));
        }
    }

    private static DateTime? ProcessStarted(int processId)
    {
        try { using var process = System.Diagnostics.Process.GetProcessById(processId); return process.StartTime; }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or Win32Exception or NotSupportedException) { return null; }
    }

    private async Task ReadLauncherAsync(GameLauncherChoice? choice, int version)
    {
        if (choice is null) { NotifyState(); return; }
        var outcome = _outcomes;
        try
        {
            var snapshot = await App.Operations.ReadProcessControlsAsync(choice.Id);
            if (version != _version || _sessionRoot is not null) return;
            if (!string.IsNullOrWhiteSpace(GamePath) && string.Equals(Path.GetFileName(snapshot.Identity.ExecutablePath), Path.GetFileName(GamePath.Trim()), StringComparison.OrdinalIgnoreCase))
            {
                if (outcome == _outcomes) { Status = "That's the game, not its launcher."; Detail = ProtectedSessions.LauncherIsGame; }
                return;
            }
            LoadCores(snapshot, snapshot.Controls["affinity"].Require().Deserialize<AffinityState>(OperationFiles.Json)!);
            _launcher = snapshot;
            if (outcome == _outcomes) { Status = ""; Detail = ""; }
        }
        catch (Exception error) { if (version == _version && outcome == _outcomes) { Status = "Couldn't read this launcher."; Detail = Closed(error) ? ProtectedSessions.LauncherClosed : Reason(error); } }
        finally { if (version == _version) NotifyState(); }
    }

    private async Task ReadSessionLauncherAsync(GameSessionEntry entry, int version)
    {
        if (entry.Worker.HostRunning != true || entry.Worker.State is not { } state) return;
        var outcome = _outcomes;
        try
        {
            var snapshot = await App.Operations.ReadProcessControlsAsync(state.Preview.Launcher.ProcessId);
            state.Preview.Launcher.Verify(snapshot.Identity);
            if (CpuSelection.Fingerprint(snapshot.Topology) != state.Preview.TopologyHash) throw new InvalidOperationException("Your CPU layout changed. Select Stop and restore, then review again.");
            if (version != _version) return;
            LoadCores(snapshot, state.Preview.OriginalAffinity); _launcher = snapshot;
            SetCores(Mask(state.DesiredAffinity.Mask));
            MatchPreset();
        }
        catch (Exception error) { if (version == _version && outcome == _outcomes) Detail = Reason(error); }
        finally { if (version == _version) NotifyState(); }
    }

    private static bool Closed(Exception error)
        => error is ProcessEndedException || error.Message.Contains("OpenProcess failed with Win32 87", StringComparison.Ordinal) || error.Message == "The target process has exited.";

    private void LoadCores(ProcessControlSnapshot snapshot, AffinityState original)
    {
        if (snapshot.Topology.Select(cpu => cpu.Group).Distinct().Count() != 1) throw new InvalidOperationException("Game boost only supports one CPU group right now.");
        ClearCores();
        var allowed = ProcessTarget.ParseMask(original.Mask);
        var hybrid = snapshot.Topology.Select(cpu => cpu.Efficiency).Distinct().Count() > 1;
        var performance = snapshot.Topology.Max(cpu => cpu.Efficiency);
        foreach (var cpu in snapshot.Topology.Where(cpu => cpu.Group == original.Group && cpu.Index < 64).OrderBy(cpu => cpu.Index))
        {
            var box = new GameCoreBox(cpu.Index, hybrid ? cpu.Efficiency == performance ? "Performance" : "Efficiency" : "", cpu.Available && (allowed & (1UL << cpu.Index)) != 0);
            box.PropertyChanged += CoreChanged; Cores.Add(box);
        }
        if (hybrid)
        {
            foreach (var kind in new[] { "performance", "efficiency" })
            {
                var efficiency = kind == "performance" ? snapshot.Topology.Max(cpu => cpu.Efficiency) : snapshot.Topology.Min(cpu => cpu.Efficiency);
                var mask = snapshot.Topology.Where(cpu => cpu.Group == original.Group && cpu.Efficiency == efficiency && cpu.Available)
                    .Aggregate(0UL, (value, cpu) => value | (1UL << cpu.Index)) & allowed;
                if (mask != 0) CoreChoices.Add(new(kind == "performance" ? "Performance cores" : "Efficiency cores", new(original.Group, "0x" + mask.ToString("X"))));
            }
        }
        var caches = snapshot.Topology.Where(cpu => cpu.Group == original.Group && cpu.Available).GroupBy(cpu => cpu.Cache)
            .Select(cache => cache.Aggregate(0UL, (value, cpu) => value | (1UL << cpu.Index)) & allowed).Where(mask => mask != 0).OrderBy(mask => mask & (~mask + 1)).ToArray();
        if (caches.Length > 1)
            for (var number = 0; number < caches.Length; number++)
                CoreChoices.Add(new("Cache group " + (number + 1) + " (cores " + ProcessControlsViewModel.CoreRanges(caches[number]) + ")", new(original.Group, "0x" + caches[number].ToString("X"))));
        _allowedMask = allowed; SetCores(allowed);
    }

    [RelayCommand]
    private async Task PreviewAsync()
    {
        if (!CanPreview) return;
        Busy = true;
        try
        {
            var controls = SettingControls();
            var group = _launcher!.Controls["affinity"].Require().Deserialize<AffinityState>(OperationFiles.Json)!.Group;
            controls["affinity"] = JsonSerializer.SerializeToElement(new AffinityState(group, AffinityMask), OperationFiles.Json);
            _review = await App.Operations.PreviewGameSessionAsync(SelectedLauncher!.Id, GamePath.Trim(), controls, acceptLauncherScope: true);
            var launcher = Path.GetFileName(_review.Plan.Launcher.ExecutablePath);
            var original = Mask(_review.Plan.OriginalAffinity.Mask);
            var highIo = controls.TryGetValue("ioPriority", out var io) && io.GetInt32() > LaunchPriorities.MaxIoPriority;
            var shared = new[] { _coreMask != original ? "cores" : null, controls.ContainsKey("ioPriority") && !highIo ? "disk priority" : null, controls.ContainsKey("memoryPriority") ? "memory priority" : null }
                .OfType<string>().ToArray();
            var rows = new List<GameReviewRow> { new("Game", Naming.FriendlyName(Path.GetFileNameWithoutExtension(_review.Plan.GamePath))) };
            if (SelectedPreset is { } preset) rows.Add(new("Preset", preset.Name));
            rows.AddRange(Settings.Where(setting => setting.Selected.Value is not null).Select(setting => new GameReviewRow(setting.Label, setting.Selected.Label)));
            rows.Add(new("Cores", _coreMask == original ? "All" : ProcessControlsViewModel.CoreRanges(_coreMask)));
            rows.Add(new("Launcher", Naming.FriendlyName(launcher)));
            var lines = new List<string>();
            if (shared.Length > 0) lines.Add("Other apps this launcher opens get the same " + (shared.Length == 1 ? shared[0] : string.Join(", ", shared[..^1]) + " and " + shared[^1]) + ".");
            if (highIo) lines.Add("High disk priority is set on the game once it starts and stays until you select Stop and restore. If the game restarts itself, the new copy gets it too and Stop puts it back. Other programs the game starts, such as a crash reporter, also start with High disk priority and keep it until they close.");
            if (KeepArmed) lines.Add("Saved for next time: these turn on automatically whenever " + launcher + " opens, even after a restart. This app stays running in the background until you turn them off under " + AutomaticSection + ".");
            ReviewRows.Clear(); foreach (var row in rows) ReviewRows.Add(row);
            ReviewNotes = string.Join("\n", lines);
            ReviewSummary = string.Join("\n", rows.Select(row => row.Label + ": " + row.Value).Concat(lines));
            Status = "Once it says Ready, launch your game normally."; Detail = ""; Step = 3;
        }
        catch (Exception error) { ClearReview(); Status = "Couldn't prepare this session."; Detail = Closed(error) ? ProtectedSessions.LauncherClosed : Reason(error); }
        finally { Busy = false; }
    }

    [RelayCommand]
    private async Task StartAsync()
    {
        if (!CanStart) return;
        var review = _review!;
        var keep = KeepArmed;
        if (keep)
        {
            try { App.Operations.RequireNoLaunchProfile(review.Plan); }
            catch (Exception error) { Status = "Couldn't save these settings for next time."; Detail = error.Message; return; }
        }
        Busy = true; _sessionRoot = review.SessionRoot;
        string? saved = null;
        try
        {
            ShowStatus(await App.Operations.StartGameSessionAsync(review)); OpenFineTune(); Step = 0;
            if (keep)
            {
                try { await App.Operations.SaveLaunchProfileAsync(review); saved = "Saved for next time. These settings turn on automatically whenever " + Path.GetFileName(review.Plan.Launcher.ExecutablePath) + " opens, also after a restart."; }
                catch (Exception error) { saved = "The session started, but its settings weren't saved for next time: " + error.Message; }
            }
        }
        catch (Exception error)
        {
            Status = "Couldn't start the boost"; Detail = Reason(error);
            try { _current = await App.Operations.ReadGameSessionAsync(review.SessionRoot); }
            catch (Exception readError) { _current = new(null, null, readError.Message); }
            if (_current is { State: null, HostRunning: false, Error: null }) { _sessionRoot = null; _current = null; Step = 1; } else Step = 0;
        }
        finally { ClearReview(); Busy = false; }
        await RefreshAsync();
        await RefreshProfilesAsync();
        if (saved is not null) Detail = saved;
        _outcomes++;
    }

    public async Task RefreshProfilesAsync()
    {
        const string failure = "Couldn't check saved launch settings.";
        var outcome = _outcomes;
        try
        {
            var turning = _turningOff;
            var rows = (await App.Operations.ReadLaunchProfilesAsync()).Select(entry => entry.Root == turning && Profiles.FirstOrDefault(row => row.Root == entry.Root) is { } shown ? shown
                : new LaunchProfileRow(entry.Root, entry.Title + PresetLabel(entry.Saved.Controls), OptimizerService.DescribeLaunchProfile(entry))).ToArray();
            if (_profileFailure is { } previous && Status == failure)
            {
                Status = previous.Status;
                if (Detail == previous.Error) Detail = previous.Detail;
            }
            _profileFailure = null;
            if (rows.SequenceEqual(Profiles)) return;
            Profiles.Clear(); foreach (var row in rows) Profiles.Add(row);
            OnPropertyChanged(nameof(ShowProfiles));
        }
        catch (OperationStillFinishingException error)
        {
            if (outcome != _outcomes || Status == failure) return;
            _profileFailure = (Status, Detail, error.Message);
            Status = failure;
            Detail = error.Message;
        }
        catch (Exception error) { AppLog.Write("profiles", "Saved launch settings couldn't be listed: " + error.Message); }
    }

    public async Task TurnOffProfileAsync(LaunchProfileRow row)
    {
        while (Busy) await Task.Delay(100);
        if (Profiles.FirstOrDefault(item => item.Root == row.Root) is not { } current) return;
        row = current;
        Busy = true; _turningOff = row.Root;
        Status = "Stopping " + row.Title; Detail = "";
        string status, detail;
        HashSet<string>? before = null;
        var off = false;
        try
        {
            try { before = (await App.Operations.ReadGameSessionsAsync()).Where(entry => GameSessionDisplay.Restored(entry.Worker)).Select(entry => entry.SessionRoot).ToHashSet(StringComparer.OrdinalIgnoreCase); }
            catch (Exception error) { AppLog.Write("games", "Game sessions couldn't be read before turning off saved launch settings: " + error.Message); }
            var problem = await App.Operations.DisableLaunchProfileAsync(row.Root);
            status = problem is null ? "Saved settings turned off" : "Saved settings turned off, but a game session needs attention";
            off = problem is null;
            if (off) { Profiles.Remove(row); OnPropertyChanged(nameof(ShowProfiles)); }
            detail = problem ?? "";
        }
        catch (Exception error) { status = "Couldn't turn off the saved settings."; detail = Reason(error); }
        finally { Busy = false; _turningOff = null; }
        var read = await ReloadAsync();
        await RefreshProfilesAsync();
        if (off)
        {
            var ended = read && before is not null ? Sessions.Where(entry => entry.ProfileId is { } id && row.Root.EndsWith(id, StringComparison.OrdinalIgnoreCase) && !before.Contains(entry.SessionRoot) && GameSessionDisplay.Restored(entry.Worker)).Select(entry => GameSessionDisplay.Title(entry.Worker)).ToArray() : [];
            detail = row.Title + (ended.FirstOrDefault(title => title != GameSessionDisplay.Stopped) is { } unfinished ? " won't turn on automatically. " + unfinished + "."
                : ended.Length > 0 ? " is back to its original settings and won't turn on automatically." : " won't turn on automatically.");
        }
        Status = status; Detail = detail;
        _outcomes++;
    }

    public async Task SessionsChangedAsync()
    {
        await RefreshProfilesAsync();
        await ObserveAsync();
        if (Untouched && !Active) await CatchUpAsync();
    }

    [RelayCommand]
    private async Task StopAsync()
    {
        if (!CanStop) return;
        Busy = true;
        _pendingAffinity = null;
        Status = "Stopping " + Heading; Detail = "";
        try
        {
            ShowStatus(await App.Operations.StopGameSessionAsync(_sessionRoot!));
            if (Status.Length == 0) Status = GameSessionDisplay.Stopped;
        }
        catch (Exception error) { Status = "Couldn't stop the boost"; Detail = Reason(error); }
        finally { Busy = false; }
        if (!Active) await CatchUpAsync();
    }

    [RelayCommand]
    private async Task SwitchCoresAsync()
    {
        if (!CanSwitch) return;
        Busy = true;
        try
        {
            var requested = AffinityMask;
            var text = CoresText;
            _pendingAffinity = requested;
            ShowStatus(await App.Operations.SwitchGameCoresAsync(_sessionRoot!, requested));
            if (_pendingAffinity is not null && GameSessionDisplay.GameOpen(_current!)) Detail = (text == "all" ? "Switching to all cores" : "Switching to cores " + text) + ". Check Current below.";
        }
        catch (Exception error) { _pendingAffinity = null; Status = "Couldn't switch cores."; Detail = Reason(error); }
        finally { Busy = false; }
    }

    public async Task ObserveAsync()
    {
        if (Busy || _observing || _sessionRoot is null) return;
        _observing = true; var root = _sessionRoot; var version = _version; var outcome = _outcomes; var active = Active;
        try
        {
            var result = await App.Operations.ReadGameSessionAsync(root);
            if (outcome == _outcomes && version == _version && root == _sessionRoot) ShowStatus(result, polled: true);
        }
        catch (Exception error)
        {
            if (outcome == _outcomes && version == _version) { _current = new(_current?.State, null, error.Message); (Status, Detail) = _shown = (GameSessionDisplay.Title(_current), GameSessionDisplay.Reason(_current)); Fields.Clear(); NotifyState(); }
        }
        finally { _observing = false; }
        if (active && !Active) await CatchUpAsync();
    }

    private (string Status, string Detail) _shown;

    private void ShowStatus(ProtectedSessionStatus current, bool polled = false)
    {
        if (current.HostRunning == false || _pendingAffinity is not null && GameSessionDisplay.CoresMatch(current, _pendingAffinity)) _pendingAffinity = null;
        _current = current; var status = GameSessionDisplay.Title(current, _pendingAffinity) is var title && title != GameSessionDisplay.Stopped ? title : ""; Fields.Clear();
        var detail = GameSessionDisplay.Reason(current);
        if (!GameSessionDisplay.Restored(current) && current.State is { Refused: { Count: > 0 } refused } refusing)
            detail = string.Join("\n", new[] { detail }.Where(text => text.Length != 0).Concat(refused.Select(id =>
                Path.GetFileName(refusing.Preview.GamePath) + " (PID " + id + ") didn't let the app check it, so only the CPU limit and launch priorities reach it.")));
        if (!polled || _shown != (status, detail)) (Status, Detail) = _shown = (status, detail);
        if (current.State is { } session)
        {
            var games = session.Games.Where(game => !game.Exited).ToArray();
            foreach (var game in games)
                foreach (var field in game.Fields)
                {
                    var requested = session.Preview.Controls.TryGetValue(field.Name, out var desired) ? ProcessControlsViewModel.Describe(field.Name, desired) : "Unknown";
                    if (field.Name == "affinity")
                    {
                        var cores = _pendingAffinity ?? session.DesiredAffinity.Mask;
                        requested = Mask(cores) == Mask(session.Preview.OriginalAffinity.Mask) ? "All cores" : ProcessControlsViewModel.CoreList(cores);
                    }
                    var known = field.Observed is { Known: true, Error: null, Value: not null };
                    var observed = known ? ProcessControlsViewModel.Describe(field.Name, field.Observed!.Require()) : "Unavailable";
                    if (known && field.Name == "affinity" && field.Observed!.Require().Deserialize<AffinityState>(OperationFiles.Json) is { } now &&
                        now.Group == session.Preview.OriginalAffinity.Group && Mask(now.Mask) == Mask(session.Preview.OriginalAffinity.Mask)) observed = "All cores";
                    if (field.Status == "released") observed = "Session limit removed";
                    else if (field.Status == "restartRequired" && known) observed = "Last: " + observed;
                    var result = field.Name == "affinity" && _pendingAffinity is not null ? "Switching cores" : FieldResult(field.Status);
                    if (current.HostRunning is null || current.Error is not null || current.HostRunning == true && DateTime.UtcNow - session.UpdatedAtUtc > TimeSpan.FromSeconds(15)) result = "Last recorded: " + result;
                    Fields.Add(new(ProcessControlsViewModel.Label(field.Name) + (games.Length > 1 ? " · PID " + game.Identity.ProcessId : ""), requested, observed,
                        result + (field.Status != "conflict" && GameSessionDisplay.Reason(field.Error) is { Length: > 0 } reason ? " · " + reason : "")));
                }
        }
        NotifyState();
    }

    private void SettingChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName != nameof(GameSessionSetting.Selected)) return;
        Invalidate();
        UseCustomPreset();
    }
    private void UseCustomPreset()
    {
        if (_matching) return;
        _customPreset = true; SelectedPreset = null; FineTuneOpen = true;
        OnPropertyChanged(nameof(PresetPlaceholder)); OnPropertyChanged(nameof(PresetHint));
    }
    private static string FieldResult(string status) => status switch
    {
        "applied" => "Applied", "pending" => "Waiting", "capturing" => "Preparing game settings", "initializing" => "Graphics starting", "awaitingRecovery" => "Preparing restore",
        "unavailable" => "Unavailable", "conflict" => "Changed elsewhere", "notApplied" => "Not applied", "restartRequired" => "Restart required",
        "restored" => "Restored", "leftAsIs" => "Already set when this game started, left as is", "expired" => "Game exited", "released" => "Core limit removed", "reapplyIntent" => "Reapplying", _ => "Needs attention",
    };
    private void ClearReview() { _review = null; ReviewSummary = ""; ReviewNotes = ""; ReviewRows.Clear(); }
    private void Invalidate() { ClearReview(); NotifyState(); }
    private void NotifyState()
    {
        foreach (var name in new[] { nameof(CanEdit), nameof(HasLauncher), nameof(HasSession), nameof(HasReview), nameof(CanPreview), nameof(CanStart), nameof(CanStop), nameof(CanSwitch), nameof(CanChooseCores), nameof(CanChooseSession), nameof(NoGames), nameof(Active), nameof(ShowList), nameof(ShowProfiles), nameof(ShowGame), nameof(ShowSettings), nameof(ShowReview), nameof(ShowCores), nameof(ShowBack), nameof(ShowBar), nameof(ShowRefresh), nameof(ShowHistory), nameof(ShowFields), nameof(CanContinue), nameof(Heading), nameof(StopName) }) OnPropertyChanged(name);
    }
}
