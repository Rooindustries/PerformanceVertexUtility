using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class UninstallCleanupPage : Page, IRevalidatingPage
{
    public System.Threading.Tasks.Task RevalidateAsync() => ViewModel.RevalidateAsync();
    private const double CompactThreshold = 1000;
    private bool _layoutApplied;
    private bool _compact;

    public UninstallCleanupViewModel ViewModel { get; } = new();

    public UninstallCleanupPage()
    {
        InitializeComponent();
        ShowSection(false);
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) =>
        {
            App.Theme.SimpleModeChanged += ApplySimpleMode;
            ApplySimpleMode();
            await ViewModel.InitializeAsync();
        };
        Unloaded += (_, _) => App.Theme.SimpleModeChanged -= ApplySimpleMode;
    }

    private void ApplySimpleMode()
    {
        LeftoversTab.Visibility = App.Theme.SimpleMode ? Visibility.Collapsed : Visibility.Visible;
        if (App.Theme.SimpleMode) ShowSection(false);
    }

    public void ShowTab(string tab)
    {
        CleanupTabs.Visibility = Visibility.Collapsed;
        ShowSection(tab == "leftovers");
    }

    public void ShowGroup(string group) { ShowSection(false); BulkRemoval.ViewModel.ShowGroup(group); }

    private void Tab_Changed(SelectorBar sender, SelectorBarSelectionChangedEventArgs args) => ShowSection(ReferenceEquals(sender.SelectedItem, LeftoversTab));

    private void ShowSection(bool leftovers)
    {
        MasterDetail.Visibility = leftovers ? Visibility.Visible : Visibility.Collapsed;
        BulkRemoval.Visibility = leftovers ? Visibility.Collapsed : Visibility.Visible;
        var tab = leftovers ? LeftoversTab : RemovalTab;
        if (!ReferenceEquals(CleanupTabs.SelectedItem, tab)) CleanupTabs.SelectedItem = tab;
    }

    private void AppsList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is InstalledApp app)
        {
            ViewModel.SelectedApp = app;
        }
    }

    private void MasterDetail_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        var compact = e.NewSize.Width > 0 && e.NewSize.Width < CompactThreshold;
        ListPane.MaxHeight = compact ? Math.Max(220, e.NewSize.Height / 2) : double.PositiveInfinity;
        if (_layoutApplied && compact == _compact)
        {
            return;
        }

        _layoutApplied = true;
        _compact = compact;

        if (compact)
        {
            ListColumn.Width = new GridLength(1, GridUnitType.Star);
            DetailColumn.Width = new GridLength(0);
            TopRow.Height = GridLength.Auto;
            DetailRow.Height = new GridLength(1, GridUnitType.Star);
            Grid.SetRow(DetailPane, 2);
            Grid.SetColumn(DetailPane, 0);
        }
        else
        {
            ListColumn.Width = new GridLength(1.1, GridUnitType.Star);
            DetailColumn.Width = new GridLength(1.2, GridUnitType.Star);
            TopRow.Height = new GridLength(1, GridUnitType.Star);
            DetailRow.Height = new GridLength(0);
            Grid.SetRow(DetailPane, 1);
            Grid.SetColumn(DetailPane, 1);
        }
    }
}
