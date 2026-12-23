using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.UI;

namespace RooIndustries.OptimizationSuite.Services;

public static class ThemeIcons
{
    private enum Role { Accent, Selected, Idle }

    private static readonly Dictionary<(string Name, Role Role), SvgImageSource> Issued = new();

    static ThemeIcons() => App.Theme.ThemeChanged += () =>
    {
        foreach (var ((name, role), icon) in Issued) Draw(icon, name, role);
    };

    public static ImageSource Accent(string name) => Issue(name, Role.Accent);

    public static ImageSource For(string name, bool selected) => Issue(name, selected ? Role.Selected : Role.Idle);

    public static ImageSource ForRow(string name, bool selected, bool pointerOver) => For(name, selected || pointerOver && App.Theme.HighContrast);

    private static ImageSource Issue(string name, Role role)
    {
        if (!Issued.TryGetValue((name, role), out var icon)) Draw(Issued[(name, role)] = icon = new SvgImageSource(), name, role);
        return icon;
    }

    private static void Draw(SvgImageSource icon, string name, Role role)
    {
        icon.UriSource = null;
        if (App.Theme.HighContrast) _ = DrawAsync(icon, name, (Color)Application.Current.Resources[role switch { Role.Selected => "SystemColorHighlightTextColor", Role.Idle => "SystemColorButtonTextColor", _ => "SystemColorWindowTextColor" }]);
        else icon.UriSource = new Uri("ms-appx:///Assets/Icons/" + (role == Role.Idle ? "Idle/" : App.Theme.CurrentThemeId == ThemeService.RooIndustriesBlue.Id ? "Blue/" : "") + name + ".svg");
    }

    private static async Task DrawAsync(SvgImageSource icon, string name, Color color)
    {
        var fill = $"fill=\"#{color.R:X2}{color.G:X2}{color.B:X2}\"";
        var svg = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", "Idle", name + ".svg"))
            .Replace("fill=\"#8E8E88\"", fill + " fill-opacity=\"0.65\"").Replace("fill=\"#E4E4DE\"", fill);
        await icon.SetSourceAsync(new MemoryStream(Encoding.UTF8.GetBytes(svg)).AsRandomAccessStream());
    }
}
