using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class RestoreLogsPage : Page, IRevalidatingPage
{
    public Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public RestoreLogsViewModel ViewModel { get; } = new();

    public RestoreLogsPage()
    {
        InitializeComponent();
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) => { ViewModel.Opened(); await ViewModel.InitializeAsync(); };
        Unloaded += (_, _) => ViewModel.Closed();
    }
    private async void Undo_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not UndoRow row) return;
        var frame = Frame;
        switch (row.Kind)
        {
            case UndoKind.OpenGames or UndoKind.OpenProcesses:
                (App.MainWindow as MainWindow)?.SelectNav("profiles");
                if (frame.Content is not PerformanceProfilesPage games) return;
                if (row.Kind == UndoKind.OpenProcesses) games.ShowProcesses(); else await games.ShowGameAsync(row.Target);
                break;
            case UndoKind.OpenWindowsProfile or UndoKind.OpenWindowsRecovery:
                (App.MainWindow as MainWindow)?.SelectNav("windows");
                if (frame.Content is WindowsTweaksPage windows) await OpenReviewAsync(frame, windows, row);
                break;
            case UndoKind.OpenBios:
                (App.MainWindow as MainWindow)?.SelectNav("tools");
                frame.Navigate(typeof(FirmwarePage));
                break;
            default:
                await RowFocus.RunAsync(UndoList, row, StatusText, () => ViewModel.UndoAsync(row));
                break;
        }
    }

    private static async Task OpenReviewAsync(Frame frame, WindowsTweaksPage page, UndoRow row)
    {
        var windows = page.ViewModel;
        for (var waited = 0; waited < 300 && ReferenceEquals(frame.Content, page); waited++)
        {
            await Task.Delay(100);
            if (windows.Busy) continue;
            if (windows.CanReviewRecovery)
            {
                if (row.Kind == UndoKind.OpenWindowsRecovery) windows.ReviewRecoveryCommand.Execute(null);
                return;
            }
            if (windows.Profiles.FirstOrDefault(choice => choice.Id == row.Target) is not { } profile) continue;
            windows.SelectedProfile = profile;
            if (windows.ProfileId == row.Target && windows.CanRestore) windows.ReviewRestoreCommand.Execute(null);
            return;
        }
    }
}
