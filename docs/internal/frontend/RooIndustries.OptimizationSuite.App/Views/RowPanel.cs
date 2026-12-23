using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;
using Windows.UI.ViewManagement;

namespace RooIndustries.OptimizationSuite.Views;

public sealed class RowPanel : Panel
{
    private const double Gap = 16;
    private static readonly UISettings Text = new();

    public double StateWidth { get; set; } = 260;
    public double ActionWidth { get; set; } = 148;
    public double WideAt { get; set; } = 680;

    protected override Size MeasureOverride(Size availableSize) => Layout(availableSize.Width, null);
    protected override Size ArrangeOverride(Size finalSize) => Layout(finalSize.Width, finalSize.Height);

    private Size Layout(double width, double? arranged)
    {
        var scale = Text.TextScaleFactor;
        var action = Math.Min(ActionWidth * scale, width / 2);
        var left = Math.Max(0, width - action - Gap);
        var wide = width >= WideAt * scale;
        var state = wide ? StateWidth * scale : left;
        var title = wide ? Math.Max(0, left - state - Gap) : left;
        var widths = new[] { title, state, action };
        if (arranged is null)
            for (var index = 0; index < Children.Count; index++) Children[index].Measure(new Size(widths[index], double.PositiveInfinity));
        double Tall(int index) => index < Children.Count ? Children[index].DesiredSize.Height : 0;
        var text = wide ? Math.Max(Tall(0), Tall(1)) : Tall(0) + Tall(1);
        var height = arranged ?? Math.Max(text, Tall(2));
        if (arranged is not null)
        {
            var top = (height - text) / 2;
            Children[0].Arrange(new Rect(0, wide ? (height - Tall(0)) / 2 : top, title, Tall(0)));
            if (Children.Count > 1) Children[1].Arrange(new Rect(wide ? title + Gap : 0, wide ? (height - Tall(1)) / 2 : top + Tall(0), state, Tall(1)));
            if (Children.Count > 2) Children[2].Arrange(new Rect(width - action, (height - Tall(2)) / 2, action, Tall(2)));
        }
        return new Size(width, height);
    }
}
