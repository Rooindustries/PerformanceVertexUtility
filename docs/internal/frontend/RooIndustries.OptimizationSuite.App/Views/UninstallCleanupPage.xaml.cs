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

    public UninstallCleanupViewModel ViewModel { get; } = new();

    public UninstallCleanupPage()
    {
        InitializeComponent();
        ShowSection(false);
        ApplyLayout();
        ViewModel.PropertyChanged += (_, args) => { if (args.PropertyName == nameof(ViewModel.HasSelection)) ApplyLayout(); };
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

    private void MasterDetail_SizeChanged(object sender, SizeChangedEventArgs e) => ApplyLayout();

    private void ApplyLayout()
    {
        var open = ViewModel.HasSelection;
        var stacked = open && MasterDetail.ActualWidth < CompactThreshold;
        var beside = open && !stacked;
        DetailPane.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        DetailColumn.Width = beside ? new GridLength(1.1, GridUnitType.Star) : new GridLength(0);
        TopRow.Height = stacked ? GridLength.Auto : new GridLength(1, GridUnitType.Star);
        DetailRow.Height = stacked ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        Grid.SetColumnSpan(ListPane, beside ? 1 : 2);
        Grid.SetRow(DetailPane, stacked ? 2 : 1);
        Grid.SetColumn(DetailPane, stacked ? 0 : 1);
        Grid.SetColumnSpan(DetailPane, stacked ? 2 : 1);
        ListPane.MaxHeight = stacked ? Math.Max(220, MasterDetail.ActualHeight / 2) : double.PositiveInfinity;
    }
}
