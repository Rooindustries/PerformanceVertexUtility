using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed partial class NextRow(string id, string icon, string title, string tag) : ObservableObject
{
    public string Id { get; } = id;
    public string Icon { get; } = icon;
    public string Title { get; } = title;
    public string Tag { get; } = tag;
    [ObservableProperty] private string _state = DashboardViewModel.Checking;
}

public partial class DashboardViewModel : PageViewModelBase
{
    public const string Checking = "Checking…";
    private const string Unknown = "Couldn't check";
    private const string SeeChanges = "See the changes";
    private static bool _prefetched;

    [ObservableProperty] private string _processor = Checking;
    [ObservableProperty] private string _graphics = Checking;
    [ObservableProperty] private string _memoryValue = Checking;
    [ObservableProperty] private string _gameName = Checking;
    [ObservableProperty] private string _presetLabel = SeeChanges;
    [ObservableProperty] private bool _showPreset = true;
    [ObservableProperty] private string _tweaksOn = "";

    public bool NotAdministrator { get; } = !App.IsAdministrator();
    public bool ShowFacts => string.IsNullOrEmpty(ErrorMessage);
    public NextRow[] NextRows { get; } =
    [
        new("HomeGames", "game", "Set up a game", "profiles"),
        new("HomeApps", "apps", "Remove apps you don't use", "uninstall"),
        new("HomeBackground", "activity", "Limit background apps", "processes"),
        new("HomeDriver", "gpu", "Check your graphics driver", "drivers"),
    ];
    private NextRow Games => NextRows[0];
    private NextRow Apps => NextRows[1];
    private NextRow Background => NextRows[2];
    private NextRow Driver => NextRows[3];

    protected override void OnPropertyChanged(System.ComponentModel.PropertyChangedEventArgs e)
    {
        base.OnPropertyChanged(e);
        if (e.PropertyName == nameof(ErrorMessage)) base.OnPropertyChanged(new System.ComponentModel.PropertyChangedEventArgs(nameof(ShowFacts)));
    }

    protected override async Task LoadCoreAsync()
    {
        var fresh = Fresh && !Quiet;
        try { await ReadFactsAsync(fresh); }
        finally { _ = ReadStatesAsync(fresh); }
    }

    private async Task ReadFactsAsync(bool fresh)
    {
        var inventoryRead = App.Live.GetProcessInventoryResultAsync(fresh: Fresh);
        var hardware = (await App.Live.GetDriverHardwareResultAsync(fresh: fresh)).Value;
        var gpus = hardware?.Gpus ?? new List<GpuInfo>();
        var gpu = gpus.FirstOrDefault(DriversProfilesViewModel.IsNvidia) ?? gpus.FirstOrDefault(DriversProfilesViewModel.IsAmd) ?? gpus.FirstOrDefault();
        var driver = gpu is null ? null : DriversProfilesViewModel.IsNvidia(gpu) ? DriversProfilesViewModel.NvidiaDriverVersion(gpu.DriverVersion) : gpu.DriverVersion?.Trim();
        Processor = CleanDevice(hardware?.Cpu?.Name);
        Graphics = CleanDevice(gpu?.Name);
        Driver.State = string.IsNullOrEmpty(driver) ? Unknown : driver;

        var inventoryResult = await inventoryRead;
        if (inventoryResult.Value is not { Summary: { } summary } inventory)
        {
            Background.State = Unknown;
            ErrorMessage = inventoryResult.Error ?? "Couldn't read running apps. Select Refresh to try again.";
            return;
        }
        Background.State = summary.BackgroundProcessCount + " running";
        var game = inventory.Processes?.FirstOrDefault(process => process.Category == "foregroundGame");
        GameName = game is null ? "None" : Naming.FriendlyName(game.Name);
        var total = hardware?.Memory?.TotalPhysicalBytes ?? 0;
        MemoryValue = MemoryUsage.UsedPercent(total, summary.AvailableMemoryBytes) is null ? Unknown
            : Format.Bytes(total - summary.AvailableMemoryBytes!.Value) + " of " + Format.Bytes(total);
    }

    private int _reads;
    private async Task ReadStatesAsync(bool fresh)
    {
        var read = ++_reads;
        if (!_prefetched)
        {
            _prefetched = true;
            await App.Operations.PrefetchWindowsTweaks();
            _ = App.Live.GetProcessClassificationResultAsync(allowStale: true, background: true);
        }
        await Task.WhenAll(ReadGamesAsync(read), ReadAppsAsync(read), ReadTweaksOnAsync(read, fresh), ReadPresetAsync(read, fresh));
    }

    private async Task ReadGamesAsync(int read)
    {
        var sessions = await TryAsync(() => App.Operations.ReadGameSessionsAsync());
        if (read != _reads) return;
        var games = sessions?.Select(session => session.Worker.State?.Preview.GamePath).OfType<string>().Distinct(StringComparer.OrdinalIgnoreCase).Count();
        Games.State = games switch { null => Unknown, 0 => "No games yet", 1 => "1 game", _ => games + " games" };
    }

    private async Task ReadAppsAsync(int read)
    {
        var installed = await TryAsync(() => App.Live.GetInstalledAppsAsync(background: true));
        if (read != _reads) return;
        Apps.State = installed?.Apps is { } apps ? apps.Count(app => app.IsListable || app.SourceType == "appx" && !app.Protected) + " installed" : Unknown;
    }

    private async Task ReadTweaksOnAsync(int read, bool fresh)
    {
        var recovery = await TryAsync(() => App.Operations.ReadWindowsRecoveryAsync(fresh, background: true));
        if (read != _reads) return;
        if (recovery is null) { TweaksOn = "Couldn't check what can be undone"; return; }
        var on = (recovery.State?.Profiles ?? []).SelectMany(profile => profile.Selections).Select(selection => selection.SettingId).Distinct(StringComparer.Ordinal).Count();
        TweaksOn = recovery.Pending is not null ? "A Windows change didn't finish" : on switch { 0 => "", 1 => "1 setting is on", _ => on + " settings are on" };
    }

    private TweakInspection? _inspection;
    private long _inspected;
    private async Task ReadPresetAsync(int read, bool fresh)
    {
        if (fresh) _inspection = null;
        var catalog = await TryAsync(() => App.Operations.ReadWindowsTweakCatalogAsync(background: true));
        if (read != _reads) return;
        if (catalog is not null && (_inspection is null || TweakEngine.HasTransientErrors(_inspection) || !DataGeneration.IsCurrent(_inspected)))
        {
            var generation = DataGeneration.Snapshot();
            var inspection = await TryAsync(() => App.Operations.ReadWindowsTweaksAsync(fresh, background: true));
            if (read != _reads) return;
            (_inspection, _inspected) = (inspection, generation);
        }
        ShowChanges(catalog);
    }

    private void ShowChanges(TweakCatalogResult? catalog)
    {
        var preset = catalog?.Catalog.Presets.FirstOrDefault(preset => preset.Id == WindowsTweaksViewModel.FpsPresetId);
        if (preset is null || _inspection is null)
        {
            ShowPreset = catalog is null || preset is not null;
            PresetLabel = SeeChanges;
            return;
        }
        var statuses = _inspection.Settings.ToLookup(status => status.Id, StringComparer.Ordinal);
        var changes = preset.Selections.Count(selection => statuses[selection.SettingId].Any(status => status is { Supported: true, Error: null }
            && status.AvailableChoices?.Contains(selection.OptionId) != false && !status.ConfiguredChoices.Contains(selection.OptionId)));
        ShowPreset = changes > 0;
        PresetLabel = changes == 1 ? "See 1 change" : "See the " + changes + " changes";
    }

    private static async Task<T?> TryAsync<T>(Func<Task<T>> read) where T : class?
    {
        try { return await Task.Run(read); }
        catch (Exception error) { AppLog.Write("home", error.Message); return null; }
    }

    private static string CleanDevice(string? name) => string.IsNullOrWhiteSpace(name) ? Unknown
        : name.Replace("(R)", "").Replace("(TM)", "").Replace("(C)", "").Replace("  ", " ").Trim();
}
