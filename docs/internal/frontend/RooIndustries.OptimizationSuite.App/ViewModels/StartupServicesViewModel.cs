using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Linq;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class StartupServicesViewModel : PageViewModelBase
{
    [ObservableProperty] private string _loadSummary = "Checking background apps...";

    public ObservableCollection<BackgroundRow> BackgroundRows { get; } = new();

    protected override async Task LoadCoreAsync()
    {
        var read = await App.Live.GetProcessClassificationResultAsync(fresh: Fresh, allowStale: !Fresh);
        if (read.Stale) RevalidateAfterLoad();
        var classification = read.Value;
        if (classification?.Processes is null) throw new InvalidOperationException(read.Error ?? "Couldn't list background apps. Select Try again.");
        var processes = classification.Processes;

        var background = processes
            .Where(p => p.Category is "backgroundApp" or "launcher" or "vendorUtility" or "browserWebView")
            .Where(p => !Naming.IsNonActionable(p.Name)
                        && !LocalDisplayFilter.Default.IsHidden(Naming.FriendlyName(p.Name), p.Name, null))
            .ToList();

        LoadSummary = background.Count == 0
            ? "No background apps running."
            : "";

        BackgroundRows.SyncWith(background.OrderByDescending(p => p.WorkingSetBytes).Take(8).Select(p => new BackgroundRow(
            string.IsNullOrWhiteSpace(p.DisplayName) ? Naming.FriendlyName(p.Name) : p.DisplayName!,
            Naming.CategoryLabel(p.Category),
            Format.Bytes(p.WorkingSetBytes),
            p.Protected ? "Excluded" : "Normal")));

        IsEmpty = false;
    }

}

public sealed record BackgroundRow(string Name, string Role, string Ram, string StateText)
{
    public override string ToString() => Name;
}
