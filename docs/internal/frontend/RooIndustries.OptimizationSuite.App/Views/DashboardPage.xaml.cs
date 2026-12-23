using System;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class DashboardPage : Page, IRevalidatingPage
{
    private readonly Windows.UI.ViewManagement.UISettings _uiSettings = new();
    private double TextScale => _uiSettings.TextScaleFactor;
    public System.Threading.Tasks.Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public DashboardViewModel ViewModel { get; } = new();
    public DashboardPage()
    {
        InitializeComponent();
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) => await ViewModel.InitializeAsync();
    }

    private void Content_SizeChanged(object sender, SizeChangedEventArgs args)
        => Actions.Orientation = args.NewSize.Width < 440 * TextScale ? Orientation.Vertical : Orientation.Horizontal;

    private void NextRow_SizeChanged(object sender, SizeChangedEventArgs args)
    {
        var row = (Grid)sender;
        var state = row.Children.OfType<TextBlock>().Last();
        var under = args.NewSize.Width < 480 * TextScale;
        row.ColumnDefinitions[2].Width = new GridLength(under ? 0 : 160 * TextScale);
        Grid.SetRow(state, under ? 1 : 0);
        Grid.SetColumn(state, under ? 1 : 2);
    }

    private async void Refresh_Click(object sender, RoutedEventArgs args) => await ViewModel.ReloadAsync();

    private async void Preset_Click(object sender, RoutedEventArgs args)
    {
        try { if (App.MainWindow is MainWindow window) await window.ShowFpsPresetAsync(); }
        catch (Exception error) { AppLog.Write("home", "The preset review did not open: " + error.Message); }
    }

    private void Open_Click(object sender, RoutedEventArgs args)
    {
        if (sender is Button { Tag: string tag }) (App.MainWindow as MainWindow)?.SelectNav(tag);
    }

    private void NextRow_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not Button { Tag: string tag } || App.MainWindow is not MainWindow window) return;
        if (tag == "processes") window.ShowProcesses();
        else window.SelectNav(tag);
    }
}
