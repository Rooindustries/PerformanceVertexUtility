using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI.ViewManagement;

namespace RooIndustries.OptimizationSuite.Services;

public sealed record ThemeOption(string Id, string Name, string ResourceUri);

public sealed class ThemeService
{
    private const string ThemeKey = "themeId";
    private const string EffectsKey = "reducedEffects";
    private const string SimpleModeKey = "simpleMode";
    private const string ProbeBrushKey = "RooIndustriesCanvasBrush";

    public static readonly ThemeOption RooIndustriesBlue = new("roo-industries-blue", "Blue", "ms-appx:///Resources/Theme.RooIndustriesBlue.xaml");
    public static readonly ThemeOption BlackoutGold = new("black-gold", "Blackout Gold", "ms-appx:///Resources/Theme.BlackoutGold.xaml");

    private readonly SettingsStore _settings;

    public IReadOnlyList<ThemeOption> Options { get; } = new[] { RooIndustriesBlue, BlackoutGold };
    public bool HighContrast { get; private set; }
    public string CurrentThemeId { get; private set; } = BlackoutGold.Id;
    public bool ReducedEffects { get; private set; }

    public event Action? ThemeChanged;
    public event Action? EffectsChanged;
    public event Action? SimpleModeChanged;
    public bool SimpleMode { get; private set; }

    public ThemeService(SettingsStore settings)
    {
        _settings = settings;
        SimpleMode = settings.IsReady;
    }

    public void ApplyPersistedTheme()
    {
        var stored = _settings.Get(ThemeKey);
        if (stored == RooIndustries.Optimizer.BrandCompatibility.LegacyTheme) stored = RooIndustriesBlue.Id;
        var option = Options.FirstOrDefault(o => o.Id == stored) ?? BlackoutGold;
        CurrentThemeId = option.Id;
        ReducedEffects = _settings.Get(EffectsKey) == "1";
        SimpleMode = _settings.Get(SimpleModeKey) != "0";
        HighContrast = new AccessibilitySettings().HighContrast;
        var live = LiveTheme();
        if (option.Id != BlackoutGold.Id || HighContrast)
        {
            Repaint(live, option);
        }
#if ROO_INDUSTRIES_TEST_HOOKS
        RecordThemeKeys("start");
#endif
        ThemeChanged?.Invoke();
        EffectsChanged?.Invoke();
        SimpleModeChanged?.Invoke();
    }

    public void RefreshContrast()
    {
        var before = HighContrast;
        HighContrast = new AccessibilitySettings().HighContrast;
        if (!before && !HighContrast) return;
        Repaint(LiveTheme(), Options.First(o => o.Id == CurrentThemeId));
        ThemeChanged?.Invoke();
    }

    public string? SetSimpleMode(bool simple)
    {
        if (simple == SimpleMode)
        {
            return null;
        }

        if (_settings.Set(SimpleModeKey, simple ? "1" : "0") is { } error) return error;
        SimpleMode = simple;
        SimpleModeChanged?.Invoke();
        return null;
    }

    public string? SetReducedEffects(bool reduced)
    {
        if (reduced == ReducedEffects)
        {
            return null;
        }

        if (_settings.Set(EffectsKey, reduced ? "1" : "0") is { } error) return error;
        ReducedEffects = reduced;
        EffectsChanged?.Invoke();
        return null;
    }

    public string? SetTheme(string themeId)
    {
        if (themeId == CurrentThemeId)
        {
            return null;
        }

        var option = Options.FirstOrDefault(o => o.Id == themeId);
        if (option is null)
        {
            return null;
        }

        if (_settings.Set(ThemeKey, option.Id) is { } error) return error;
        Repaint(LiveTheme(), option);
        CurrentThemeId = option.Id;
#if ROO_INDUSTRIES_TEST_HOOKS
        RecordThemeKeys("switch");
#endif
        ThemeChanged?.Invoke();
        return null;
    }

    private static ResourceDictionary LiveTheme()
    {
        var merged = Application.Current.Resources.MergedDictionaries;
        var index = Enumerable.Range(0, merged.Count).First(i => merged[i].ContainsKey(ProbeBrushKey));
        var loaded = merged[index];
        if (loaded.Source is null)
        {
            return loaded;
        }

        var live = new ResourceDictionary();
        foreach (var (key, value) in loaded.ToArray())
        {
            loaded.Remove(key);
            live[key] = value;
        }

        merged[index] = live;
        return live;
    }

#if ROO_INDUSTRIES_TEST_HOOKS
    private void RecordThemeKeys(string when)
    {
        if (Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_THEME_KEYS") is not { Length: > 0 } path) return;
        var keys = LiveTheme().Select(entry => entry.Key + "=" + entry.Value).Order(StringComparer.Ordinal);
        System.IO.File.AppendAllText(path, when + "\t" + CurrentThemeId + "\t" + string.Join(",", keys) + Environment.NewLine);
    }
#endif

    private void Repaint(ResourceDictionary live, ThemeOption option)
    {
        var next = new ResourceDictionary { Source = new Uri(option.ResourceUri) };
        var liveKeys = live.Keys.ToHashSet();
        var nextKeys = next.Keys.ToHashSet();
        foreach (var key in liveKeys.Where(key => !nextKeys.Contains(key)))
        {
            live.Remove(key);
        }

        foreach (var (key, value) in next.ToArray())
        {
            if (liveKeys.Contains(key) && Copy(value, live[key]))
            {
                continue;
            }

            next.Remove(key);
            live[key] = value;
        }

        if (!HighContrast) return;
        foreach (var (key, value) in new ResourceDictionary { Source = new Uri("ms-appx:///Resources/Theme.HighContrast.xaml") }.ToArray())
        {
            Copy(value, live[key]);
        }
    }

    private static bool Copy(object source, object target)
    {
        switch (source, target)
        {
            case (SolidColorBrush from, SolidColorBrush to):
                to.Color = from.Color;
                to.Opacity = from.Opacity;
                return true;
            case (SolidColorBrush from, GradientBrush to):
                to.Opacity = from.Opacity;
                foreach (var stop in to.GradientStops) stop.Color = from.Color;
                return true;
            case (SolidColorBrush from, RadialGradientBrush to):
                to.Opacity = from.Opacity;
                foreach (var stop in to.GradientStops) stop.Color = from.Color;
                return true;
            case (LinearGradientBrush from, LinearGradientBrush to):
                to.StartPoint = from.StartPoint;
                to.EndPoint = from.EndPoint;
                to.Opacity = from.Opacity;
                CopyStops(from.GradientStops, to.GradientStops);
                return true;
            case (RadialGradientBrush from, RadialGradientBrush to):
                to.Center = from.Center;
                to.GradientOrigin = from.GradientOrigin;
                to.RadiusX = from.RadiusX;
                to.RadiusY = from.RadiusY;
                to.Opacity = from.Opacity;
                CopyStops(from.GradientStops, to.GradientStops);
                return true;
            default:
                return false;
        }
    }

    private static void CopyStops(IList<GradientStop> from, IList<GradientStop> to)
    {
        to.Clear();
        foreach (var stop in from)
        {
            to.Add(new GradientStop { Color = stop.Color, Offset = stop.Offset });
        }
    }
}
