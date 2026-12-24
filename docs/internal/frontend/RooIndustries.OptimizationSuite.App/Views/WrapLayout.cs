using System;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace RooIndustries.OptimizationSuite.Views;

public sealed class WrapLayout : NonVirtualizingLayout
{
    public WrapLayout() => SetIndexBasedLayoutOrientation(IndexBasedLayoutOrientation.LeftToRight);

    protected override Size MeasureOverride(NonVirtualizingLayoutContext context, Size availableSize)
    {
        foreach (var child in context.Children) child.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        return Place(context, availableSize.Width, false);
    }

    protected override Size ArrangeOverride(NonVirtualizingLayoutContext context, Size finalSize)
    {
        Place(context, finalSize.Width, true);
        return finalSize;
    }

    private static Size Place(NonVirtualizingLayoutContext context, double width, bool arrange)
    {
        double x = 0, y = 0, line = 0, widest = 0;
        foreach (var child in context.Children)
        {
            var size = child.DesiredSize;
            if (x > 0 && x + size.Width > width + 0.5) { y += line; x = line = 0; }
            if (arrange) child.Arrange(new Rect(x, y, size.Width, size.Height));
            x += size.Width;
            line = Math.Max(line, size.Height);
            widest = Math.Max(widest, x);
        }
        return new Size(widest, y + line);
    }
}
