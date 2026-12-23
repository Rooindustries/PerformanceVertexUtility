using System;
using System.Collections.Generic;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace RooIndustries.OptimizationSuite.Services;

public static class ThemeIcons
{
    private static readonly Dictionary<string, SvgImageSource> Shown = new();

    static ThemeIcons() => App.Theme.ThemeChanged += () =>
    {
        foreach (var (name, icon) in Shown) icon.UriSource = Address(name);
    };

    public static ImageSource Accent(string name)
    {
        if (!Shown.TryGetValue(name, out var icon)) Shown[name] = icon = new SvgImageSource(Address(name));
        return icon;
    }

    public static ImageSource Idle(string name) => new SvgImageSource(new Uri("ms-appx:///Assets/Icons/Idle/" + name + ".svg"));

    public static ImageSource For(string name, bool selected) => selected ? Accent(name) : Idle(name);

    private static Uri Address(string name)
        => new("ms-appx:///Assets/Icons/" + (App.Theme.CurrentThemeId == ThemeService.RooIndustriesBlue.Id ? "Blue/" : "") + name + ".svg");
}
