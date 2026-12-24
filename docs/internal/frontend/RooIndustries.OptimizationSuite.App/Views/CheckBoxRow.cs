using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace RooIndustries.OptimizationSuite.Views;

public static class CheckBoxRow
{
    public static readonly DependencyProperty CenteredProperty = DependencyProperty.RegisterAttached("Centered", typeof(bool), typeof(CheckBoxRow), new PropertyMetadata(false, OnCenteredChanged));

    public static bool GetCentered(DependencyObject box) => (bool)box.GetValue(CenteredProperty);
    public static void SetCentered(DependencyObject box, bool value) => box.SetValue(CenteredProperty, value);

    private static void OnCenteredChanged(DependencyObject box, DependencyPropertyChangedEventArgs args) => ((CheckBox)box).Loaded += Center;

    private static void Center(object sender, RoutedEventArgs args)
    {
        var box = (CheckBox)sender;
        box.ApplyTemplate();
        if (VisualTreeHelper.GetChildrenCount(box) == 0 || VisualTreeHelper.GetChild(box, 0) is not Grid root) return;
        foreach (var child in root.Children)
            if (child is Grid mark) mark.VerticalAlignment = VerticalAlignment.Center;
    }
}
