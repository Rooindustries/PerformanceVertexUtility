using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.OptimizationSuite.ViewModels;

namespace RooIndustries.OptimizationSuite.Views;

public sealed partial class ToolsDiagnosticsPage : Page, IRevalidatingPage
{
    public System.Threading.Tasks.Task RevalidateAsync() => ViewModel.RevalidateAsync();
    public ToolsDiagnosticsViewModel ViewModel { get; } = new();
    public ToolsDiagnosticsPage()
    {
        InitializeComponent();
        NavigationCacheMode = Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Required;
        Loaded += async (_, _) => await ViewModel.InitializeAsync();
    }
    private void OpenFirmware(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(FirmwarePage));
    private async void Refresh(object sender, RoutedEventArgs e) => await ViewModel.ReloadAsync();
    private async void OpenTool(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: ToolRow tool } button)
        {
            button.IsEnabled = false;
            try { await ViewModel.OpenAsync(tool); }
            finally { button.IsEnabled = true; }
        }
    }
}
