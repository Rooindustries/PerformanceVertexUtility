using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace RooIndustries.OptimizationSuite.Services;

public static class ThemeIcons
{
    private static readonly Dictionary<string, SvgImageSource> Shown = new();
    private static readonly Dictionary<string, SvgImageSource> Grey = new();
    private static readonly Dictionary<(string Name, bool Selected), SvgImageSource> Contrast = new();
    private static readonly bool HighContrast = new AccessibilitySettings().HighContrast;

    static ThemeIcons() => App.Theme.ThemeChanged += () =>
    {
        foreach (var (name, icon) in Shown) icon.UriSource = Address(name);
    };

    public static ImageSource Accent(string name)
    {
        if (HighContrast) return SystemColored(name, selected: false);
        if (!Shown.TryGetValue(name, out var icon)) Shown[name] = icon = new SvgImageSource(Address(name));
        return icon;
    }

    public static ImageSource Idle(string name)
    {
        if (!Grey.TryGetValue(name, out var icon)) Grey[name] = icon = new SvgImageSource(new Uri("ms-appx:///Assets/Icons/Idle/" + name + ".svg"));
        return icon;
    }

    public static ImageSource For(string name, bool selected)
        => HighContrast ? SystemColored(name, selected) : selected ? Accent(name) : Idle(name);

    private static ImageSource SystemColored(string name, bool selected)
    {
        if (!Contrast.TryGetValue((name, selected), out var icon))
        {
            Contrast[(name, selected)] = icon = new SvgImageSource();
            _ = DrawAsync(icon, name, (Color)Application.Current.Resources[selected ? "SystemColorHighlightTextColor" : "SystemColorWindowTextColor"]);
        }
        return icon;
    }

    private static async Task DrawAsync(SvgImageSource icon, string name, Color color)
    {
        var fill = $"fill=\"#{color.R:X2}{color.G:X2}{color.B:X2}\"";
        var svg = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", "Idle", name + ".svg"))
            .Replace("fill=\"#8E8E88\"", fill + " fill-opacity=\"0.65\"").Replace("fill=\"#E4E4DE\"", fill);
        await icon.SetSourceAsync(new MemoryStream(Encoding.UTF8.GetBytes(svg)).AsRandomAccessStream());
    }

    private static Uri Address(string name)
        => new("ms-appx:///Assets/Icons/" + (App.Theme.CurrentThemeId == ThemeService.RooIndustriesBlue.Id ? "Blue/" : "") + name + ".svg");
}
