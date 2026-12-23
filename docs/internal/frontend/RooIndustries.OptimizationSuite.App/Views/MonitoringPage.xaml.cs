using System;
using System.Threading.Tasks;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class MonitoringPage : Page, IRevalidatingPage
{
    public System.Threading.Tasks.Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public MonitoringViewModel ViewModel { get; } = new();

    public MonitoringPage()
    {
        InitializeComponent();
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) =>
        {
            await ViewModel.InitializeAsync();
        };
    }

    private int _visit;
    protected override void OnNavigatedFrom(Microsoft.UI.Xaml.Navigation.NavigationEventArgs e) => _visit++;

    private async void ReviewTimer(object sender, Microsoft.UI.Xaml.RoutedEventArgs args)
    {
        if (!await ApproveAsync((Button)sender, "Run the timer test?", "Windows uses a faster timer during the test, then goes back to normal.", "Run timer test")) return;
        ViewModel.LatencySessionApproved = true;
        try { await ViewModel.RunTimerSessionCommand.ExecuteAsync(null); }
        finally { ViewModel.LatencySessionApproved = false; }
    }

    private async void ReviewShaderCache(object sender, Microsoft.UI.Xaml.RoutedEventArgs args)
    {
        if (!await ApproveAsync((Button)sender, "Check the shader cache?", "This checks the cache folders and backup space. No files are deleted.", "Check shader cache")) return;
        ViewModel.ShaderCacheApproved = true;
        try { await ViewModel.PrepareShaderCacheCommand.ExecuteAsync(null); }
        finally { ViewModel.ShaderCacheApproved = false; }
    }

    private async Task<bool> ApproveAsync(Button source, string title, string effect, string action)
    {
        var visit = _visit;
        await ViewModel.CheckStutterPlanCommand.ExecuteAsync(null);
        if (!ViewModel.StutterPlanReviewed) return false;
        if (visit != _visit)
        {
            ViewModel.ClearStutterStatus();
            return false;
        }
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = title,
            Content = new TextBlock { Text = effect, TextWrapping = Microsoft.UI.Xaml.TextWrapping.Wrap },
            PrimaryButtonText = action,
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
        };
        try
        {
            if (await dialog.ShowAsync() == ContentDialogResult.Primary) return true;
            source.Focus(Microsoft.UI.Xaml.FocusState.Programmatic);
        }
        catch (Exception error) { AppLog.Write("timer-cache", "The approval could not be shown: " + error.Message); }
        ViewModel.ClearStutterStatus();
        return false;
    }

    private void OpenTimerSettings(object sender, Microsoft.UI.Xaml.RoutedEventArgs args)
    {
        if (App.MainWindow is MainWindow window) window.FindWindowsSetting("timer");
    }
}
