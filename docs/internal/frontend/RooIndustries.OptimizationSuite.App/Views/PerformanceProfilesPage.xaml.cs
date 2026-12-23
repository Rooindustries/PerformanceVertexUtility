using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class PerformanceProfilesPage : Page, IRevalidatingPage
{
    private readonly UIElement[] _tabs;
    public Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public PerformanceProfilesViewModel ViewModel { get; } = new();
    public PerformanceProfilesPage()
    {
        InitializeComponent();
        _tabs = TabHost.Children.ToArray();
        TabHost.Children.Clear();
        ShowTab(0);
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) => await ViewModel.InitializeAsync();
    }
    public Task ShowGameAsync(string? session)
    {
        ShowTab(0);
        return GameBoost.ShowSessionAsync(session);
    }
    public void ShowProcesses() => ShowTab(1);

    private void ShowTab(int index) => ProcessTabs.SelectedItem = ProcessTabs.Items[index];

    private void Tab_Changed(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        if (_tabs is null || sender.SelectedItem is not { } item) return;
        TabHost.Children.Clear();
        TabHost.Children.Add(_tabs[sender.Items.IndexOf(item)]);
    }
}
