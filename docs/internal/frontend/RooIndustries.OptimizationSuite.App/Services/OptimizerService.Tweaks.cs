using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.ExceptionServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public sealed record WindowsTweakReview(TweakPlan Plan, string Path, string Hash, TweakSelection[]? Requested = null);
public sealed record WindowsRestorePointReview(RestorePointPreview Plan, string Path, string Hash, string JournalPath);

public sealed partial class OptimizerService
{
    private readonly TweakChoiceStore _windowsChoices = new(Path.Combine(BrandCompatibility.LocalDataRoot, "settings", "windows-choices.json"));
    public Task<TweakChoiceFile> ReadWindowsChoicesAsync() => Task.Run(_windowsChoices.Read);
    public Task<TweakChoiceFile> SaveWindowsChoicesAsync(TweakCatalog catalog, string profileId, TweakSelection[] selections, string? revision)
        => Task.Run(() => { using var change = DataGeneration.BeginChange(); return _windowsChoices.Save(catalog, profileId, selections, revision); });
    public Task<(TweakChoiceFile Saved, TweakChoiceKept Kept)> SaveWindowsChoicesKeepingAsync(TweakCatalog catalog, string profileId, TweakSelection[] selections, string? revision, bool keepEmpty = false)
        => Task.Run(() => { using var change = DataGeneration.BeginChange(); var saved = _windowsChoices.Save(catalog, profileId, selections, revision, out var kept, keepEmpty); return (saved, kept); });
    public Task<bool> PutBackWindowsChoicesAsync(TweakChoiceKept kept)
        => Task.Run(() =>
        {
            using var change = DataGeneration.BeginChange();
            var putBack = _windowsChoices.PutBack(kept, out var folderLeft);
            if (folderLeft is not null) AppLog.Write("windows-settings", "The saved choices were put back, but their empty settings folder could not be removed: " + folderLeft.Message);
            return putBack;
        });
    private readonly SharedReads _tweakReads = new(ageFromEnd: true);
    private static readonly TimeSpan TweakStateAge = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan HomeStateAge = TimeSpan.FromSeconds(10);
    private readonly PreloadPriorities _backgroundTweakReads = new();
    private Task<T?> TweakReadAsync<T>(string key, TimeSpan maxAge, bool background, Func<Task<T>> read, Func<T, bool>? good = null) where T : class
        => _backgroundTweakReads.ReadAsync(key, background, priority =>
            _tweakReads.GetAsync(key, maxAge, () => { HostPriority.Value = priority; return read(); }, good));
    public async Task<TweakCatalogResult> ReadWindowsTweakCatalogAsync(bool fresh = false, bool background = false)
        => (await TweakReadAsync("catalog", fresh ? TimeSpan.Zero : TimeSpan.FromMinutes(30), background, () => RunCoreAsync<TweakCatalogResult>("tweak-catalog", new(), timeout: TimeSpan.FromMinutes(2))))!;
    public async Task<TweakRecovery> ReadWindowsRecoveryAsync(bool fresh = false, bool background = false)
        => (await TweakReadAsync("recovery", fresh ? TimeSpan.Zero : background ? HomeStateAge : TweakStateAge, background, () => RunCoreAsync<TweakRecovery>("tweak-recovery", new(), timeout: TimeSpan.FromMinutes(2))))!;
    public event Action<TweakInspection, long>? WindowsTweaksPartial;
    private sealed record PartialTweaks(TweakInspection Inspection, long Generation);
    private PartialTweaks? _pendingTweaks;
    public (TweakInspection Inspection, long Generation)? PendingWindowsTweaks => Volatile.Read(ref _pendingTweaks) is { } pending && DataGeneration.IsCurrent(pending.Generation) ? (pending.Inspection, pending.Generation) : null;
    public Task PrefetchWindowsTweaks() => Task.Run(async () =>
    {
        await RefreshSignInStartAsync().ConfigureAwait(false);
        foreach (var read in new Task[] { ReadWindowsTweakCatalogAsync(background: true), ReadWindowsRecoveryAsync(background: true), ReadWindowsTweaksAsync(background: true) })
            _ = read.ContinueWith(task => task.Exception, TaskScheduler.Default);
    });
    private async Task RefreshSignInStartAsync()
    {
        if (!BackendLocator.Installed || !File.Exists(Path.Combine(OperationsFolder.DefaultRoot, OperationsFolder.TimerFolder, "startup.json"))) return;
        try
        {
            HostPriority.Value = BackgroundPriority.Foreground();
            var result = await RunCoreAsync<JsonElement>("timer-refresh-status", new(), timeout: TimeSpan.FromMinutes(1)).ConfigureAwait(false);
            if (result.GetProperty("message").ValueKind == JsonValueKind.Null)
                result = await RunCoreAsync<JsonElement>("timer-refresh-installed", new() { ["confirm"] = true }, timeout: TimeSpan.FromMinutes(1)).ConfigureAwait(false);
            AppLog.Write("timer", "Sign-in start: " + result.GetProperty("message").GetString());
        }
        catch (Exception error) { AppLog.Write("timer", "Sign-in start refresh failed: " + error.Message); }
    }
    private async Task<TweakInspection> ReadStatusAsync(bool streamed)
    {
        var generation = DataGeneration.Snapshot();
        PartialTweaks? mine = null;
        try
        {
            return await RunCoreAsync<TweakInspection>("tweak-status", new() { ["partialStatus"] = streamed }, timeout: TimeSpan.FromMinutes(10), partial: !streamed ? null : bytes =>
            {
                if (!DataGeneration.IsCurrent(generation)) return;
                using var document = JsonDocument.Parse(bytes);
                var inspection = document.RootElement.GetProperty("data").Deserialize<TweakInspection>(OperationFiles.Json) ?? throw new InvalidDataException("The partial status is empty.");
                mine = new(inspection, generation);
                Volatile.Write(ref _pendingTweaks, mine);
                WindowsTweaksPartial?.Invoke(inspection, generation);
            }).ConfigureAwait(false);
        }
        finally { if (mine is not null) Interlocked.CompareExchange(ref _pendingTweaks, null, mine); }
    }
    private async Task<bool> EarlierReceiptsConfirmedAsync()
    {
        var downloads = Path.Combine(_storage, "download-blockers");
        foreach (var receipt in new[] { Path.Combine(_storage, "ultimate-plan.json") }.Concat(Directory.Exists(downloads) ? Directory.EnumerateFiles(downloads, "*.json") : []))
            if (await EarlierVersionConsent.RequireAsync(receipt).ConfigureAwait(false)) return true;
        return false;
    }
    public async Task<System.Text.Json.JsonElement> RecoverWindowsTweaksAsync(string reviewHash, bool scripted)
    {
        var earlier = await EarlierReceiptsConfirmedAsync().ConfigureAwait(false);
        if (scripted && await StorageRefusalAsync().ConfigureAwait(false) is { } refusal)
            throw new InvalidOperationException(refusal == AppLog.FullLanguageRequired ? AppLog.FullLanguageUnfinished : refusal);
        return await RunCoreAsync<System.Text.Json.JsonElement>("tweak-recover", new() { ["reviewHash"] = reviewHash, ["confirm"] = true, ["acceptEarlierVersion"] = earlier });
    }
    public async Task<TweakInspection> ReadWindowsTweaksAsync(bool fresh = false, bool background = false, bool streamed = true)
        => (await TweakReadAsync("status", fresh ? TimeSpan.Zero : background ? HomeStateAge : TweakStateAge, background, () => ReadStatusAsync(streamed), inspection => !TweakEngine.HasTransientErrors(inspection)))!;
    public Task<TweakInspection> ReadChangedWindowsTweaksAsync(string[] ids)
        => RunCoreAsync<TweakInspection>("tweak-status", new() { ["settingIds"] = ids }, timeout: TimeSpan.FromMinutes(1));
    public async Task<WindowsTweakReview> PreviewWindowsTweaksAsync(string profileId, TweakSelection[] selections)
    {
        var preview = await RunCoreAsync<JsonElement>("tweak-preview", new() { ["profileId"] = profileId, ["selections"] = selections }, timeout: TweakPreviewTimeout);
        var reviewed = preview.GetProperty("plan");
        var plan = (reviewed.Deserialize<TweakPlan>(OperationFiles.Json) ?? throw new InvalidDataException("The app didn't get a response. Try again.")) with { Scripted = preview.GetProperty("scripted").GetBoolean() };
        if (plan.ProfileId != profileId) throw new InvalidDataException("The review didn't match your picks. Select Review changes again.");
        var path = Path.Combine(await EnsureStorageAsync(), "windows-settings-" + Guid.NewGuid().ToString("N"), "preview.json");
        OperationFiles.WriteBytes(path, System.Text.Encoding.UTF8.GetBytes(reviewed.GetRawText()), replace: false);
        return new(plan, path, Hash(path), selections);
    }
    private async Task<bool> WindowsTweaksScriptedAsync(WindowsTweakReview review)
    {
        if (review.Plan.Scripted || review.Requested is not { } requested) return review.Plan.Scripted;
        try { return (await RunCoreAsync<JsonElement>("tweak-preview", new() { ["profileId"] = review.Plan.ProfileId, ["selections"] = requested }, timeout: TweakPreviewTimeout).ConfigureAwait(false)).GetProperty("scripted").GetBoolean(); }
        catch (Exception error) when (AppLog.Refusal(error.Message) is null) { throw new InvalidDataException("Couldn't check whether these Windows changes need PowerShell, so none were made. " + error.Message, error); }
    }
    public TimeSpan TweakPreviewTimeout { get; set; } = TimeSpan.FromMinutes(3);
    public TimeSpan TweakApplyTimeout { get; set; } = TimeSpan.FromMinutes(10);
    private static bool RecoverableByJournal(TweakPlan plan) => plan.Controls is null || plan.Controls.Changes.All(change => change.Before.Address.Kind is "service" or "scheduled-task");
    public async Task<TweakApplyResult> ApplyWindowsTweaksAsync(WindowsTweakReview review, bool acceptDataLoss = false, Func<Task>? beforeChange = null)
    {
        var restoring = review.Plan.Restore;
        var earlier = false;
        string? refusal = null;
        ExceptionDispatchInfo? failed = null;
        try
        {
            if (!string.Equals(Hash(review.Path), review.Hash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The reviewed settings changed. Select Review changes again.");
            earlier = restoring && await EarlierReceiptsConfirmedAsync().ConfigureAwait(false);
        }
        catch (Exception error) when (AppLog.Refusal(error.Message) is null) { failed = ExceptionDispatchInfo.Capture(error); }
        try { if (await WindowsTweaksScriptedAsync(review).ConfigureAwait(false)) refusal = await StorageRefusalAsync().ConfigureAwait(false); }
        catch (Exception error) when (AppLog.Refusal(error.Message) is null) { failed ??= ExceptionDispatchInfo.Capture(error); }
        if (refusal is not null) throw new InvalidOperationException(refusal);
        if (beforeChange is not null) await beforeChange().ConfigureAwait(false);
        failed?.Throw();
        return await RunCoreAsync<TweakApplyResult>(restoring ? "tweak-restore" : "tweak-apply",
            new() { ["previewPath"] = review.Path, ["reviewHash"] = review.Hash, ["confirm"] = true, ["acceptDataLoss"] = acceptDataLoss, ["acceptEarlierVersion"] = earlier }, timeout: RecoverableByJournal(review.Plan) ? TweakApplyTimeout : null).ConfigureAwait(false);
    }
    public Task<TweakCatalogResult> ImportWindowsSettingsAsync(string path) => RunCoreAsync<TweakCatalogResult>("tweak-custom-import", new() { ["customSettingsPath"] = path, ["confirm"] = true });
    public async Task<WindowsTweakReview> PreviewOwnershipAsync(string selectedPath)
    {
        using var change = DataGeneration.BeginChange();
        var directory = await NewOperationDirectoryAsync("file-permissions"); var path = Path.Combine(directory, "preview.json");
        var plan = await RunCoreAsync<TweakPlan>("tweak-ownership-preview", new() { ["selectedFilePath"] = selectedPath, ["outputPath"] = path });
        return new(plan, path, Hash(path));
    }
    public Task<WindowsRestorePoint[]> ReadRestorePointsAsync() => RunCoreAsync<WindowsRestorePoint[]>("restore-point-list", new());
    public async Task<WindowsRestorePointReview> PreviewRestorePointAsync(bool allowFresh)
    {
        var directory = await NewScriptOperationDirectoryAsync("restore-point"); var path = Path.Combine(directory, "preview.json");
        var plan = await RunCoreAsync<RestorePointPreview>("restore-point-preview", new() { ["allowFreshRestorePoint"] = allowFresh, ["outputPath"] = path });
        return new(plan, path, Hash(path), Path.Combine(directory, "journal.json"));
    }
    public async Task<RestorePointResult> CreateRestorePointAsync(WindowsRestorePointReview review)
    {
        if (!File.Exists(review.JournalPath)) await ScriptStorageAsync().ConfigureAwait(false);
        return await RunCoreAsync<RestorePointResult>("restore-point-create", new() { ["previewPath"] = review.Path, ["reviewHash"] = review.Hash, ["journalPath"] = review.JournalPath, ["confirm"] = true }).ConfigureAwait(false);
    }
}
