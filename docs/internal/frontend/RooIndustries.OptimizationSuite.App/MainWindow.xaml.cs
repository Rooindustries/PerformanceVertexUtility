using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.Views;
using Windows.UI;

namespace RooIndustries.OptimizationSuite;

public sealed partial class MainWindow : Window
{
    private static readonly Dictionary<string, Type> PageMap = new()
    {
        ["dashboard"] = typeof(DashboardPage),
        ["profiles"] = typeof(PerformanceProfilesPage),
        ["uninstall"] = typeof(UninstallCleanupPage),
        ["leftovers"] = typeof(UninstallCleanupPage),
        ["startup"] = typeof(StartupServicesPage),
        ["drivers"] = typeof(DriversProfilesPage),
        ["memory"] = typeof(MemoryLatencyPage),
        ["windows"] = typeof(WindowsTweaksPage),
        ["bios"] = typeof(FirmwarePage),
        ["monitoring"] = typeof(MonitoringPage),
        ["tools"] = typeof(ToolsDiagnosticsPage),
        ["restore"] = typeof(RestoreLogsPage),
        ["bug"] = typeof(BugReportPage),
        ["settings"] = typeof(SettingsPage),
    };
    private static readonly Dictionary<string, string> NavIcons = new()
    {
        ["dashboard"] = "home",
        ["windows"] = "windows",
        ["profiles"] = "game",
        ["cleanup"] = "clean",
        ["hardware"] = "cpu",
        ["tools"] = "tools",
        ["restore"] = "undo",
        ["bug"] = "bug",
    };

    private string _pendingTag;
    private string? _ownershipPath;
    private string _currentTag;
    private bool _syncing;
    private NavigationViewItem? _pointedItem;
    private readonly HashSet<Page> _pages = new();
    private readonly HashSet<Page> _stalePages = new();
    private bool _closeWhenIdle;
    private bool _askingToClose;
    private readonly Microsoft.UI.System.ThemeSettings _systemTheme;
    private readonly Windows.UI.ViewManagement.UISettings _uiSettings = new();

    public MainWindow() : this("dashboard")
    {
    }

    public MainWindow(string navTag, string? ownershipPath = null)
    {
        App.Theme.RefreshContrast();
        InitializeComponent();
        Title = "Performance Vertex Utility Beta";
        if (BrandAssets.TryGetIcon() is { } icon) AppWindow.SetIcon(icon);
        _pendingTag = _currentTag = PageMap.ContainsKey(navTag) ? navTag : "dashboard";
        _ownershipPath = ownershipPath;
        ConfigureTitleBar();
        LogoImage.Source = BrandAssets.TryGetLogo();
        App.Theme.ThemeChanged += OnThemeChanged;
        _systemTheme = Microsoft.UI.System.ThemeSettings.CreateForWindowId(AppWindow.Id);
        _systemTheme.Changed += OnSystemThemeChanged;
        _uiSettings.TextScaleFactorChanged += OnTextScaleChanged;
        FitMenuToText();
        App.Theme.EffectsChanged += ApplyEffects;
        App.Theme.SimpleModeChanged += ApplySimpleMode;
        DataGeneration.Settled += OnDataSettled;
        App.Updates.Changed += OnUpdateChanged;
        Closed += OnWindowClosed;
        AppWindow.Closing += OnClosing;
        RunningChanges.Finished += OnChangesFinished;
        MemoryRelief.Attach(this);
        ContentFrame.Navigated += OnNavigated;
        MemoryRelief.PageShown();
        EarlierVersionConsent.Ask = AskEarlierVersionAsync;
        ApplyEffects();
        ApplySimpleMode();
        Nav.Loaded += OnNavLoaded;
        OnUpdateChanged();
    }

    private void OnUpdateChanged()
    {
        var state = App.Updates.State;
        UpdateBanner.Title = state.Banner;
        UpdateBanner.Message = state.BannerMessage;
        UpdateBanner.IsOpen = App.Updates.ShowBanner;
        UpdateBanner.Severity = state.Refused || state.BannerKind == "failed" ? InfoBarSeverity.Warning : state.BannerKind == "updated" ? InfoBarSeverity.Success : InfoBarSeverity.Informational;
        UpdateBannerInstall.Content = state.BannerKind == "failed" ? "Try again" : "Install update";
        UpdateBannerInstall.Visibility = state.Ready ? Visibility.Visible : Visibility.Collapsed;
        UpdateBannerInstall.IsEnabled = state.CanInstall;
        ContentFrame.IsEnabled = !state.Installing;
    }

    private async void UpdateInstall_Click(object sender, RoutedEventArgs args) => await App.Updates.InstallAsync(Content.XamlRoot);
    private void UpdateLater_Click(object sender, RoutedEventArgs args) => App.Updates.Later();

    private async void OnClosing(Microsoft.UI.Windowing.AppWindow sender, Microsoft.UI.Windowing.AppWindowClosingEventArgs args)
    {
        if (RunningChanges.Held) { args.Cancel = true; return; }
        if (!RunningChanges.Any || !ReferenceEquals(App.MainWindow, this)) return;
        args.Cancel = true;
        if (_askingToClose) return;
        _askingToClose = true;
        try
        {
            var dialog = new ContentDialog { XamlRoot = Content.XamlRoot, Title = "A change is still running",
                Content = "Closing now could stop it partway. Keep the app open until it finishes, or let it close when done.",
                PrimaryButtonText = "Close when done", CloseButtonText = "Keep open", DefaultButton = ContentDialogButton.Close };
            _closeWhenIdle = await dialog.ShowAsync() == ContentDialogResult.Primary;
            if (_closeWhenIdle && !RunningChanges.Any && !RunningChanges.Held) Close();
        }
        catch (Exception error) { AppLog.Write("close", "The running change question could not be shown: " + error.Message); }
        finally { _askingToClose = false; }
    }

    private void OnChangesFinished() => DispatcherQueue.TryEnqueue(() => { if (_closeWhenIdle && !RunningChanges.Any && !RunningChanges.Held) Close(); });

    private Task<bool> AskEarlierVersionAsync(string text)
    {
        var answer = new TaskCompletionSource<bool>();
        if (!DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                var dialog = new ContentDialog { XamlRoot = Content.XamlRoot, Title = "Saved by an older version", Content = text, PrimaryButtonText = "Continue", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
                answer.TrySetResult(await dialog.ShowAsync() == ContentDialogResult.Primary);
            }
            catch (Exception error) { AppLog.Write("start", "The older version question could not be shown: " + error.Message); answer.TrySetResult(false); }
        })) answer.TrySetResult(false);
        return answer.Task;
    }

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        if (EarlierVersionConsent.Ask?.Target == (object)this) EarlierVersionConsent.Ask = null;
        MemoryRelief.Detach(this);
        App.Theme.ThemeChanged -= OnThemeChanged;
        _systemTheme.Changed -= OnSystemThemeChanged;
        _uiSettings.TextScaleFactorChanged -= OnTextScaleChanged;
        App.Theme.EffectsChanged -= ApplyEffects;
        App.Theme.SimpleModeChanged -= ApplySimpleMode;
        DataGeneration.Settled -= OnDataSettled;
        App.Updates.Changed -= OnUpdateChanged;
        AppWindow.Closing -= OnClosing;
        RunningChanges.Finished -= OnChangesFinished;
        App.WindowClosed(this);
    }

    private void OnDataSettled() => DispatcherQueue.TryEnqueue(async () =>
    {
        try { if (ContentFrame.Content is IRevalidatingPage page) await page.RevalidateAsync(); }
        catch (Exception error) { AppLog.Write("refresh", error.ToString()); }
    });

    private void ConfigureTitleBar()
    {
        var titleBar = AppWindow.TitleBar;
        var canvas = ThemeColor("RooIndustriesAppBackgroundBrush", Color.FromArgb(255, 7, 7, 7));
        var surface = ThemeColor("RooIndustriesSurfaceElevatedBrush", Color.FromArgb(255, 9, 9, 9));
        var hover = ThemeColor("RooIndustriesSurfaceBrush", Color.FromArgb(255, 13, 13, 13));
        var text = ThemeColor("RooIndustriesTextPrimaryBrush", Color.FromArgb(255, 255, 255, 255));
        var muted = ThemeColor("RooIndustriesTextMutedBrush", Color.FromArgb(255, 143, 143, 134));

        titleBar.BackgroundColor = canvas;
        titleBar.InactiveBackgroundColor = surface;
        titleBar.ForegroundColor = text;
        titleBar.InactiveForegroundColor = muted;
        titleBar.ButtonBackgroundColor = canvas;
        titleBar.ButtonInactiveBackgroundColor = surface;
        titleBar.ButtonForegroundColor = text;
        titleBar.ButtonInactiveForegroundColor = muted;
        titleBar.ButtonHoverBackgroundColor = hover;
        titleBar.ButtonHoverForegroundColor = text;
        titleBar.ButtonPressedBackgroundColor = surface;
        titleBar.ButtonPressedForegroundColor = text;
    }

    private static Color ThemeColor(string key, Color fallback)
    {
        if (Application.Current.Resources.TryGetValue(key, out var value))
        {
            if (value is SolidColorBrush solid)
            {
                return solid.Color;
            }

            if (value is LinearGradientBrush gradient && gradient.GradientStops.Count > 0)
            {
                return gradient.GradientStops[gradient.GradientStops.Count - 1].Color;
            }
        }

        return fallback;
    }

    private void ApplySimpleMode() => ShowAdvanced(!App.Theme.SimpleMode);

    private void ShowAdvancedTabs_Click(object sender, RoutedEventArgs args) => ShowAdvanced(ShowAdvancedTabs.IsChecked == true);

    private (SelectorBar Tabs, SelectorBarItem Tab)[] AdvancedTabs => [(CleanUpTabs, LeftoversTab), (CleanUpTabs, StartupTab), (HardwareTabs, TimerTab)];

    private void ShowAdvanced(bool show)
    {
        ShowAdvancedTabs.IsChecked = show;
        foreach (var (tabs, tab) in AdvancedTabs)
        {
            if (tabs.SelectedItem is null || !show && tabs.SelectedItem == tab) tabs.SelectedItem = tabs.Items[0];
            if (show == tabs.Items.Contains(tab)) continue;
            if (show) tabs.Items.Add(tab);
            else tabs.Items.Remove(tab);
        }
        ShowTabs();
    }

    private void OnTextScaleChanged(Windows.UI.ViewManagement.UISettings sender, object args) => DispatcherQueue.TryEnqueue(FitMenuToText);

    private void FitMenuToText() => Nav.OpenPaneLength = 224 * Math.Min(1.4, _uiSettings.TextScaleFactor);

    private bool ShowMenuButton(NavigationViewDisplayMode mode, bool open) => mode == NavigationViewDisplayMode.Minimal ? open : mode == NavigationViewDisplayMode.Compact || !open;

    private Visibility MenuBesideTitle(NavigationViewDisplayMode mode) => mode == NavigationViewDisplayMode.Minimal ? Visibility.Visible : Visibility.Collapsed;

    private Thickness PageMargin(NavigationViewDisplayMode mode) => new(mode == NavigationViewDisplayMode.Minimal ? 24 : 0, 0, 0, 0);

    private void MenuButton_Click(object sender, RoutedEventArgs args) => Nav.IsPaneOpen = true;

    private void Nav_LosingFocus(UIElement sender, LosingFocusEventArgs args)
    {
        if (args.OldFocusedElement is not FrameworkElement { Name: "TogglePaneButton", Visibility: Visibility.Collapsed }) return;
        DispatcherQueue.TryEnqueue(() => { if (Nav.DisplayMode == NavigationViewDisplayMode.Minimal) MenuButton.Focus(FocusState.Programmatic); });
    }

    private void ApplyEffects()
    {
        RadialOverlay.Visibility = App.Settings.IsReady && !App.Theme.ReducedEffects ? Visibility.Visible : Visibility.Collapsed;
    }

    public void SelectNav(string tag)
    {
        if (!PageMap.ContainsKey(tag)) return;
        _syncing = true;
        try
        {
            if (AdvancedTabs.Any(advanced => (string)advanced.Tab.Tag == tag && !advanced.Tabs.Items.Contains(advanced.Tab))) ShowAdvanced(true);
            var bar = new[] { CleanUpTabs, HardwareTabs }.FirstOrDefault(tabs => TabFor(tabs, tag) is not null);
            if (bar is not null) bar.SelectedItem = TabFor(bar, tag);
            Nav.SelectedItem = tag == "settings" ? Nav.SettingsItem : NavItem((string?)bar?.Tag ?? tag);
        }
        finally { _syncing = false; }
        Show(tag);
    }

    private static SelectorBarItem? TabFor(SelectorBar tabs, string tag) => tabs.Items.FirstOrDefault(tab => (string)tab.Tag == tag);

    private NavigationViewItem? NavItem(string tag) => Nav.MenuItems.Concat(Nav.FooterMenuItems).OfType<NavigationViewItem>().FirstOrDefault(item => (string)item.Tag == tag);

    private SelectorBar? OpenTabs => Nav.SelectedItem is NavigationViewItem { Tag: string tag } ? new[] { CleanUpTabs, HardwareTabs }.FirstOrDefault(tabs => (string)tabs.Tag == tag) : null;

    private void Show(string tag)
    {
        _currentTag = tag;
        if (ContentFrame.Content?.GetType() != PageMap[tag]) ContentFrame.Navigate(PageMap[tag]);
        if (ContentFrame.Content is UninstallCleanupPage page) page.ShowTab(tag == "leftovers" ? "leftovers" : "apps");
        ShowTabs();
    }

    private void ShowTabs()
    {
        var open = OpenTabs;
        TabsHeader.Visibility = open is null ? Visibility.Collapsed : Visibility.Visible;
        if (open is null) return;
        TabsTitle.Text = open == CleanUpTabs ? "Clean up" : "Hardware";
        foreach (var tabs in new[] { CleanUpTabs, HardwareTabs })
            tabs.Visibility = tabs == open && tabs.Items.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    public void OpenOwnershipReview(string path)
    {
        if (!Nav.IsLoaded) { _pendingTag = "windows"; _ownershipPath = path; return; }
        SelectNav("windows");
        if (ContentFrame.Content is WindowsTweaksPage page) _ = page.ShowOwnershipAsync(path, confirm: true);
    }

    public void OpenAppGroup(string group)
    {
        SelectNav("uninstall");
        if (ContentFrame.Content is UninstallCleanupPage page) page.ShowGroup(group);
    }
    public void FindTool(string query)
    {
        SelectNav("tools");
        if (ContentFrame.Content is ToolsDiagnosticsPage page) page.ViewModel.Search = query;
    }
    public void FindWindowsSetting(string query)
    {
        SelectNav("windows");
        if (ContentFrame.Content is WindowsTweaksPage page) page.ViewModel.FindSetting(query);
    }
    public async Task ShowFpsPresetAsync()
    {
        SelectNav("windows");
        if (ContentFrame.Content is not WindowsTweaksPage page) return;
        var waited = System.Diagnostics.Stopwatch.StartNew();
        while (ReferenceEquals(ContentFrame.Content, page) && (!page.IsLoaded || page.ViewModel.Busy))
        {
            if (!ReferenceEquals(App.MainWindow, this)) return;
            if (waited.Elapsed > TimeSpan.FromMinutes(2))
            {
                page.ViewModel.Status = "Couldn't open the preset's changes";
                page.ViewModel.Detail = "Windows settings are still loading. Open the changes again from Home.";
                return;
            }
            await Task.Delay(50);
        }
        if (ReferenceEquals(ContentFrame.Content, page)) await page.ViewModel.ShowFpsPresetCommand.ExecuteAsync(null);
    }
    public void ShowProcesses()
    {
        SelectNav("profiles");
        if (ContentFrame.Content is PerformanceProfilesPage page) page.ShowProcesses();
    }

    private void ApplyNavFocusBrushes()
    {
        if (!(Application.Current.Resources.TryGetValue("RooIndustriesFocusVisualBrush", out var value) && value is Brush primary))
        {
            return;
        }

        var secondary = new SolidColorBrush(Microsoft.UI.Colors.Transparent);

        foreach (var item in Nav.MenuItems.Concat(Nav.FooterMenuItems))
        {
            if (item is NavigationViewItem navItem)
            {
                navItem.FocusVisualPrimaryBrush = primary;
                navItem.FocusVisualSecondaryBrush = secondary;
            }
        }

        if (Nav.SettingsItem is NavigationViewItem settingsItem)
        {
            settingsItem.FocusVisualPrimaryBrush = primary;
            settingsItem.FocusVisualSecondaryBrush = secondary;
        }
    }

    private void OnNavLoaded(object sender, RoutedEventArgs e)
    {
        ApplyNavFocusBrushes();
        ShowNavIcons();

        SelectNav(_pendingTag);
        if (_ownershipPath is not null && ContentFrame.Content is WindowsTweaksPage ownershipPage) _ = ownershipPage.ShowOwnershipAsync(_ownershipPath);
    }

    private void ShowNavIcons()
    {
        foreach (var item in Nav.MenuItems.Concat(Nav.FooterMenuItems).Append(Nav.SettingsItem).OfType<NavigationViewItem>())
        {
            var name = ReferenceEquals(item, Nav.SettingsItem) ? "settings" : NavIcons[(string)item.Tag];
            if (item.Icon is not ImageIcon icon)
            {
                item.Icon = icon = new ImageIcon();
                item.PointerEntered += (_, _) => PointAt(item, true);
                item.PointerMoved += (_, _) => PointAt(item, true);
                item.PointerExited += (_, _) => PointAt(item, false);
                item.PointerCanceled += (_, _) => PointAt(item, false);
                item.PointerCaptureLost += (_, _) => PointAt(item, false);
            }
            icon.Source = ThemeIcons.ForRow(name, ReferenceEquals(item, Nav.SelectedItem), ReferenceEquals(item, _pointedItem));
        }
    }

    private void PointAt(NavigationViewItem item, bool over)
    {
        if (over == ReferenceEquals(item, _pointedItem)) return;
        _pointedItem = over ? item : null;
        ShowNavIcons();
    }

    private void Nav_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        ShowNavIcons();
        if (_syncing) return;
        if (args.IsSettingsSelected) Show("settings");
        else if (OpenTabs is { } tabs) Show((string)tabs.SelectedItem.Tag);
        else if (args.SelectedItem is NavigationViewItem { Tag: string tag }) Show(tag);
    }

    private void Tabs_SelectionChanged(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        if (!_syncing && sender == OpenTabs && sender.SelectedItem is { Tag: string tag }) Show(tag);
    }

    private void OnNavigated(object sender, Microsoft.UI.Xaml.Navigation.NavigationEventArgs args)
    {
        MemoryRelief.PageShown();
        if (args.Content is not Page page) return;
        if (page.NavigationCacheMode != Microsoft.UI.Xaml.Navigation.NavigationCacheMode.Disabled) _pages.Add(page);
        if (!_stalePages.Remove(page)) return;
        if (page.IsLoaded)
        {
            Retheme(page);
            return;
        }

        void Shown(object loaded, RoutedEventArgs e)
        {
            page.Loaded -= Shown;
            Retheme(page);
        }
        page.Loaded += Shown;
    }

    private void OnSystemThemeChanged(Microsoft.UI.System.ThemeSettings sender, object args) => App.Theme.RefreshContrast();

    private void OnThemeChanged()
    {
        ConfigureTitleBar();
        _stalePages.UnionWith(_pages);
        if (ContentFrame.Content is Page current) _stalePages.Remove(current);
        DispatcherQueue.TryEnqueue(() => Retheme(RootGrid));
    }

    private static void Retheme(FrameworkElement element)
    {
        var theme = element.RequestedTheme;
        element.RequestedTheme = theme == ElementTheme.Light ? ElementTheme.Dark : ElementTheme.Light;
        element.RequestedTheme = theme;
    }
}
