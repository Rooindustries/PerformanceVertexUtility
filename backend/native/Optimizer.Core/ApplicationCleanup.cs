#nullable enable
namespace RooIndustries.Optimizer;

public sealed record CleanupContext(string Source, CleanupAuthority Authority, CleanupApplication Application,
    CleanupApplication[] Peers, bool InventoryComplete)
{
    public string InventoryHash => OperationFiles.Hash(System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(Peers
        .Select(app => new { app.AppId, app.DisplayName, app.Publisher, app.InstallLocation, app.PackageFamilyName }).Distinct()
        .OrderBy(app => app.AppId, StringComparer.Ordinal).ToArray(), OperationFiles.Json));

    public (string Registration, string Fingerprint)[] Fingerprints { get; init; } = [];
    public (string Registration, string Fingerprint)[] FirstVersionFingerprints { get; init; } = [];
    public bool LocationsComplete { get; init; } = true;

    public Dictionary<string, string> Registrations(int version) => (version == 1 ? FirstVersionFingerprints : Fingerprints)
        .GroupBy(entry => entry.Registration, StringComparer.Ordinal)
        .ToDictionary(group => group.Key, group => OperationFiles.Hash(System.Text.Encoding.UTF8.GetBytes(string.Join('\n', group
            .Select(entry => entry.Fingerprint).Distinct().Order(StringComparer.Ordinal)))), StringComparer.Ordinal);

    public void Verify(bool restoring = false)
    {
        Authority.Verify(Application.AppId, Authority.ProviderIdentityHash);
        if (!InventoryComplete || !(restoring || LocationsComplete)) throw new InvalidDataException("Installed app ownership is incomplete. Refresh inventory before deleting leftovers.");
        if (!Path.IsPathFullyQualified(Source)) throw new InvalidDataException("The removal workflow source is missing.");
    }
}

public sealed record CleanupPart(string PreviewPath, string ReviewHash, string JournalPath);

public sealed record ApplicationCleanupPreview
{
    public required int SchemaVersion { get; init; }
    public required OperationOwner Owner { get; init; }
    public required string OperationId { get; init; }
    public required string Source { get; init; }
    public required string AppId { get; init; }
    public required string DisplayName { get; init; }
    public required string ProviderIdentityHash { get; init; }
    public required string InventoryHash { get; init; }
    public required LeftoverCandidate[] Selection { get; init; }
    public required CleanupPart? Registry { get; init; }
    public required CleanupPart? Files { get; init; }
}

public sealed record ApplicationCleanupRegistrations
{
    public static readonly TimeSpan Kept = TimeSpan.FromDays(7);
    internal const char MappedVersion = '8';
    internal const int CurrentFingerprintVersion = 2;
    private static readonly System.Text.RegularExpressions.Regex MapName = new("^[0-9a-f]{64}\\.registrations\\.json$");
    public required int SchemaVersion { get; init; }
    public required string ReviewHash { get; init; }
    public required Dictionary<string, string> Registrations { get; init; }
    public int FingerprintVersion { get; init; } = 1;

#if GOVERNOR_TEST_HOOKS
    public static string DefaultFolder => TestStorage.Data(Path.Combine(BrandCompatibility.LocalDataRoot, "cleanup-reviews"));
#else
    public static string DefaultFolder => Path.Combine(BrandCompatibility.LocalDataRoot, "cleanup-reviews");
#endif

    public static string PathFor(string folder, string reviewHash) => Path.Combine(folder, reviewHash.ToLowerInvariant() + ".registrations.json");

    public static void Save(string folder, string reviewHash, Dictionary<string, string> registrations)
    {
        if (Linked(Directory.CreateDirectory(folder).FullName)) throw new UnauthorizedAccessException(DataFolder.NotProtected);
        OperationFiles.Write(PathFor(folder, reviewHash), new ApplicationCleanupRegistrations
        {
            SchemaVersion = 1, ReviewHash = reviewHash, Registrations = registrations,
            FingerprintVersion = CurrentFingerprintVersion,
        });
        foreach (var old in new DirectoryInfo(folder).EnumerateFiles().Where(file => MapName.IsMatch(file.Name) && DateTime.UtcNow - file.LastWriteTimeUtc > Kept)) Delete(old.FullName);
    }

    public static (Dictionary<string, string> Registrations, int Version)? Read(string folder, string reviewHash)
    {
        try
        {
            if (Linked(folder)) return null;
            var saved = OperationFiles.Read<ApplicationCleanupRegistrations>(PathFor(folder, reviewHash));
            var known = saved.SchemaVersion == 1 && saved.FingerprintVersion is 1 or CurrentFingerprintVersion;
            var same = string.Equals(saved.ReviewHash, reviewHash, StringComparison.OrdinalIgnoreCase);
            return known && same ? (saved.Registrations, saved.FingerprintVersion) : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Text.Json.JsonException or InvalidDataException) { return null; }
    }

    public static void Remove(string folder, string reviewHash)
    {
        try { if (!Linked(folder)) Delete(PathFor(folder, reviewHash)); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void Delete(string path)
    {
        try { OperationFiles.Retire(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static bool Linked(string folder)
    {
        using var handle = NativeFiles.OpenDirectory(folder);
        return NativeFiles.Info(handle).IsLink;
    }
}

public sealed class ApplicationCleanupJournal
{
    public required int SchemaVersion { get; init; }
    public required string PreviewPath { get; init; }
    public required string ReviewHash { get; init; }
    public required ApplicationCleanupPreview Preview { get; init; }
    public required string Status { get; set; }
    public required bool RestoreStarted { get; set; }
    public string? RegistryStatus { get; set; }
    public string? FileStatus { get; set; }
    public required List<string> Errors { get; set; }
    public required DateTime UpdatedAtUtc { get; set; }
}

public sealed class ApplicationCleanup(Func<CleanupContext> currentContext,
    string[]? discoveryFileRoots = null, RegistryAddress[]? discoveryRegistryRoots = null,
    Func<CleanupExclusions>? currentExclusions = null, string? registrationsFolder = null)
{
    public LeftoverDiscoveryResult Scan(CancellationToken cancellationToken)
    {
        var context = currentContext();
        context.Verify();
        return Scan(context, cancellationToken);
    }

    public ApplicationCleanupPreview Preview(string outputPath, string[] itemIds, bool ownershipReviewed, bool acceptKeyRecreation)
    {
        if (!ownershipReviewed) throw new InvalidDataException("Review app ownership and any personal data before preparing cleanup.");
        if (itemIds.Length == 0 || itemIds.Distinct(StringComparer.Ordinal).Count() != itemIds.Length) throw new InvalidDataException("Select distinct leftover items.");
        var context = currentContext();
        context.Verify();
        var inventoryHash = context.InventoryHash;
        var version = ApplicationCleanupRegistrations.CurrentFingerprintVersion;
        var registrations = context.Registrations(version);
        var scan = Scan(context, CancellationToken.None);
        var selection = itemIds.Select(id => scan.Candidates.SingleOrDefault(item => item.ItemId == id)
            ?? throw new InvalidDataException("A selected leftover is no longer present in discovery.")).ToArray();
        foreach (var item in selection)
            if (item.Exists != true || item.Protected || item.SharedOwners.Count != 0 || !item.OwnershipComplete || item.Error is not null)
                throw new InvalidDataException("This leftover is protected, shared or has incomplete ownership evidence: " + item.Target);
        var directory = Path.GetDirectoryName(Path.GetFullPath(outputPath))!;
        var operationId = Guid.NewGuid().ToString("N");
        if (registrationsFolder is not null) operationId = operationId[..12] + ApplicationCleanupRegistrations.MappedVersion + operationId[13..];
        CleanupAuthority Authority()
        {
            Exclusions().RequireAllowed(selection);
            return VerifyContext(context.Source, context.Application.AppId, context.Authority.ProviderIdentityHash,
                (inventoryHash, (registrations, version), true), selection).Authority;
        }
        var registryTargets = selection.Where(item => item.Registry is not null).Select(item => item.Registry!).ToArray();
        var fileTargets = selection.Where(item => item.Registry is null).Select(item => item.Target).ToArray();
        CleanupPart? registry = null, files = null;
        if (registryTargets.Length != 0)
        {
            var receiptRoot =
#if GOVERNOR_TEST_HOOKS
                TestStorage.RegistryRoot ??
#endif
                "Software";
            var receipt = new RegistryAddress("CurrentUser", "Registry64",
                receiptRoot + "\\RooIndustriesOptimizationSuite.Receipt." + operationId, "key", null);
            var preview = new RegistryCleanupEngine(Authority).Preview(context.Application.AppId, context.Authority.ProviderIdentityHash, registryTargets,
                receipt, ownershipReviewed, acceptKeyRecreation);
            registry = SavePart("registry", preview);
        }
        if (fileTargets.Length != 0)
            files = SavePart("files", new FileCleanupEngine(Authority).Preview(context.Application.AppId, context.Authority.ProviderIdentityHash, fileTargets, ownershipReviewed));
        var result = new ApplicationCleanupPreview
        {
            SchemaVersion = 1, Owner = OperationOwner.Current(), OperationId = operationId, Source = context.Source,
            AppId = context.Application.AppId, DisplayName = context.Application.DisplayName, ProviderIdentityHash = context.Authority.ProviderIdentityHash,
            InventoryHash = inventoryHash, Selection = selection, Registry = registry, Files = files,
        };
        var review = System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(result, OperationFiles.Json);
        if (registrationsFolder is not null) ApplicationCleanupRegistrations.Save(registrationsFolder, OperationFiles.Hash(review), registrations);
        OperationFiles.WriteBytes(outputPath, review);
        return result;

        CleanupPart SavePart<T>(string name, T preview)
        {
            var path = Path.Combine(directory, operationId + "-" + name + "-preview.json");
            OperationFiles.Write(path, preview);
            return new(path, OperationFiles.HashFile(path), Path.Combine(directory, operationId + "-" + name + "-journal.json"));
        }
    }

    public ApplicationCleanupJournal Apply(string previewPath, string reviewHash, string journalPath)
    {
        using var lease = OperationFiles.Lock(journalPath);
        var preview = OperationFiles.Read<ApplicationCleanupPreview>(previewPath, reviewHash);
        var saved = registrationsFolder is null ? null : ApplicationCleanupRegistrations.Read(registrationsFolder, reviewHash);
        Validate(preview);
        var mapped = preview.OperationId[12] == ApplicationCleanupRegistrations.MappedVersion;
        if (string.Equals(Path.GetFullPath(previewPath), Path.GetFullPath(journalPath), StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Cleanup preview and recovery journal must be separate.");
        var journal = OperationFiles.WriteStarted<ApplicationCleanupJournal>(journalPath) ? ReadJournal(journalPath) : new ApplicationCleanupJournal
        {
            SchemaVersion = 1, PreviewPath = Path.GetFullPath(previewPath), ReviewHash = reviewHash, Preview = preview,
            Status = "prepared", RestoreStarted = false, Errors = [], UpdatedAtUtc = DateTime.UtcNow,
        };
        if (journal.ReviewHash != reviewHash) throw new InvalidDataException("The recovery journal belongs to another cleanup review.");
        if (journal.RestoreStarted || journal.Status == "applied") return journal;
        var errors = new List<string>();
        journal.Errors = [.. FileCleanupEngine.KeptLines(journal.Errors)];
        Save(journalPath, journal);
        CleanupAuthority Authority()
        {
            Exclusions().RequireAllowed(preview.Selection);
            return VerifyContext(preview.Source, preview.AppId, preview.ProviderIdentityHash,
                (preview.InventoryHash, saved, mapped), preview.Selection).Authority;
        }
        try
        {
            Authority();
            if (preview.Registry is { } registry)
            {
                journal.RegistryStatus = "applying";
                Save(journalPath, journal);
                var result = new RegistryCleanupEngine(Authority).Apply(registry.PreviewPath, registry.ReviewHash, registry.JournalPath);
                journal.RegistryStatus = result.Status;
                if (result.Status != "applied") throw new InvalidOperationException(result.Error ?? "Registry cleanup requires recovery: " + result.Status);
                Save(journalPath, journal);
            }
            if (preview.Files is { } files)
            {
                journal.FileStatus = "applying";
                Save(journalPath, journal);
                var result = new FileCleanupEngine(Authority).Apply(files.PreviewPath, files.ReviewHash, files.JournalPath);
                RecordFiles(journal, files, result, errors);
            }
        }
        catch (Exception error)
        {
            errors.Add(error.Message);
            journal.Errors = [.. FileCleanupEngine.SavedNotices(preview.Files, journal.Errors)];
        }
        Settle(journalPath, journal, errors);
        if (journal.Status == "applied" && saved is not null) ApplicationCleanupRegistrations.Remove(registrationsFolder!, reviewHash);
        return journal;
    }

    public ApplicationCleanupJournal Restore(string journalPath)
    {
        using var lease = OperationFiles.Lock(journalPath);
        var journal = ReadJournal(journalPath);
        if (journal.Status == "restored") return journal;
        var preview = journal.Preview;
        journal.Status = "restoring";
        journal.RestoreStarted = true;
        var errors = new List<string>();
        journal.Errors = [.. FileCleanupEngine.KeptLines(journal.Errors)];
        Save(journalPath, journal);
        CleanupAuthority Authority() => VerifyContext(preview.Source, preview.AppId, preview.ProviderIdentityHash).Authority;
        if (preview.Files is { } files && OperationFiles.WriteStarted<FileCleanupJournal>(files.JournalPath))
        {
            try
            {
                var result = new FileCleanupEngine(Authority).Restore(files.JournalPath);
                RecordFiles(journal, files, result, errors);
            }
            catch (Exception error)
            {
                errors.Add(error.Message);
                journal.Errors = [.. FileCleanupEngine.SavedNotices(files, journal.Errors)];
            }
            journal.Errors.InsertRange(0, errors);
            Save(journalPath, journal);
        }
        else if (journal.FileStatus is not (null or "applying"))
            errors.Add("The file recovery journal is missing.");
        if (preview.Registry is { } registry && OperationFiles.WriteStarted<RegistryCleanupJournal>(registry.JournalPath))
        {
            try
            {
                var result = new RegistryCleanupEngine(Authority).Restore(registry.JournalPath);
                journal.RegistryStatus = result.Status;
                if (result.Status is not ("restored" or "notCommitted")) errors.Add(result.Error ?? "Registry restoration needs reconciliation.");
            }
            catch (Exception error) { errors.Add(error.Message); }
        }
        else if (journal.RegistryStatus is not (null or "applying"))
            errors.Add("The registry recovery journal is missing.");
        Settle(journalPath, journal, errors);
        return journal;
    }

    private static void Settle(string path, ApplicationCleanupJournal journal, List<string> errors)
    {
        journal.Status = errors.Count != 0 ? "needsReconciliation" : journal.RestoreStarted ? "restored" : "applied";
        journal.Errors = [.. errors, .. FileCleanupEngine.KeptLines(journal.Errors).Except(errors)];
        Save(path, journal);
    }

    private static void RecordFiles(ApplicationCleanupJournal journal, CleanupPart files, FileCleanupJournal result, List<string> errors)
    {
        journal.FileStatus = result.Status;
        var incomplete = journal.RestoreStarted
            ? result.Status != "restored" && result.Entries.Any(entry => entry.Status != "pending")
            : result.Status != "applied";
        if (incomplete && journal.RestoreStarted) errors.Add("File restoration requires reconciliation: " + result.Status);
        var kept = new HashSet<string>();
        foreach (var message in result.Entries.Select(entry => entry.Error).OfType<string>())
        foreach (var line in message.Split(Environment.NewLine))
        {
            if (FileCleanupEngine.IsKept(line)) kept.Add(line);
            else if (incomplete) errors.Add(line);
        }
        journal.Errors = [.. kept];
        if (incomplete && errors.Count == 0) errors.Add("File cleanup requires recovery: " + result.Status);
        if (result.VerificationCopies is not { } copies) return;
        foreach (var id in copies.Keys)
            errors.Add(FileCleanupEngine.StoppedAt + FileCleanupEngine.VerificationPath(files.JournalPath, id) + ": Windows couldn't remove this backup check copy. Close any program using it and try again.");
    }

    private LeftoverDiscoveryResult Scan(CleanupContext context, CancellationToken cancellationToken)
    {
        var exclusions = Exclusions();
        var result = new LeftoverDiscovery(context.Application, context.Peers).Scan(cancellationToken, discoveryFileRoots, discoveryRegistryRoots);
        foreach (var candidate in result.Candidates.Where(item => !item.Protected && item.Exists == true && item.OwnershipComplete && item.Error is null))
            if (exclusions.Match(candidate) is { } reason)
            {
                candidate.Protected = true;
                candidate.Evidence.Add(reason);
            }
        return result;
    }

    private CleanupExclusionMatcher Exclusions() => new(currentExclusions?.Invoke() ?? CleanupExclusions.Empty);

    private CleanupContext VerifyContext(string source, string appId, string identityHash,
        (string Hash, (Dictionary<string, string> Registrations, int Version)? Saved, bool Mapped)? reviewed = null,
        LeftoverCandidate[]? selection = null)
    {
        var current = currentContext();
        current.Verify(restoring: reviewed is null);
        current.Authority.Verify(appId, identityHash);
        if (!string.Equals(source, current.Source, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The cleanup belongs to another removal workflow.");
        if (reviewed is { } inventory && (inventory.Saved is { } saved
                ? current.Registrations(saved.Version)
                    .Any(pair => !saved.Registrations.TryGetValue(pair.Key, out var fingerprint) || fingerprint != pair.Value)
                : inventory.Mapped || current.InventoryHash != inventory.Hash))
            throw new InvalidDataException("Installed app ownership changed after review. Scan leftovers again.");
        if (selection is not null)
        {
            var discovery = new LeftoverDiscovery(current.Application, current.Peers);
            discovery.RequireFileOwnership(selection.Where(item => item.Registry is null).Select(item => item.Target));
            discovery.RequireRegistryOwnership(selection.Where(item => item.Registry is not null));
        }
        return current;
    }

    private static void Validate(ApplicationCleanupPreview preview)
    {
        preview.Owner.Verify();
        if (preview.SchemaVersion != 1 || !Guid.TryParseExact(preview.OperationId, "N", out _) || preview.Selection.Length == 0 ||
            preview.Registry is null && preview.Files is null || preview.InventoryHash.Length != 64)
            throw new InvalidDataException("The application cleanup review is incomplete.");
    }

    private static ApplicationCleanupJournal ReadJournal(string path)
    {
        var journal = OperationFiles.Read<ApplicationCleanupJournal>(path);
        Validate(journal.Preview);
        if (journal.SchemaVersion != 1 || journal.Status is not ("prepared" or "applied" or "needsReconciliation" or "restoring" or "restored"))
            throw new InvalidDataException("Unknown application cleanup state.");
        if (!journal.RestoreStarted && journal.Status is ("restoring" or "restored")
            || journal.RestoreStarted && journal.Status is ("prepared" or "applied"))
            throw new InvalidDataException("Application cleanup recovery phase contradicts its restore state.");
        var original = OperationFiles.Read<ApplicationCleanupPreview>(journal.PreviewPath, journal.ReviewHash);
        if (System.Text.Json.JsonSerializer.Serialize(original, OperationFiles.Json) != System.Text.Json.JsonSerializer.Serialize(journal.Preview, OperationFiles.Json))
            throw new InvalidDataException("The cleanup journal changed its reviewed operation binding.");
        return journal;
    }

    private static void Save(string path, ApplicationCleanupJournal journal) { journal.UpdatedAtUtc = DateTime.UtcNow; OperationFiles.Write(path, journal); }
}
