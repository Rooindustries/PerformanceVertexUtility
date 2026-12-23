using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;
using Microsoft.Windows.Storage.Pickers;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class FirmwarePage : Page
{
    public FirmwareViewModel ViewModel { get; } = FirmwareViewModel.ForPage();
    public FirmwarePage()
    {
        FirmwareViewModel.WriteTestsPath = App.CatalogsDirectory is { } catalogs ? Path.Combine(catalogs, "firmware-write-tests.json") : null;
        InitializeComponent();
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) =>
        {
            BackButton.Visibility = Frame?.BackStack.LastOrDefault()?.SourcePageType == typeof(ToolsDiagnosticsPage) ? Visibility.Visible : Visibility.Collapsed;
            await ViewModel.InitializeAsync();
        };
    }
    private int _visit;
    protected override void OnNavigatedFrom(Microsoft.UI.Xaml.Navigation.NavigationEventArgs e) => _visit++;
    private void Back(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsDiagnosticsPage));
    private async void StartOver(object sender, RoutedEventArgs e)
    {
        if (!ViewModel.CanStartOver) return;
        try
        {
            if (ViewModel.HasUnsavedPicks)
            {
                var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "Discard your BIOS changes?", Content = new TextBlock { Text = "Your picked changes will be cleared. Nothing was written to your BIOS, and your original backup stays under Saved BIOS sessions.", TextWrapping = TextWrapping.Wrap, MaxWidth = 550 }, PrimaryButtonText = "Discard changes", CloseButtonText = "Keep editing", DefaultButton = ContentDialogButton.Close };
                if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            }
            await ViewModel.StartOverAsync();
        }
        catch (Exception ex) { ViewModel.Message = ex.Message; }
    }
    private async void ChoosePackage(object sender, RoutedEventArgs e)
    {
        if (ViewModel.Busy || App.MainWindow is null) return;
        var visit = _visit;
        try
        {
            var picker = new FolderPicker(App.MainWindow.AppWindow.Id);
            var folder = await picker.PickSingleFolderAsync();
            if (folder is null) return;
            var package = await Task.Run(() => ScewinProvider.Inspect(folder.Path));
            if (visit != _visit) return;
            var details = "Version: " + package.Version + "\nPublisher: " + package.Publisher + "\nSignature: " + package.Signature
                + "\n\nFiles: " + string.Join(", ", package.Files.Select(f => f.Name))
                + "\n\nUse the original package supplied for this motherboard. Its helper files will be copied into the app. No BIOS setting is changed during setup."
                + (package.Signature == "NotSigned" ? "\n\nThis executable is unsigned. Continue only if you trust the source of this exact package." : "");
            var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "Use this SCEWIN package?", Content = new TextBlock { Text = details, TextWrapping = TextWrapping.Wrap, MaxWidth = 550 }, PrimaryButtonText = "Use this package", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary) await ViewModel.SetUpAsync(folder.Path, package);
        }
        catch (Exception ex) { ViewModel.Message = ex.Message; }
    }
    private async void LoadSettings(object sender, RoutedEventArgs e) => await ViewModel.LoadAsync();
    private void CancelSetup(object sender, RoutedEventArgs e) => ViewModel.CancelSetup();
    private async void Review(object sender, RoutedEventArgs e) => await ViewModel.ReviewAsync();
    private void Edit(object sender, RoutedEventArgs e) => ViewModel.EditAgain();
    private async void Apply(object sender, RoutedEventArgs e)
    {
        if (!ViewModel.CanApply) return;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = "Write these BIOS settings?",
            Content = new TextBlock { Text = "A wrong BIOS setting can stop this PC from starting. If that happens, reset the BIOS to its defaults.\n\nIf this PC uses BitLocker or Device Encryption, find your recovery key before you restart. Windows can ask for it after a BIOS change.", TextWrapping = TextWrapping.Wrap, MaxWidth = 550 },
            PrimaryButtonText = ViewModel.ApplyLabel, CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close,
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary && ViewModel.CanApply) await ViewModel.ApplyAsync();
    }
    private async void Verify(object sender, RoutedEventArgs e) => await ViewModel.VerifyAsync();
    private async void Undo(object sender, RoutedEventArgs e) => await ViewModel.UndoAsync();
    private async void OpenSettings(object sender, RoutedEventArgs e) => await ViewModel.OpenSettingsAsync();
    private async void OpenHistory(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is FirmwareHistoryRow row) await ViewModel.OpenHistoryAsync(row);
    }
    private async void OpenFiles(object sender, RoutedEventArgs e)
    {
        if (ViewModel.SessionDirectory is not { } directory) return;
        try { await RooIndustries.Optimizer.RuntimeEnvironment.OpenInExplorer(directory); }
        catch (Exception ex) { ViewModel.Message = ex.Message; }
    }
    private bool _restarting;
    private async void Restart(object sender, RoutedEventArgs e)
    {
        if (_restarting || !ViewModel.CanRestart) return;
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "Restart this PC now?", Content = "Save your work first. Your PC will restart right away. Reopen this BIOS session afterward to check your settings.", PrimaryButtonText = "Restart now", CloseButtonText = "Later", DefaultButton = ContentDialogButton.Close };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await ViewModel.VerifyAsync();
            if (_restarting || !ViewModel.CanRestart) return;
            _restarting = true;
            AppLog.Write("firmware-restart", "Restart now confirmed on the BIOS session page; restarting Windows.");
            await Task.Run(() => SystemRestart.Restart((command, error) => AppLog.Write("firmware-restart", Path.GetFileName(command.FileName) + " boot target skipped: " + error.Message), message => AppLog.Write("firmware-restart", message)));
        }
        catch (Exception ex) { AppLog.Write("firmware-restart", "Restart failed: " + ex.Message); _restarting = false; ViewModel.Message = ex.Message; }
    }
}
