using System.Collections.Generic;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class SettingsViewModel : PageViewModelBase
{
    [ObservableProperty] private string _selectedThemeId;
    [ObservableProperty] private bool _reducedEffects;
    [ObservableProperty] private bool _advancedOptions;
    [ObservableProperty] private string? _productName = "Performance Vertex Utility";
    [ObservableProperty] private string? _versionText = "Version " + App.VersionText;

    public IReadOnlyList<ThemeOption> Themes => App.Theme.Options;
    public string LogFolder => AppLog.Folder;

    public SettingsViewModel()
    {
        _selectedThemeId = App.Theme.CurrentThemeId;
        _reducedEffects = App.Theme.ReducedEffects;
        _advancedOptions = !App.Theme.SimpleMode;
    }

    protected override Task LoadCoreAsync() => Task.CompletedTask;

    public event System.Action? SaveFailed;

    partial void OnSelectedThemeIdChanged(string value)
    {
        if (value != App.Theme.CurrentThemeId) ShowSaveResult(App.Theme.SetTheme(value));
    }

    partial void OnReducedEffectsChanged(bool value)
    {
        if (value != App.Theme.ReducedEffects) ShowSaveResult(App.Theme.SetReducedEffects(value));
    }

    partial void OnAdvancedOptionsChanged(bool value)
    {
        if (value == App.Theme.SimpleMode) ShowSaveResult(App.Theme.SetSimpleMode(!value));
    }

    private void ShowSaveResult(string? error)
    {
        OutOfDateNotice = error is null ? "" : "Couldn't save this setting: " + error;
        if (error is not null) SaveFailed?.Invoke();
    }
}
