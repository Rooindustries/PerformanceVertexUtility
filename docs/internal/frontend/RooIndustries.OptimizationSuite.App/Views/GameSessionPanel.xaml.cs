using System;
using System.IO;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using RooIndustries.OptimizationSuite.ViewModels;
using Microsoft.Windows.Storage.Pickers;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class GameSessionPanel : UserControl
{
    public GameSessionViewModel ViewModel { get; } = new();
    private bool _initialized;
    private bool _moved;
    private readonly ChangeWatch _watch;
    private readonly ForegroundPoll _poll;
    public GameSessionPanel()
    {
        GameSessionViewModel.PresetsPath = App.CatalogsDirectory is { } catalogs ? Path.Combine(catalogs, "launch-presets.json") : null;
        InitializeComponent();
        _watch = new(work => DispatcherQueue.TryEnqueue(async () => await work()), CatchUpAsync);
        ViewModel.RefreshThrough = _watch.RefreshAsync;
        _poll = new(async cancel =>
        {
            await ViewModel.ObserveAsync();
            if (!cancel.IsCancellationRequested && ViewModel.Profiles.Count > 0) await ViewModel.RefreshProfilesAsync();
        });
        SetAccent(AddGame, ViewModel.NoGames);
        ViewModel.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(ViewModel.NoGames)) SetAccent(AddGame, ViewModel.NoGames);
            if (args.PropertyName == nameof(ViewModel.Step)) { _moved = true; MoveFocus(); }
            else if (_moved && args.PropertyName == nameof(ViewModel.Busy) && !ViewModel.Busy) MoveFocus();
            if (args.PropertyName == nameof(ViewModel.Busy)) { if (ViewModel.Busy) _watch.OperationStarted(); else _watch.OperationEnded(); }
            if (args.PropertyName is nameof(ViewModel.SelectedLauncher) or nameof(ViewModel.SelectedSession) && ViewModel.SelectedLauncher is null && ViewModel.SelectedSession is null && _watch.Changed && IsLoaded) _watch.Run(revisit: false);
        };
        Unloaded += (_, _) => { _poll.Stop(); _watch.Stop(); App.Operations.GameSessionsChanged -= SessionsChanged; };
        Loaded += async (_, _) =>
        {
            ViewModel.ShowAdvanced = !App.Theme.SimpleMode;
            _watch.Start();
            App.Operations.GameSessionsChanged += SessionsChanged;
            if (!_initialized) { _initialized = true; _watch.MarkSeen(); await ViewModel.InitializeAsync(); }
            else _watch.Run(revisit: true);
            if (IsLoaded) _poll.Start();
        };
    }
    public async System.Threading.Tasks.Task ShowSessionAsync(string? root)
    {
        for (var waited = 0; waited < 300 && (!IsLoaded || ViewModel.Busy || ViewModel.Sessions.Count == 0); waited++) await System.Threading.Tasks.Task.Delay(100);
        if (IsLoaded && ViewModel.CanChooseSession && ViewModel.Sessions.FirstOrDefault(entry => entry.SessionRoot == root) is { } session) ViewModel.SelectedSession = session;
    }

    private void MoveFocus() => DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
    {
        if (!IsLoaded || !_moved || ViewModel.Busy) return;
        _moved = false;
        Scroller.ChangeView(null, 0, null, disableAnimation: true);
        (ViewModel.ShowGame ? LauncherPicker : ViewModel.ShowReview ? StartButton : ViewModel.CanStop ? StopButton : FocusManager.FindFirstFocusableElement(Scroller) as Control)?.Focus(FocusState.Programmatic);
    });

    private static void SetAccent(Button button, bool accent)
    {
        if (accent) button.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        else button.ClearValue(StyleProperty);
    }

    private void Boost_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: GameRow row } button) SetAccent(button, row.First);
    }

    private async void Boost_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is GameRow row) await ViewModel.BoostAsync(row);
    }

    private async System.Threading.Tasks.Task CatchUpAsync(bool revisit)
    {
        if (!IsLoaded) return;
        var changed = _watch.Changed;
        if ((!revisit && !changed) || ViewModel.Busy) return;
        if (ViewModel.SelectedSession is null && ViewModel.SelectedLauncher is null || revisit && ViewModel.HasSession && !ViewModel.Active) await ViewModel.CatchUpAsync();
        else if (changed && ViewModel.SelectedSession is null) { _watch.MarkSeen(); ViewModel.NoteChanged(); }
    }

    private void SessionsChanged() => DispatcherQueue.TryEnqueue(async () => { if (IsLoaded) await ViewModel.SessionsChangedAsync(); });

    private async void TurnOff_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is LaunchProfileRow row) await RowFocus.RunAsync(ProfileList, row, StatusText, () => ViewModel.TurnOffProfileAsync(row));
    }

    private async void Stop_Click(object sender, RoutedEventArgs e) => await RowFocus.RunAsync(null, null, StatusText, () => ViewModel.StopCommand.ExecuteAsync(null));
    private async void Recover_Click(object sender, RoutedEventArgs e) => await RowFocus.RunAsync(null, null, StatusText, () => ViewModel.RecoverCommand.ExecuteAsync(null));

    private void CoreChoice_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is GameCoreChoice choice) ViewModel.UseCoreChoice(choice);
    }

    private async void Browse_Click(object sender, RoutedEventArgs e)
    {
        if (!ViewModel.CanEdit || App.MainWindow is null) return;
        try
        {
            var picker = new FileOpenPicker(App.MainWindow.AppWindow.Id); picker.FileTypeFilter.Add(".exe");
            var file = await picker.PickSingleFileAsync();
            if (file is not null && ViewModel.CanEdit) ViewModel.GamePath = file.Path;
        }
        catch (Exception error) { ViewModel.Detail = error.Message; }
    }
}
