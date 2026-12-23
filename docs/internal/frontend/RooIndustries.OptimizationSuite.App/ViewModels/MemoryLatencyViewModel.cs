using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Linq;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class MemoryLatencyViewModel : PageViewModelBase
{
    [ObservableProperty] private string _memoryHeadline = "Checking your RAM";
    [ObservableProperty] private string _memoryDetail = string.Empty;
    [ObservableProperty] private double _memoryUsedPercent;
    [ObservableProperty] private bool _hasMemory;
    [ObservableProperty] private string _pressureState = "neutral";

    public ObservableCollection<BackgroundRow> TopMemoryRows { get; } = new();
    public ObservableCollection<StatusLine> SensorRows { get; } = new();
    public ObservableCollection<DiagnosticRow> DiagnosticRows { get; } = new();

    [ObservableProperty]
    private string _topMemoryNote = "";

    private const string ReadFailed = "Select Try again. If it keeps failing, send a report in Report a bug.";
    private const string TopUnavailable = "Couldn't see which apps use the most RAM right now.";

    protected override async Task LoadCoreAsync()
    {
        var inventoryRead = App.Live.GetProcessInventoryResultAsync();
        var classificationRead = App.Live.GetProcessClassificationResultAsync(fresh: Fresh, allowStale: !Fresh);
        var hardwareRead = App.Live.GetDriverHardwareAsync();
        var inventoryResult = await inventoryRead;
        var inventory = inventoryResult.Value;
        var classificationResult = await classificationRead;
        var classification = classificationResult.Value;
        if (inventory is null && classification is null)
        {
            AppLog.Write(nameof(MemoryLatencyViewModel), "Memory read failed: " + (inventoryResult.Error ?? "no inventory") + " | " + (classificationResult.Error ?? "no classification"));
            throw new InvalidOperationException(AppLog.Refusal(inventoryResult.Error) ?? AppLog.Refusal(classificationResult.Error) ?? (inventoryResult.Error == AppLog.MissingFiles || classificationResult.Error == AppLog.MissingFiles ? AppLog.MissingFiles : ReadFailed));
        }
        if (classificationResult.Stale) RevalidateAfterLoad();
        if (classification is null) AppLog.Write(nameof(MemoryLatencyViewModel), "App memory list failed: " + (classificationResult.Error ?? "no classification"));
        TopMemoryNote = classification is null ? AppLog.Refusal(classificationResult.Error) ?? TopUnavailable : "";
        var hardware = await hardwareRead;
        TelemetrySnapshot? telemetry = null;

        BuildMemory(inventory?.Summary, hardware?.Memory?.TotalPhysicalBytes);
        BuildTopUsers(classification?.Processes);
        BuildSensors(telemetry?.Providers);
        BuildDiagnostics();
        IsEmpty = false;
    }

    private void BuildMemory(ProcessInventorySummary? summary, long? totalBytes)
    {
        var percent = MemoryUsage.UsedPercent(totalBytes, summary?.AvailableMemoryBytes);
        HasMemory = percent is not null;
        if (percent is null)
        {
            MemoryHeadline = "Couldn't check your RAM use";
            MemoryDetail = "Windows didn't report free RAM. Select Try again in a moment.";
            MemoryUsedPercent = 0;
            PressureState = "neutral";
            return;
        }

        MemoryUsedPercent = percent.Value;
        PressureState = percent >= 85 ? "high" : percent >= 65 ? "medium" : "safe";
        MemoryHeadline = percent + "% of your RAM in use";
        MemoryDetail = Format.Bytes(summary!.AvailableMemoryBytes!.Value) + " free of " + Format.Bytes(totalBytes!.Value) + " · "
            + summary.ProcessCount + " apps running · "
            + summary.BackgroundProcessCount + " in the background";
    }

    private void BuildTopUsers(List<ProcessItem>? processes)
    {
        TopMemoryRows.Clear();
        foreach (var p in (processes ?? new List<ProcessItem>())
            .Where(p => !Naming.IsNonActionable(p.Name)
                        && !LocalDisplayFilter.Default.IsHidden(Naming.FriendlyName(p.Name), p.Name, null))
            .OrderByDescending(p => p.WorkingSetBytes)
            .Take(6))
        {
            TopMemoryRows.Add(new BackgroundRow(
                Naming.KnownName(p.Name) ?? p.FileDescription ?? (string.IsNullOrWhiteSpace(p.DisplayName) ? Naming.FriendlyName(p.Name) : p.DisplayName!),
                Naming.CategoryLabel(p.Category),
                Format.Bytes(p.WorkingSetBytes),
                p.Protected ? "Never limited" : "",
                p.Protected ? "low" : "neutral"));
        }
    }

    private void BuildSensors(IReadOnlyList<ProviderStatus>? providers)
    {
        SensorRows.Clear();
        foreach (var provider in providers ?? Array.Empty<ProviderStatus>())
        {
            SensorRows.Add(new StatusLine(provider.DisplayName, provider.DisplayState,
                provider.DisplayState == "Connected" ? "safe" : "neutral"));
        }
    }

    private void BuildDiagnostics()
    {
        DiagnosticRows.Clear();
        DiagnosticRows.Add(new("LatencyMon", "Find drivers that cause stutter and crackling audio.", "Open in Tools", "neutral"));
        DiagnosticRows.Add(new("HWiNFO", "See temperatures, clock speeds and fan speeds.", "Open in Tools", "neutral"));
        DiagnosticRows.Add(new("UnparkCPU", "See which CPU cores Windows puts to sleep, and wake them up.", "Open in Tools", "neutral"));
    }

}

public sealed record DiagnosticRow(string Title, string Detail, string StateText, string State)
{
    public override string ToString() => Title;
    public string ToolsButtonName => StateText + " for " + Title;
}
