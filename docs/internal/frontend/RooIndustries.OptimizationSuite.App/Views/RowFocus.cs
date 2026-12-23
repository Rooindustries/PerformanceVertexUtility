using System;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace RooIndustries.OptimizationSuite.Views;

internal static class RowFocus
{
    public static async Task RunAsync(ItemsControl? rows, object? item, TextBlock status, Func<Task> run)
    {
        var index = rows?.Items.IndexOf(item) ?? -1;
        var moved = false;
        void Losing(UIElement sender, LosingFocusEventArgs args) => moved |= args.InputDevice != FocusInputDeviceKind.None;
        var work = run();
        status.Focus(FocusState.Programmatic);
        status.LosingFocus += Losing;
        try { await work; }
        finally { status.LosingFocus -= Losing; }
        if (moved || !status.IsLoaded) return;
        rows?.UpdateLayout();
        for (; index >= 0 && index < rows!.Items.Count; index++)
            if (rows.ContainerFromIndex(index) is { } row && FocusManager.FindFirstFocusableElement(row) is UIElement button && button.Focus(FocusState.Programmatic)) return;
        status.Focus(FocusState.Programmatic);
    }
}
