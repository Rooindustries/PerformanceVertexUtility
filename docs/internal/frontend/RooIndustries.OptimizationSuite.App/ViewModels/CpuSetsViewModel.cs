using System;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Linq;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Helpers;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed record CpuProcessChoice(int Id, string Name)
{
    public override string ToString() => $"{Naming.FriendlyName(Name)} · PID {Id}";
}

public partial class CpuChoice : ObservableObject
{
    public CpuSetInfo Cpu { get; }
    [ObservableProperty] private bool _selected;
    public CpuChoice(CpuSetInfo cpu, bool selected) { Cpu = cpu; _selected = selected; }
    public string AccessibleName => Cpu.Label + " · " + Cpu.Detail;
    public override string ToString() => AccessibleName;
}

public partial class CpuSetsViewModel : ObservableObject
{
    public ObservableCollection<CpuProcessChoice> Processes { get; } = new();
    public ObservableCollection<CpuChoice> Cpus { get; } = new();
    [ObservableProperty] private CpuProcessChoice? _selectedProcess;
    [ObservableProperty] private bool _useWindowsDefault = true;
    [ObservableProperty] private bool _busy;
    [ObservableProperty] private bool _hasReview;
    [ObservableProperty] private bool _restoreAvailable;
    [ObservableProperty] private string _status = "Pick an app to view its CPU cores.";
    [ObservableProperty] private string _detail = "";
    [ObservableProperty] private string _reviewSummary = "";
    [ObservableProperty] private string _restoreLabel = "Undo";
    private CpuSetReview? _review;
    private string? _journal;
    private bool _loadingSelection;
    private int _selectionVersion;

    public bool CanChooseProcess => !Busy && !RestoreAvailable;
    public bool CanChooseCpus => !Busy && !RestoreAvailable && !UseWindowsDefault && SelectedProcess is not null;
    public bool CanPreview => !Busy && !RestoreAvailable && SelectedProcess is not null && (UseWindowsDefault || Cpus.Any(cpu => cpu.Selected));
    public bool CanApply => !Busy && HasReview && !RestoreAvailable;
    public bool CanRestore => !Busy && RestoreAvailable;
    partial void OnBusyChanged(bool value) => RefreshCommands();
    partial void OnHasReviewChanged(bool value) => RefreshCommands();
    partial void OnRestoreAvailableChanged(bool value) => RefreshCommands();
    partial void OnUseWindowsDefaultChanged(bool value) { InvalidateReview(); RefreshCommands(); }
    public void NoteChanged()
    {
        Status = "Settings changed elsewhere";
        Detail = "Pick the app again to check its current CPU cores.";
    }
    partial void OnSelectedProcessChanged(CpuProcessChoice? value)
    {
        InvalidateReview();
        _ = ReadSelectionAsync(value, ++_selectionVersion);
    }

    public Task InitializeAsync() => RefreshAsync();

    private async Task ReadSavedSelectionAsync()
    {
        try
        {
            _journal = App.Operations.FindLastJournal("cpu");
            if (_journal is null) return;
            CpuSetJournal? saved;
            try { saved = await Services.OptimizerService.ReadJournalAsync<CpuSetJournal>(_journal); }
            catch (RooIndustries.Optimizer.OperationStillFinishingException)
            {
                RestoreAvailable = true;
                Status = "A previous CPU selection can be restored.";
                Detail = RooIndustries.Optimizer.OperationFiles.Finishing;
                return;
            }
            RestoreAvailable = saved?.Status is "applied" or "apply-intent" or "restore-intent" or "needs-reconciliation";
            if (RestoreAvailable)
            {
                if (await App.Operations.ReleaseEndedCpuSessionAsync(_journal)) ShowEndedSession();
                else
                {
                    RestoreLabel = "Undo " + saved!.Preview.Identity.DisplayName;
                    Status = "A previous CPU selection can be restored.";
                    Detail = "Undo the saved change before applying another one.";
                }
            }
        }
        catch (Exception error) { Status = "Couldn't read saved CPU controls."; Detail = error.Message; }
    }

    public Func<Func<Task<bool>>, Task<bool>> RefreshThrough { get; set; } = refresh => refresh();

    [RelayCommand]
    private Task RefreshAsync() => RefreshThrough(TryRefreshAsync);

    public async Task<bool> TryRefreshAsync()
    {
        if (Busy) return false;
        Busy = true;
        var refreshed = true;
        try
        {
            var inventory = await App.Live.GetProcessInventoryAsync();
            if (inventory?.Processes is null) throw new InvalidOperationException(App.Live.LastError ?? "Couldn't list running apps. Select Refresh to try again.");
            Processes.Clear();
            foreach (var process in inventory.Processes.Where(p => p.Pid > 0 && p.Pid != Environment.ProcessId && p.Category != "windowsCore" && !p.Protected && !p.Blocked).OrderBy(p => p.Name, StringComparer.OrdinalIgnoreCase))
                Processes.Add(new CpuProcessChoice(process.Pid, process.Name ?? "Process"));
        }
        catch (Exception error) { Status = "Couldn't refresh running apps."; Detail = error.Message; refreshed = false; }
        try { await ReadSavedSelectionAsync(); }
        finally { Busy = false; }
        return refreshed;
    }

    private async Task ReadSelectionAsync(CpuProcessChoice? process, int version)
    {
        Cpus.Clear();
        if (process is null) { RefreshCommands(); return; }
        Busy = true;
        try
        {
            var result = await App.Operations.ReadCpuSetsAsync(process.Id);
            if (version != _selectionVersion) return;
            var snapshot = result.Data ?? throw new InvalidOperationException("CPU information was not returned.");
            _loadingSelection = true;
            UseWindowsDefault = snapshot.CpuSetIds.Length == 0;
            foreach (var cpu in snapshot.Topology.OrderBy(cpu => cpu.Group).ThenBy(cpu => cpu.LogicalProcessorIndex))
            {
                var choice = new CpuChoice(cpu, cpu.Available && (UseWindowsDefault || snapshot.CpuSetIds.Contains(cpu.Id)));
                choice.PropertyChanged += SelectionChanged;
                Cpus.Add(choice);
            }
            Status = "CPU selection for " + process.Name;
            Detail = snapshot.Compatibility.Protected ? "Windows protects this app from changes. Pick another app." : "Pick Windows default or choose cores, then select Review changes.";
            if (snapshot.Compatibility.Protected) SelectedProcess = null;
        }
        catch (Exception error) { if (version == _selectionVersion) { Status = "CPU selection is unavailable."; Detail = error.Message; SelectedProcess = null; } }
        finally { _loadingSelection = false; if (version == _selectionVersion || SelectedProcess is null) Busy = false; }
    }

    private void SelectionChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!_loadingSelection && e.PropertyName == nameof(CpuChoice.Selected)) { InvalidateReview(); RefreshCommands(); }
    }

    [RelayCommand]
    private async Task PreviewAsync()
    {
        if (!CanPreview) return;
        Busy = true;
        try
        {
            var ids = UseWindowsDefault ? Array.Empty<uint>() : Cpus.Where(cpu => cpu.Selected && cpu.Cpu.Available).Select(cpu => cpu.Cpu.Id).ToArray();
            _review = await App.Operations.PreviewCpuSetsAsync(SelectedProcess!.Id, ids, UseWindowsDefault);
            ReviewSummary = _review.Plan.Identity.DisplayName + "\nCurrent: " + _review.Plan.Describe(_review.Plan.OriginalCpuSetIds) + "\nRequested: " + _review.Plan.Describe(_review.Plan.DesiredCpuSetIds);
            HasReview = true; Status = "Review the CPU selection."; Detail = "Apply changes only while this app runs. Undo puts it back.";
        }
        catch (Exception error) { Status = "Couldn't review these changes."; Detail = error.Message; InvalidateReview(); }
        finally { Busy = false; }
    }

    [RelayCommand]
    private async Task ApplyAsync()
    {
        if (!CanApply || _review is null) return;
        Busy = true;
        try
        {
            using var running = Services.RunningChanges.Begin();
            _journal = _review.JournalPath;
            var result = await App.Operations.ApplyCpuSetsAsync(_review);
            RestoreAvailable = result.RestoreAvailable;
            RestoreLabel = "Undo " + _review.Plan.Identity.DisplayName;
            Status = result.Changed ? "CPU selection applied." : "The process already has this CPU selection.";
            Detail = "Applied. Locked cores or the app's own thread settings can still override this.";
            HasReview = false;
        }
        catch (Exception error) { Status = "Couldn't confirm CPU changes."; Detail = error.Message; RestoreAvailable = _journal is not null && RooIndustries.Optimizer.OperationFiles.WriteStarted<System.Text.Json.JsonElement>(_journal); }
        finally { Busy = false; }
    }

    [RelayCommand]
    private async Task RestoreAsync()
    {
        if (!CanRestore || _journal is null) return;
        Busy = true;
        try
        {
            using var running = Services.RunningChanges.Begin();
            if (await App.Operations.ReleaseEndedCpuSessionAsync(_journal)) { ShowEndedSession(); return; }
            var result = await App.Operations.RestoreCpuSetsAsync(_journal);
            RestoreAvailable = result.RestoreAvailable;
            if (!RestoreAvailable)
            {
                _loadingSelection = true;
                var original = result.Data?.Preview.OriginalCpuSetIds ?? Array.Empty<uint>();
                UseWindowsDefault = original.Length == 0;
                foreach (var cpu in Cpus) cpu.Selected = cpu.Cpu.Available && (UseWindowsDefault || original.Contains(cpu.Cpu.Id));
                _loadingSelection = false;
            }
            Status = "Original CPU selection restored."; Detail = "CPU cores are back to their original settings.";
            InvalidateReview();
        }
        catch (Exception error) { Status = "Couldn't undo CPU changes."; Detail = error.Message; }
        finally { Busy = false; }
    }

    private void ShowEndedSession()
    {
        RestoreAvailable = false;
        _journal = null;
        SelectedProcess = null;
        InvalidateReview();
        Status = "That app has closed.";
        Detail = "Its temporary CPU settings ended when it closed. Pick another running app.";
    }

    private void InvalidateReview() { _review = null; HasReview = false; ReviewSummary = ""; }
    private void RefreshCommands()
    {
        foreach (var property in new[] { nameof(CanChooseProcess), nameof(CanChooseCpus), nameof(CanPreview), nameof(CanApply), nameof(CanRestore) }) OnPropertyChanged(property);
    }
}
