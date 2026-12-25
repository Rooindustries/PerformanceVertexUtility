using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.Windows.Storage.Pickers;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class WindowsTweaksPage : Page, IRevalidatingPage
{
    public System.Threading.Tasks.Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public WindowsTweaksViewModel ViewModel { get; } = new();
    private WindowsRestorePointReview? _pendingRestorePoint;
    private bool _simpleMode;
    private bool _reviewing;
    private bool _focusWaiting;
    private bool _cleared;
    public WindowsTweaksPage()
    {
        _simpleMode = App.Theme.SimpleMode;
        ViewModel.ShowAdvanced = !_simpleMode;
        InitializeComponent();
        ViewModel.PropertyChanged += MoveFocusWithReview;
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) =>
        {
            App.Theme.SimpleModeChanged += ApplySimpleMode;
            ApplySimpleMode();
            await ViewModel.ShowAsync();
        };
        Unloaded += (_, _) => App.Theme.SimpleModeChanged -= ApplySimpleMode;
    }
    private void ApplySimpleMode()
    {
        if (_simpleMode == App.Theme.SimpleMode) return;
        _simpleMode = App.Theme.SimpleMode;
        ViewModel.ShowAdvanced = !_simpleMode;
    }
    private DataTemplate RowTemplate(bool advanced) => (DataTemplate)Resources[advanced ? "AdvancedRowTemplate" : "SimpleRowTemplate"];
    private void Section_PointerEntered(object sender, PointerRoutedEventArgs args) => SetPointerOver(sender, true);
    private void Section_PointerExited(object sender, PointerRoutedEventArgs args) => SetPointerOver(sender, false);
    private static void SetPointerOver(object row, bool over) { if (((FrameworkElement)row).DataContext is TweakSection section) section.IsPointerOver = over; }
    private void TrimSearchHint(object sender, RoutedEventArgs args)
    {
        if (VisualTreeHelper.GetChildrenCount(SearchBox) > 0 && VisualTreeHelper.GetChild(SearchBox, 0) is Grid root && root.Children.OfType<TextBlock>().FirstOrDefault(part => part.Name == "PlaceholderTextContentPresenter") is { } hint) hint.TextTrimming = TextTrimming.CharacterEllipsis;
    }
    private Style PresetButtonStyle(bool picked) => (Style)Application.Current.Resources[picked ? "DefaultButtonStyle" : "AccentButtonStyle"];
    private bool HasText(string text) => text.Length > 0;
    private string SettingCount(int count) => count == 1 ? "1 setting" : count + " settings";
    private void MoveFocusWithReview(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName is not (nameof(ViewModel.HasReview) or nameof(ViewModel.Busy))) return;
        if (_reviewing != ViewModel.HasReview) { _reviewing = ViewModel.HasReview; _focusWaiting = true; }
        if (_focusWaiting && !ViewModel.Busy) DispatcherQueue.TryEnqueue(PlaceFocus);
    }
    private void PlaceFocus()
    {
        if (!_focusWaiting || ViewModel.Busy) return;
        _focusWaiting = false;
        UpdateLayout();
        if (ViewModel.HasReview) { ReviewView.ChangeView(null, 0, null, true); ReviewHeading.Focus(FocusState.Programmatic); }
        else if (!(_cleared && (ClearButton.Focus(FocusState.Programmatic) || UndoButton.Focus(FocusState.Programmatic))) && !ReviewButton.Focus(FocusState.Programmatic) && !SettingsList.Focus(FocusState.Programmatic)) SearchBox.Focus(FocusState.Programmatic);
        _cleared = false;
    }
    private void Clear_Click(object sender, RoutedEventArgs args)
    {
        _cleared = _focusWaiting = true;
        DispatcherQueue.TryEnqueue(PlaceFocus);
    }
    private readonly Windows.UI.ViewManagement.UISettings _uiSettings = new();
    private Thickness SectionMargin(bool advanced) => new(0, advanced ? 0 : 14, -16, 0);
    private void SimpleRowSizeChanged(object sender, SizeChangedEventArgs args) => PlaceState((Grid)sender, 150);
    private void PlaceState(Grid row, double width)
    {
        var below = XamlRoot.Size.Width < 900 || _uiSettings.TextScaleFactor >= 1.5;
        var text = (StackPanel)row.Children[0];
        var state = row.Children.Concat(text.Children).OfType<TextBlock>().Single(child => child.Name == "RowState");
        if (below && state.Parent == row) { row.Children.Remove(state); text.Children.Insert(1, state); }
        else if (!below && state.Parent == text) { text.Children.Remove(state); row.Children.Insert(1, state); }
        state.Margin = new Thickness(0, below ? 4 : 0, 0, 0);
        row.ColumnDefinitions[1].Width = new GridLength(below ? 0 : width);
    }
    private void SettingRowSizeChanged(object sender, SizeChangedEventArgs args)
    {
        var row = (Grid)sender;
        var compact = args.NewSize.Width < 720;
        var title = row.Children.OfType<FrameworkElement>().Single(child => child.Name == "RowName");
        var current = (StackPanel)row.Children.OfType<FrameworkElement>().Single(child => child.Name == "RowCurrent");
        var actions = (StackPanel)row.Children.OfType<FrameworkElement>().Single(child => child.Name == "RowActions");
        PlaceState((Grid)title, 100);
        Grid.SetColumnSpan(title, compact ? 3 : 1);
        Grid.SetRow(current, compact ? 1 : 0); Grid.SetColumn(current, compact ? 0 : 1);
        Grid.SetRow(actions, compact ? 1 : 0); Grid.SetColumn(actions, compact ? 1 : 2); Grid.SetColumnSpan(actions, compact ? 2 : 1);
        current.VerticalAlignment = actions.VerticalAlignment = compact ? VerticalAlignment.Top : VerticalAlignment.Center;
        current.Children[0].Visibility = actions.Children[0].Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        row.RowSpacing = compact ? 8 : 0;
        ColumnLabels.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
    }
    private void PresetTextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        if (args.Reason == AutoSuggestionBoxTextChangeReason.UserInput) ViewModel.FilterPresets(sender.Text);
    }
    private void PresetChosen(AutoSuggestBox sender, AutoSuggestBoxSuggestionChosenEventArgs args)
    {
        if (args.SelectedItem is TweakChoice choice) ViewModel.SelectedPreset = choice;
    }
    private void OpenAppGroup(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: string group } && App.MainWindow is MainWindow window) window.OpenAppGroup(group);
    }
    private async void OpenWindowsTool(object sender, RoutedEventArgs args)
    {
        try
        {
            if (sender is not MenuFlyoutItem { Tag: string action }) return;
            if (action == "oosu") { if (App.MainWindow is MainWindow window) window.FindTool("ShutUp"); return; }
            if (action == "recall")
            {
                await RooIndustries.Optimizer.RuntimeEnvironment.OpenInExplorer("ms-settings:privacy");
                ViewModel.Status = "Open Recall & snapshots in Windows Settings";
                ViewModel.Detail = "Open Recall & snapshots, expand Delete snapshots, then choose Delete all. Windows asks for Windows Hello where required. Deleted snapshots cannot be restored.";
                return;
            }
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            var start = action switch
            {
                "protection" => new ProcessStartInfo(Path.Combine(system, "SystemPropertiesProtection.exe")),
                "bitlocker" => new ProcessStartInfo(Path.Combine(system, "control.exe"), "/name Microsoft.BitLockerDriveEncryption"),
                "cleanup" => new ProcessStartInfo(Path.Combine(system, "cleanmgr.exe")),
                "folders" => new ProcessStartInfo(Path.Combine(system, "control.exe"), "folders"),
                _ => throw new InvalidOperationException("Unknown Windows tool."),
            };
            start.UseShellExecute = false;
            RooIndustries.Optimizer.RuntimeEnvironment.Apply(start);
            if (action == "cleanup")
                start.Environment["TEMP"] = start.Environment["TMP"] = RooIndustries.Optimizer.RuntimeEnvironment.ExpandUserVariables("%TEMP%");
            using var process = await Task.Run(() => Process.Start(start));
        }
        catch (Exception error) { ViewModel.Status = "Couldn't open this Windows tool."; ViewModel.Detail = error.Message; }
    }
    private async void ImportSettings(object sender, RoutedEventArgs args)
    {
        if (!ViewModel.CanEdit) return;
        try
        {
            var picker = new FileOpenPicker(App.MainWindow!.AppWindow.Id); picker.FileTypeFilter.Add(".json");
            var file = await picker.PickSingleFileAsync(); if (file is null) return;
            ViewModel.Busy = true; await App.Operations.ImportWindowsSettingsAsync(file.Path); ViewModel.Busy = false;
            await ViewModel.RefreshCommand.ExecuteAsync(null); await ViewModel.WaitForLoadAsync(); ViewModel.SelectedSection = ViewModel.AllSettings; ViewModel.ShowAdvanced = true; ViewModel.Source = "Custom settings";
            ViewModel.Status = "Settings file imported"; ViewModel.Detail = "Pick an imported preset or setting, then select Review changes. Importing does not change Windows.";
        }
        catch (Exception error) { ViewModel.Status = "Couldn't import this settings file. Check that it's a valid JSON file and try again."; ViewModel.Detail = error.Message; }
        finally { ViewModel.Busy = false; }
    }
    public async Task ShowOwnershipAsync(string path, bool confirm = false)
    {
        var waited = System.Diagnostics.Stopwatch.StartNew();
        while (!IsLoaded || ViewModel.Busy)
        {
            if (waited.Elapsed > TimeSpan.FromMinutes(2)) { ViewModel.Status = "Couldn't open the file ownership review"; ViewModel.Detail = "Windows settings are still loading. Open the review again from Advanced tools."; return; }
            await Task.Delay(50);
        }
        try
        {
            if (confirm && (ViewModel.HasReview || ViewModel.HasPendingChanges))
            {
                var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "Review file ownership", Content = path + "\n\nThis replaces the changes you are reviewing on this page.", PrimaryButtonText = "Review changes", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
                if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            }
            await ViewModel.ReviewOwnershipAsync(path);
        }
        catch (Exception error) { AppLog.Write("windows-settings", "File ownership review did not open: " + error.Message); ViewModel.Status = "Couldn't open the file ownership review"; ViewModel.Detail = "Close any open dialog, then open the review again."; }
    }
    private async void ReviewFileOwnership(object sender, RoutedEventArgs args)
    {
        var path = new TextBox { Header = "File or folder", PlaceholderText = @"C:\Path\Item", MinWidth = 440 };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "Review file ownership", Content = path, PrimaryButtonText = "Review changes", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary) await ShowOwnershipAsync(path.Text);
    }
    private async void CreateRestorePoint(object sender, RoutedEventArgs args)
    {
        var pending = _pendingRestorePoint is not null;
        var fresh = new CheckBox { Content = "Allow a new point even if Windows created one recently", Visibility = pending ? Visibility.Collapsed : Visibility.Visible };
        var text = new TextBlock { Text = pending ? "Checks if the restore point you requested is ready without creating a new one." : "Creates a Windows restore point. If you check the box below, the app briefly lifts Windows' restore point cooldown and puts it back afterward.", TextWrapping = TextWrapping.Wrap, MaxWidth = 500 };
        var content = new StackPanel { Spacing = 12 }; content.Children.Add(text); content.Children.Add(fresh);
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = pending ? "Check restore point" : "Create a Windows restore point", Content = content, PrimaryButtonText = pending ? "Check restore point" : "Create restore point", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        ViewModel.Busy = true; ViewModel.Status = "Creating Windows restore point…";
        try
        {
            await ViewModel.OwnAsync(async () =>
            {
                _pendingRestorePoint ??= await App.Operations.PreviewRestorePointAsync(fresh.IsChecked == true);
                var result = await App.Operations.CreateRestorePointAsync(_pendingRestorePoint);
                if (!result.Pending) _pendingRestorePoint = null;
                ViewModel.Status = result.Created && result.AvailableNow ? "Windows restore point verified" : result.Pending ? "Windows is still preparing the restore point" : "No new restore point was confirmed";
                ViewModel.Detail = result.Message;
            });
        }
        catch (Exception error) { ViewModel.Status = "Couldn't confirm the restore point."; ViewModel.Detail = error.Message + " Check System Protection in Windows, and check Undo if the cooldown setting needs restoring."; }
        finally { ViewModel.Busy = false; }
    }
}
