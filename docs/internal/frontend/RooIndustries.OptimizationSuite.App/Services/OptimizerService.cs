using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using RooIndustries.Optimizer;
using RooIndustries.OptimizationSuite.Models;

namespace RooIndustries.OptimizationSuite.Services;

public sealed partial class OptimizerService
{
    private readonly BackendLocator _locator;
    private readonly string _storage;
    private readonly SemaphoreSlim _storageGate = new(1, 1);
    private PolicyRootLease? _storageLease;
    private static readonly JsonSerializerOptions Json = JsonTolerance.CreateOptions();

    public OptimizerService(BackendLocator locator, string? storageDirectory = null)
    {
        _locator = locator;
        _storage = storageDirectory ?? Path.Combine(RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot, "operations");
    }

    public Task<OptimizerResult<CpuSetSnapshot>> ReadCpuSetsAsync(int processId, CancellationToken cancellationToken = default)
        => RunAsync<CpuSetSnapshot>("Invoke-ProcessCpuSets.ps1", [("-Action", "Status"), ("-TargetProcessId", processId.ToString(System.Globalization.CultureInfo.InvariantCulture))], cancellationToken);

    public async Task<CpuSetReview> PreviewCpuSetsAsync(int processId, uint[] ids, bool resetDefault)
    {
        var directory = await NewScriptOperationDirectoryAsync("cpu");
        var preview = Path.Combine(directory, "preview.json");
        var request = new { schemaVersion = 1, targetProcessId = processId, cpuSetIds = ids, resetDefault, outputPath = preview };
        var result = await RequestAsync<CpuSetPlan>("CpuSets", "Preview", request, directory);
        return new CpuSetReview(RequireData(result), preview, Hash(preview), Path.Combine(directory, "journal.json"));
    }

    public async Task<OptimizerResult<CpuSetJournal>> ApplyCpuSetsAsync(CpuSetReview review)
    {
        await ScriptStorageAsync();
        await RememberAsync("cpu", review.JournalPath);
        return await RequestAsync<CpuSetJournal>("CpuSets", "Apply", new
        {
            schemaVersion = 1, inputPath = review.PreviewPath, reviewSha256 = review.Hash, journalPath = review.JournalPath,
        }, Path.GetDirectoryName(review.JournalPath)!, confirm: true);
    }

    public async Task<OptimizerResult<CpuSetJournal>> RestoreCpuSetsAsync(string journal)
    {
        await EarlierVersionConsent.RequireAsync(journal);
        var result = await RunAsync<CpuSetJournal>("Invoke-ProcessCpuSets.ps1", [("-Action", "Restore"), ("-JournalPath", journal), ("-ConfirmApply", true)]);
        if (result.Status == "restored") Forget("cpu");
        return result;
    }

    public async Task<bool> ReleaseEndedCpuSessionAsync(string journal)
    {
        var saved = await ReadJournalAsync<CpuSetJournal>(journal) ?? throw new InvalidDataException("Saved CPU controls are empty.");
        var identity = saved.Preview.Identity;
        if (identity.ProcessId <= 0 || !long.TryParse(identity.CreationTimeFileTimeUtc, out var created) || created <= 0)
            throw new InvalidDataException("Saved process identity is incomplete.");
        bool ended;
        try
        {
            using var process = Process.GetProcessById(identity.ProcessId);
            ended = process.HasExited || process.StartTime.ToUniversalTime().ToFileTimeUtc() != created;
        }
        catch (ArgumentException) { ended = true; }
        if (ended && string.Equals(FindLastJournal("cpu"), journal, StringComparison.OrdinalIgnoreCase)) Forget("cpu");
        return ended;
    }

    public async Task<BulkRemovalReview> PreviewRemovalAsync(string[] appIds, bool includeAllAppxUsers = false)
    {
        var directory = await NewScriptOperationDirectoryAsync("removal");
        var preview = Path.Combine(directory, "preview.json");
        var result = await RequestAsync<BulkRemovalPlan>("BulkUninstall", "Preview", new { schemaVersion = 1, appIds, includeAllAppxUsers, outputPath = preview }, directory);
        return new BulkRemovalReview(RequireData(result), preview, Hash(preview), Path.Combine(directory, "journal.json"));
    }

    public async Task<OptimizerResult<BulkRemovalJournal>> ApplyRemovalAsync(BulkRemovalReview review, bool dependenciesReviewed, IProgress<BulkRemovalJournal> progress)
    {
        if (PolicyRootSecurity.SavedBeforeProtection(review.JournalPath))
            throw new EarlierVersionException("This removal list was saved by an older version of the app, before its data folder was protected, so it cannot be resumed. Choose the apps again to start a new removal.");
        await ScriptStorageAsync();
        await RememberAsync("removal", review.JournalPath);
        var operation = RequestAsync<BulkRemovalJournal>("BulkUninstall", "Apply", new
        {
            schemaVersion = 1, inputPath = review.PreviewPath, reviewSha256 = review.Hash,
            journalPath = review.JournalPath, manualReviewApproved = dependenciesReviewed,
        }, Path.GetDirectoryName(review.JournalPath)!, confirm: true, waitForRemoval: true,
            additionalArguments: CleanupFixtureArguments(acceptsMarkerKey: false, rootArgumentName: "-FixtureClaimRoot"));
        while (!operation.IsCompleted)
        {
            if (File.Exists(review.JournalPath))
            {
                var state = await ReadJournalAsync<BulkRemovalJournal>(review.JournalPath);
                if (state is not null) progress.Report(state);
            }
            await Task.WhenAny(operation, Task.Delay(500));
        }
        var result = await operation;
        if (result.Data is not null) progress.Report(result.Data);
        return result;
    }

    public async Task<OptimizerResult<BulkRemovalJournal>> CancelRemovalAsync(string journal)
    {
        await EarlierVersionConsent.RequireAsync(journal);
        return await RunAsync<BulkRemovalJournal>("Invoke-BulkUninstall.ps1",
            [("-Action", "Cancel"), ("-JournalPath", journal), ("-ConfirmApply", true),
                .. CleanupFixtureArguments(acceptsMarkerKey: false, rootArgumentName: "-FixtureClaimRoot")]);
    }

    public async Task<OptimizerResult<BulkRemovalJournal>> ReconcileRemovalAsync(string journal)
    {
        await EarlierVersionConsent.RequireAsync(journal);
        return await RunAsync<BulkRemovalJournal>("Invoke-BulkUninstall.ps1",
            [("-Action", "Reconcile"), ("-JournalPath", journal), ("-ConfirmApply", true),
                .. CleanupFixtureArguments(acceptsMarkerKey: false, rootArgumentName: "-FixtureClaimRoot")]);
    }

    public async Task<OptimizerResult<BulkRemovalJournal>> DismissRemovalAsync(string journal)
    {
        await EarlierVersionConsent.RequireAsync(journal);
        var result = await RunAsync<BulkRemovalJournal>("Invoke-BulkUninstall.ps1",
            [("-Action", "Dismiss"), ("-JournalPath", journal), ("-ConfirmApply", true),
                .. CleanupFixtureArguments(acceptsMarkerKey: false, rootArgumentName: "-FixtureClaimRoot")]);
        if (string.Equals(FindLastJournal("removal"), journal, StringComparison.OrdinalIgnoreCase)) Forget("removal");
        return result;
    }

    public async Task<BulkRemovalSession?> ReadLastRemovalAsync()
    {
        var journal = FindLastJournal("removal");
        if (journal is null) return null;
        var state = await ReadJournalAsync<BulkRemovalJournal>(journal) ?? throw new InvalidDataException("Saved removal state is empty.");
        if (state.Status == "dismissed") { Forget("removal"); return null; }
        var preview = Path.Combine(Path.GetDirectoryName(journal)!, "preview.json");
        return new BulkRemovalSession(new BulkRemovalReview(state.Plan, preview, Hash(preview), journal), state);
    }

    public Task<OptimizerResult<LeftoverScan>> ScanRemovedAppAsync(string journal, string appId)
        => RunAsync<LeftoverScan>("Invoke-RemovalLeftovers.ps1",
            [
                ("-Action", "Scan"), ("-QueueJournalPath", journal), ("-AppId", appId),
                .. CleanupFixtureArguments(acceptsMarkerKey: true)
            ]);

    public async Task<RemovalCleanupReview> PreviewRemovedFilesAsync(string journal, string appId, string[] itemIds)
    {
        await EarlierVersionConsent.RequireAsync(journal);
        var path = Path.Combine(await NewScriptOperationDirectoryAsync("files"), "review.json");
        var result = await RunAsync<RemovalCleanupPlan>("Invoke-RemovalLeftovers.ps1",
            [
                ("-Action", "Preview"), ("-QueueJournalPath", journal), ("-AppId", appId),
                ("-ItemId", itemIds), ("-OutputPath", path),
                .. CleanupFixtureArguments(acceptsMarkerKey: true)
            ]);
        return new RemovalCleanupReview(RequireData(result), path, Hash(path), journal);
    }

    public async Task<OptimizerResult<FileCleanupResult>> ApplyRemovedFilesAsync(RemovalCleanupReview review, bool reviewed)
    {
        await ScriptStorageAsync();
        var storage = await EnsureStorageAsync();
        WritePointer(Path.Combine(storage, "files-active.json"), JsonSerializer.Serialize(review));
        var arguments = CleanupArguments("Apply", review);
        return await RunAsync<FileCleanupResult>("Invoke-RemovalLeftovers.ps1", reviewed ? [.. arguments, ("-ManualReviewApproved", true)] : arguments, waitForRemoval: true);
    }

    public async Task<OptimizerResult<FileCleanupResult>> RestoreRemovedFilesAsync(RemovalCleanupReview review)
    {
        var result = await RunAsync<FileCleanupResult>("Invoke-RemovalLeftovers.ps1", CleanupArguments("Restore", review), waitForRemoval: true);
        if (result.Status == "success") OperationFiles.Retire(Path.Combine(_storage, "files-active.json"));
        return result;
    }

    public Task<RemovalCleanupReview?> ReadLastFileCleanupAsync()
    {
        var path = Path.Combine(_storage, "files-active.json");
        return OperationFiles.WriteStarted<JsonElement>(path) ? ReadJournalAsync<RemovalCleanupReview>(path) : Task.FromResult<RemovalCleanupReview?>(null);
    }

    internal static (string Name, object Value)[] CleanupFixtureArguments(
        bool acceptsMarkerKey,
        string rootArgumentName = "-FixtureDataRoot",
        string? rootSubdirectory = null,
        bool includeAllowFixtureExecution = true)
    {
        var (dataRoot, markerKey) = BrandCompatibility.TestStorageRoots(acceptsMarkerKey);
        if (dataRoot is null) return [];
        var root = rootSubdirectory is null ? dataRoot : Path.Combine(dataRoot, rootSubdirectory);
        if (markerKey is not null)
            return includeAllowFixtureExecution
                ? [(rootArgumentName, root), ("-AllowFixtureExecution", true), ("-FixtureMarkerKey", markerKey)]
                : [(rootArgumentName, root), ("-FixtureMarkerKey", markerKey)];
        return includeAllowFixtureExecution
            ? [(rootArgumentName, root), ("-AllowFixtureExecution", true)]
            : [(rootArgumentName, root)];
    }

    private static (string, object)[] CleanupArguments(string action, RemovalCleanupReview review)
        => [
            ("-Action", action), ("-QueueJournalPath", review.QueueJournalPath),
            ("-AppId", review.Plan.AppId), ("-ReviewPath", review.Path),
            ("-ReviewSha256", review.Hash), ("-ConfirmApply", true),
            .. CleanupFixtureArguments(acceptsMarkerKey: true)
        ];

    public string? FindLastJournal(string kind)
    {
        var pointer = Path.Combine(_storage, kind + "-active.txt");
        if (!OperationFiles.HasInput(pointer)) return null;
        var prefix = Path.TrimEndingDirectorySeparator(Path.GetFullPath(_storage)) + Path.DirectorySeparatorChar;
        var path = OperationFiles.ReadText(pointer, text =>
        {
            if (!Path.IsPathFullyQualified(text) || !text.EndsWith(".json", StringComparison.OrdinalIgnoreCase) ||
                text.IndexOfAny(Path.GetInvalidPathChars()) >= 0 || !Path.GetFullPath(text).StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Saved operation is outside the recovery folder.");
            return text;
        });
        try
        {
            OperationFiles.Recover(path, TimeSpan.FromSeconds(5), bytes =>
            {
                using var saved = JsonDocument.Parse(bytes);
                return true;
            });
        }
        catch (OperationStillFinishingException) { return path; }
        return OperationFiles.WriteStarted<JsonElement>(path) ? path : null;
    }

    public static Task<T?> ReadJournalAsync<T>(string path) =>
        Task.Run(() => RooIndustries.Optimizer.OperationFiles.Read<JsonElement>(path).Deserialize<T>(Json));

    private async Task<string> NewOperationDirectoryAsync(string kind)
    {
        var path = Path.Combine(await EnsureStorageAsync().ConfigureAwait(false), kind + "-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(path);
        return path;
    }

    private async Task<string> NewScriptOperationDirectoryAsync(string kind)
    {
        await ScriptStorageAsync().ConfigureAwait(false);
        return await NewOperationDirectoryAsync(kind).ConfigureAwait(false);
    }

    public async Task<string> EnsureStorageAsync()
    {
        if (Volatile.Read(ref _storageLease) is { Moved: false }) return _storage;
        await _storageGate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (_storageLease is { Moved: false }) return _storage;
            if (!PolicyRootSecurity.Elevated()) throw new UnauthorizedAccessException(OperationsFolder.NotAdministrator);
            await RunHostAsync<JsonElement>("operations-secure", new() { ["operationsRoot"] = _storage, ["confirm"] = true, ["progress"] = true }, default, TimeSpan.FromMinutes(5), _ => { }, idle: true).ConfigureAwait(false);
            var lease = OperationsFolder.Lease(_storage);
            _storageLease?.Dispose();
            Volatile.Write(ref _storageLease, lease);
            return _storage;
        }
        finally { _storageGate.Release(); }
    }

    public async Task<string?> StorageRefusalAsync()
    {
        if (await LanguageCheck.FailureAsync().ConfigureAwait(false) is { } refusal) return refusal;
        if (Volatile.Read(ref _storageLease) is { Moved: false }) return null;
        await EnsureStorageAsync().ConfigureAwait(false);
        return await LanguageCheck.FailureAsync().ConfigureAwait(false);
    }

    private async Task ScriptStorageAsync()
    {
        if (await StorageRefusalAsync().ConfigureAwait(false) is { } refusal) throw new InvalidOperationException(refusal);
    }

    private async Task RememberAsync(string kind, string journal) => WritePointer(Path.Combine(await EnsureStorageAsync().ConfigureAwait(false), kind + "-active.txt"), journal);
    private static void WritePointer(string path, string value) =>
        RooIndustries.Optimizer.OperationFiles.WriteBytes(path, new UTF8Encoding(false).GetBytes(value));
    private void Forget(string kind) => OperationFiles.Retire(Path.Combine(_storage, kind + "-active.txt"));
    private static string Hash(string path) => Convert.ToHexString(SHA256.HashData(RooIndustries.Optimizer.OperationFiles.ReadAllBytes(path)));
    private static T RequireData<T>(OptimizerResult<T> result) => result.Data ?? throw new InvalidDataException("The backend returned no operation details.");

    private async Task<OptimizerResult<T>> RequestAsync<T>(string feature, string action, object request, string directory, bool confirm = false, bool waitForRemoval = false, (string Name, object Value)[]? additionalArguments = null)
    {
        var path = Path.Combine(directory, "request-" + Guid.NewGuid().ToString("N") + ".json");
        await File.WriteAllTextAsync(path, JsonSerializer.Serialize(request), new UTF8Encoding(false));
        try
        {
            (string, object)[] arguments = [("-Feature", feature), ("-Action", action), ("-RequestPath", path)];
            if (confirm) arguments = [.. arguments, ("-ConfirmApply", true)];
            if (additionalArguments is { Length: > 0 }) arguments = [.. arguments, .. additionalArguments];
            return await RunAsync<T>("Invoke-OptimizerRequest.ps1", arguments, waitForRemoval: waitForRemoval);
        }
        finally { File.Delete(path); }
    }

    private async Task<OptimizerResult<T>> RunAsync<T>(string script, (string Name, object Value)[] arguments, CancellationToken cancellationToken = default, bool waitForRemoval = false, TimeSpan? limit = null)
    {
        var elapsed = Stopwatch.StartNew();
        var outcome = "failed";
        try
        {
            var result = await RunScriptAsync<T>(script, arguments, cancellationToken, waitForRemoval, limit).ConfigureAwait(false);
            outcome = "completed";
            return result;
        }
        catch (TimeoutException) { outcome = "timed out"; throw; }
        finally { AppLog.Timing(script, elapsed, outcome); }
    }

    private async Task<OptimizerResult<T>> RunScriptAsync<T>(string script, (string Name, object Value)[] arguments, CancellationToken cancellationToken, bool waitForRemoval, TimeSpan? limit = null)
    {
        var confirmed = arguments.Any(argument => argument.Name == "-ConfirmApply");
        if (confirmed)
        {
            await ScriptStorageAsync().ConfigureAwait(false);
        }
        using var change = confirmed ? DataGeneration.BeginChange() : null;
        var scriptPath = Path.Combine(_locator.ScriptsDirectory ?? throw new InvalidOperationException(AppLog.MissingFiles), script);
        var start = RooIndustries.Optimizer.RuntimeEnvironment.PowerShell(scriptPath, arguments);
        start.WorkingDirectory = _locator.RepoRoot!;
        using var process = new Process { StartInfo = start };
        if (!process.Start())
        {
            AppLog.Write("backend", script + " did not start.");
            throw new InvalidOperationException(AppLog.Failed);
        }
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var bounded = limit is not null || !waitForRemoval;
        if (bounded) timeout.CancelAfter(limit ?? TimeSpan.FromSeconds(45));
        try { await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
        catch (OperationCanceledException) when (bounded)
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            await process.WaitForExitAsync().ConfigureAwait(false);
            AppLog.Write("backend", script + " timed out.");
            throw new TimeoutException(AppLog.TimedOut);
        }
        var text = await output.ConfigureAwait(false);
        var stderr = await error.ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(text))
        {
            AppLog.Write("backend", script + " returned no response.");
            throw new InvalidOperationException(AppLog.Explain("backend", stderr, AppLog.Failed));
        }
        var result = JsonSerializer.Deserialize<OptimizerResult<T>>(text, Json) ?? throw new InvalidDataException("The backend response could not be read.");
        if (result.Status == "failed")
        {
            var message = string.Join(Environment.NewLine, result.Errors.Select(issue => issue.Message).Where(value => !string.IsNullOrWhiteSpace(value)));
            AppLog.Write("backend", script + " failed: " + message);
            throw new InvalidOperationException(message.Length == 0 ? AppLog.Failed : message);
        }
        return result;
    }
}
