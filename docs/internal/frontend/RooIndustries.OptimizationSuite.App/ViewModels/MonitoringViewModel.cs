using System;
using System.IO;
using System.Linq;
using System.Collections.ObjectModel;
using System.Globalization;
using System.Text.Json;
using System.Threading.Tasks;
using CommunityToolkit.Mvvm.Input;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class MonitoringViewModel : PageViewModelBase
{
    [ObservableProperty] private string _subtitle = "Timer settings, shader cache review, and performance readings.";
    [ObservableProperty] private string _stutterActionTitle = "Timer and shader cache";
    [ObservableProperty] private string _stutterActionDetail = "Review the settings before running a temporary timer change or checking the shader cache.";
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CanRunStutterAction))]
    [NotifyPropertyChangedFor(nameof(CanRunTimerSession))]
    [NotifyPropertyChangedFor(nameof(CanPrepareShaderCache))]
    [NotifyPropertyChangedFor(nameof(CanRestoreShaderCache))]
    private bool _stutterBusy;
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(StutterGateSummary))]
    [NotifyPropertyChangedFor(nameof(CanRunTimerSession))]
    private bool _latencySessionApproved;
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(StutterGateSummary))]
    [NotifyPropertyChangedFor(nameof(CanPrepareShaderCache))]
    private bool _shaderCacheApproved;
    [ObservableProperty] private string _shaderRestoreHint = "Undo unlocks after a shader cache backup is saved.";
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CanRestoreShaderCache))]
    private bool _shaderRestoreAvailable;

    private string? _lastShaderRollbackPath;

    public ObservableCollection<MetricTile> LiveTiles { get; } = new();
    public ObservableCollection<MetricTile> PendingTiles { get; } = new();
    public ObservableCollection<StatusLine> Sensors { get; } = new();
    public bool CanRunStutterAction => !StutterBusy;
    public bool CanRunTimerSession => !StutterBusy && LatencySessionApproved;
    public bool CanPrepareShaderCache => !StutterBusy && ShaderCacheApproved;
    public bool CanRestoreShaderCache => !StutterBusy && ShaderRestoreAvailable;
    public string StutterGateSummary => LatencySessionApproved && ShaderCacheApproved
            ? "Ready: timer test and cache review are allowed."
            : "Check the box for the action you want to allow.";

    protected override async Task LoadCoreAsync()
    {
        var inventoryRead = App.Live.GetProcessInventoryResultAsync();
        var hardwareRead = App.Live.GetDriverHardwareAsync();
        var inventoryResult = await inventoryRead;
        var hardware = await hardwareRead;
        var summary = inventoryResult.Value?.Summary;
        if (summary is null)
        {
            ErrorMessage = AppLog.Refusal(inventoryResult.Error) ?? "Couldn't check your PC. Close and reopen the app to try again.";
            return;
        }

        var total = hardware?.Memory?.TotalPhysicalBytes ?? 0;
        var percent = MemoryUsage.UsedPercent(total, summary.AvailableMemoryBytes);
        var used = percent is not null ? Format.Bytes(total - summary.AvailableMemoryBytes!.Value) : "Unavailable";
        var usedPct = percent is not null ? percent + "% of physical memory" : "couldn't read total RAM";
        var gpu = hardware?.Gpus?.Count > 0 ? hardware.Gpus[0].Name : "graphics";

        LiveTiles.Clear();
        LiveTiles.Add(new MetricTile("Running apps", summary.ProcessCount.ToString(CultureInfo.InvariantCulture),
            summary.BackgroundProcessCount + " background"));
        LiveTiles.Add(new MetricTile("Available memory", summary.AvailableMemoryBytes is >= 0 ? Format.Bytes(summary.AvailableMemoryBytes.Value) : "Unavailable", "available now"));
        LiveTiles.Add(new MetricTile("Memory in use", used, usedPct));
        LiveTiles.Add(new MetricTile("Reserved memory", Format.Bytes(summary.CommitUsedBytes), "reserved by Windows"));

        PendingTiles.Clear();
        PendingTiles.Add(new MetricTile("Average FPS", "Unavailable", "frame capture not connected"));
        PendingTiles.Add(new MetricTile("1% Low", "Unavailable", "frame capture not connected"));
        PendingTiles.Add(new MetricTile("Frame time", "Unavailable", "frame capture not connected"));
        PendingTiles.Add(new MetricTile("GPU usage", "Unavailable", CleanDevice(gpu)));

        Sensors.Clear();
        Sensors.Add(new StatusLine("Windows counters", "Connected", "safe"));
        Sensors.Add(new StatusLine("Frame capture (PresentMon)", "Not connected", "neutral"));
        Sensors.Add(new StatusLine("HWiNFO64 sensors", "Not connected", "neutral"));
    }

    [RelayCommand]
    private async Task CheckStutterPlanAsync()
    {
        if (!CanRunStutterAction)
        {
            return;
        }

        StutterBusy = true;
        StutterActionTitle = "Reviewing timer and cache";
        StutterActionDetail = "Checking what can be tested. Nothing is changing yet.";
        try
        {
            var response = await App.Live.PreviewStutterOptimizationResultAsync();
            if (response.Value is null || response.Error is not null)
            {
                StutterActionTitle = "Couldn't review settings";
                StutterActionDetail = response.Error ?? "Didn't get a result. Try again.";
                return;
            }
            StutterActionTitle = "Review ready";
            StutterActionDetail = SummarizeStutterAction(response.Value, "Review finished. Nothing changed.");
        }
        finally
        {
            StutterBusy = false;
        }
    }

    [RelayCommand]
    private async Task RunTimerSessionAsync()
    {
        if (!CanRunTimerSession)
        {
            return;
        }

        StutterBusy = true;
        StutterActionTitle = "Running timer test";
        StutterActionDetail = LatencySessionApproved
            ? "Testing a faster Windows timer. It returns to normal when the test ends."
            : "Check "Allow temporary timer test" first.";
        try
        {
            var response = await App.Live.CheckTimerResolutionResultAsync(LatencySessionApproved);
            if (response.Value is null || response.Error is not null)
            {
                StutterActionTitle = "Timer test didn't finish";
                StutterActionDetail = response.Error ?? "Didn't get a result. Try again.";
                return;
            }
            StutterActionTitle = "Timer test finished";
            StutterActionDetail = SummarizeStutterAction(response.Value, "Timer test finished and Windows returned to normal.");
        }
        finally
        {
            StutterBusy = false;
        }
    }

    [RelayCommand]
    private async Task PrepareShaderCacheAsync()
    {
        if (!CanPrepareShaderCache)
        {
            return;
        }

        StutterBusy = true;
        StutterActionTitle = "Reviewing shader cache";
        StutterActionDetail = ShaderCacheApproved
            ? "Checking shader cache folders and backup space."
            : "Check "Allow shader cache review" first.";
        try
        {
            var response = await App.Live.CheckShaderCacheCleanupResultAsync(ShaderCacheApproved);
            var recovery = ShaderRecovery(response.Value);
            if (recovery is not null) _lastShaderRollbackPath = recovery;
            ShaderRestoreAvailable = ValidShaderBackup(_lastShaderRollbackPath);
            if (response.Value is null || response.Error is not null)
            {
                StutterActionTitle = "Couldn't review shader cache";
                StutterActionDetail = response.Error ?? "Didn't get a result. Try again.";
                return;
            }

            ShaderRestoreHint = ShaderRestoreAvailable ? "Undo is ready." : "Nothing to undo.";
            StutterActionTitle = "Shader cache reviewed";
            StutterActionDetail = SummarizeStutterAction(response.Value, "Shader cache checked. Nothing was deleted.");
        }
        finally
        {
            StutterBusy = false;
        }
    }

    [RelayCommand]
    private async Task RestoreShaderCacheAsync()
    {
        if (!CanRestoreShaderCache)
        {
            return;
        }

        if (!ValidShaderBackup(_lastShaderRollbackPath))
        {
            StutterActionTitle = "Nothing to undo";
            StutterActionDetail = "Undo unlocks after a shader cache cleanup saves a backup.";
            ShaderRestoreAvailable = false;
            ShaderRestoreHint = "Nothing to undo.";
            return;
        }

        StutterBusy = true;
        StutterActionTitle = "Undoing shader cache cleanup";
        StutterActionDetail = "Putting your shader cache files back from backup.";
        try
        {
            var response = await App.Live.RestoreShaderCacheCleanupResultAsync(_lastShaderRollbackPath!);
            if (response.Value is null || response.Error is not null)
            {
                StutterActionTitle = "Couldn't confirm undo";
                StutterActionDetail = response.Error ?? "Didn't get a result. Try again.";
                ShaderRestoreHint = "Your backup is still saved so you can try Undo again.";
                return;
            }
            StutterActionTitle = "Shader cache undo checked";
            StutterActionDetail = SummarizeStutterAction(response.Value, "Checked shader cache undo.");
            ShaderRestoreHint = "Undo checked.";
        }
        finally
        {
            StutterBusy = false;
        }
    }

    private static string? ShaderRecovery(string? json)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (ExtractString(root, "optimizationId") != "shader-cache-cleanup"
                || ExtractString(root, "actionId") is not ("performance.stutterOptimization.apply" or "performance.stutterOptimization.realExecutor")) return null;
            var path = ExtractString(root, "rollback", "rollbackManifestPath") ?? ExtractString(root, "capabilities", "rollbackManifestPath");
            return ValidShaderBackup(path) ? path : null;
        }
        catch { return null; }
    }

    private static bool ValidShaderBackup(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return false;
        try
        {
            using var document = JsonDocument.Parse(RooIndustries.Optimizer.OperationFiles.ReadAllText(path));
            var root = document.RootElement;
            return ExtractString(root, "actionId") == "performance.stutterOptimization.restoreShaderCacheFixture"
                && ExtractString(root, "optimizationId") == "shader-cache-cleanup"
                && !string.IsNullOrWhiteSpace(ExtractString(root, "manifestId"))
                && ExtractBool(root, "restoreSupported")
                && root.TryGetProperty("fileBackups", out var files) && files.ValueKind == JsonValueKind.Array && files.GetArrayLength() > 0
                && files.EnumerateArray().All(file => !string.IsNullOrWhiteSpace(ExtractString(file, "source")) && File.Exists(ExtractString(file, "backupPath")));
        }
        catch { return false; }
    }

    private static string CleanDevice(string? name)
    {
        if (string.IsNullOrWhiteSpace(name)) return "graphics";
        return name.Replace("(R)", string.Empty).Replace("(TM)", string.Empty).Replace("  ", " ").Trim();
    }

    private static string SummarizeStutterAction(string? json, string fallback)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return fallback;
        }

        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var status = ExtractString(root, "status") ?? "preview";
            var actionId = ExtractString(root, "actionId") ?? string.Empty;
            var optimizationId = ExtractString(root, "optimizationId") ?? string.Empty;
            var executionMode = ExtractString(root, "executionMode") ?? string.Empty;
            var contractCount = ExtractInt(root, "summary", "contractCount");
            var readyCount = ExtractInt(root, "summary", "controlledExecutorReadyCount");
            var blocking = ExtractInt(root, "summary", "blockingGateCount");
            var willChangeSystem = ExtractBool(root, "summary", "willChangeSystem");
            var timerRestored = ExtractBool(root, "capabilities", "timerRestoreProved");
            var statusText = status switch
            {
                "success" => "Ready",
                "blocked" => "Waiting",
                "preview" => "Review",
                _ => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(status.Replace("-", " ")),
            };

            if (actionId == "performance.stutterOptimization.realExecutor" && optimizationId == "timer-resolution")
            {
                if (status == "success")
                {
                    return timerRestored
                        ? "Done: timer test finished and returned to normal."
                        : "Done: timer test finished, but couldn't confirm it returned to normal.";
                }

                if (blocking > 0)
                {
                    return "Waiting: check "Allow temporary timer test" first. Nothing changed.";
                }
            }

            if (actionId == "performance.stutterOptimization.realExecutor" && optimizationId == "shader-cache-cleanup")
            {
                if (status == "success" || executionMode == "real-path-readiness-preview")
                {
                    return "Ready: shader cache checked. No files were deleted.";
                }

                if (blocking > 0)
                {
                    return "Waiting: check "Allow shader cache review" first. Nothing changed.";
                }
            }

            if (contractCount > 0)
            {
                return statusText + ": " + contractCount.ToString(CultureInfo.InvariantCulture)
                    + " items checked, " + readyCount.ToString(CultureInfo.InvariantCulture)
                    + " ready. Nothing changed.";
            }

            if (blocking > 0)
            {
                return statusText + ": " + blocking.ToString(CultureInfo.InvariantCulture)
                    + " box" + (blocking == 1 ? "" : "s") + " still unchecked. Nothing changed.";
            }

            return statusText + (willChangeSystem ? ": system change requested." : ": nothing changed.");
        }
        catch
        {
            return fallback;
        }
    }

    private static string? ExtractString(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return null;
            }
        }

        return current.ValueKind == JsonValueKind.String ? current.GetString() : current.ToString();
    }

    private static int ExtractInt(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return 0;
            }
        }

        return current.ValueKind == JsonValueKind.Number && current.TryGetInt32(out var value) ? value : 0;
    }

    private static bool ExtractBool(JsonElement root, params string[] path)
    {
        var current = root;
        foreach (var segment in path)
        {
            if (current.ValueKind != JsonValueKind.Object || !current.TryGetProperty(segment, out current))
            {
                return false;
            }
        }

        return current.ValueKind == JsonValueKind.True;
    }
}
