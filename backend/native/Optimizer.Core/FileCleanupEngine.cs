#nullable enable
using System.ComponentModel;
using System.Text.Json;

namespace RooIndustries.Optimizer;

public sealed class FileCleanupEngine(Func<CleanupAuthority> currentAuthority)
{
    public const string ChangedAfterReview = "A file changed after review: ";
    public const string RecheckFailed = "Couldn't check a reviewed file again, so it stays: ";
    public const string KeptAtRestore = "New or changed data at ";
    public const string StoppedAt = "Stopped at ";
    public const string StillHeld = "Another program still has it open, so it can't be put back yet. Close that program, then Restore this cleanup again.";
#if GOVERNOR_TEST_HOOKS
    internal static Action<string>? BackingUp { get; set; }
    internal static Action<bool>? DeletingBackup { get; set; }
    internal static bool InterruptAfterDeleteIntent { get; set; }
    internal static Action<string>? Verifying { get; set; }
#endif
    public FileCleanupPreview Preview(string appId, string providerIdentityHash, string[] roots, bool ownershipReviewed)
    {
        currentAuthority().Verify(appId, providerIdentityHash);
        if (!ownershipReviewed) throw new InvalidDataException("File ownership must be reviewed before creating a cleanup plan.");
        roots = roots.Select(FileLease.NormalizePath).ToArray();
        ValidateRoots(roots);
        var files = CaptureTree(roots);
        return new()
        {
            SchemaVersion = 1, OperationId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
            AppId = appId, ProviderIdentityHash = providerIdentityHash, Roots = roots, Files = files,
        };
    }

    public FileCleanupJournal Apply(string previewPath, string reviewHash, string journalPath)
    {
        var preview = OperationFiles.Read<FileCleanupPreview>(previewPath, reviewHash);
        ValidatePreview(preview);
        currentAuthority().Verify(preview.AppId, preview.ProviderIdentityHash);
        var directory = Path.GetDirectoryName(Path.GetFullPath(journalPath))!;
        if (preview.Roots.Any(root => Within(directory, root)) || string.Equals(Path.GetFullPath(previewPath), Path.GetFullPath(journalPath), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Recovery files and the journal must stay outside deletion targets and reviewed inputs.");
        using var lease = OperationFiles.Lock(journalPath);
        var saved = OperationFiles.WriteStarted<FileCleanupJournal>(journalPath) ? ReadJournal(journalPath, reviewHash) : null;
        if (saved is not null) RetireVerificationCopies(journalPath, saved);
        if (saved?.Status is "applied" or "restored")
        {
            if (saved.Status == "applied") Settle(saved);
            Save(journalPath, saved);
            return saved;
        }
        var resuming = saved?.Entries.Any(entry => entry.Status is "deleteIntent" or "deleted") == true;
        if (saved is not null && (resuming ? saved.Entries.Any(entry => entry.Status is not ("backedUp" or "deleteIntent" or "deleted")) : !DropBackups(journalPath, saved)))
        {
            Save(journalPath, saved);
            return saved;
        }
        var kept = resuming ? null : saved?.Entries.Where(entry => entry.Error is not null).ToDictionary(entry => entry.Original.Path, entry => entry.Error);
        var journal = resuming ? saved! : new FileCleanupJournal
        {
            SchemaVersion = 1, Preview = preview, PreviewPath = Path.GetFullPath(previewPath), ReviewHash = reviewHash,
            VerificationCopies = saved?.VerificationCopies,
            Status = "preparing", UpdatedAtUtc = DateTime.UtcNow,
            Entries = preview.Files.Select(file => new FileBackupEntry
            {
                Original = file, BackupPath = Path.Combine(directory, "file-backup-" + Guid.NewGuid().ToString("N")), Status = "pending",
                Error = kept?.GetValueOrDefault(file.Path),
            }).ToList(),
        };
        var held = new Dictionary<string, FileLease>(StringComparer.OrdinalIgnoreCase);
        FileBackupEntry? at = null;
        FileBackupEntry? savingIntent = null;
        void Commit() { at = null; Save(journalPath, journal); }
        try
        {
            if (resuming) Reopen(journal, held);
            else foreach (var file in preview.Files)
            {
                var source = Recheck(file.Path, () => FileLease.Open(file.Path, writable: !file.Directory));
                held.Add(file.Path, source);
                if (!Recheck(file.Path, () => MatchesReview(preview, file, source))) throw new InvalidDataException(ChangedAfterReview + file.Path);
            }
            Commit();
            foreach (var entry in journal.Entries.Where(entry => entry.Status == "pending"))
            {
                at = entry;
                void SaveBackup() { Commit(); at = entry; }
                var source = held[entry.Original.Path];
#if GOVERNOR_TEST_HOOKS
                BackingUp?.Invoke(entry.BackupPath);
#endif
                try
                {
                    source.Backup(entry.BackupPath, identity => { entry.BackupIdentity = identity; SaveBackup(); });
                    entry.BackupHash = OperationFiles.HashFile(entry.BackupPath);
                }
                catch (Exception error) when (at is not null && (error is IOException or UnauthorizedAccessException ||
                    error is Win32Exception && entry.BackupIdentity is null))
                {
                    throw new IOException(StoppedAt + entry.BackupPath + ": " + Plain(error), error);
                }
                VerifyBackup(entry, journalPath, journal, SaveBackup);
                if (!entry.Original.SameObjectAndContent(source.Capture())) throw new InvalidDataException(ChangedAfterReview + entry.Original.Path);
                entry.Status = "backedUp";
                Commit();
            }
            currentAuthority().Verify(preview.AppId, preview.ProviderIdentityHash);
            journal.Status = "deleting";
            Commit();
            foreach (var entry in journal.Entries.Where(entry => entry.Status != "deleted").OrderByDescending(entry => Depth(entry.Original.Path)))
            {
                at = entry;
                var source = held[entry.Original.Path];
                if (entry.Original.Directory)
                {
                    source.Dispose(); held.Remove(entry.Original.Path);
                    source = Recheck(entry.Original.Path, () => FileLease.Open(entry.Original.Path, writable: true));
                    held.Add(entry.Original.Path, source);
                    if (Recheck(entry.Original.Path, source.Capture).Identity != entry.Original.Identity) throw new InvalidDataException(ChangedAfterReview + entry.Original.Path);
                    if (Recheck(entry.Original.Path, source.Children).Length != 0)
                    {
                        source.Dispose(); held.Remove(entry.Original.Path);
                        var open = journal.Entries.FirstOrDefault(child => child.Status == "deleted" && string.Equals(Path.GetDirectoryName(child.Original.Path), entry.Original.Path, StringComparison.OrdinalIgnoreCase) &&
                            Recheck(child.Original.Path, () => StillPending(child.Original.Path)));
                        throw open is null ? new InvalidDataException(ChangedAfterReview + entry.Original.Path) : DeletePending(open.Original.Path);
                    }
                }
                using var backup = OperationFiles.HoldBackup(entry.BackupPath, entry.BackupHash);
                if (entry.Status != "deleteIntent")
                {
                    savingIntent = entry;
                    entry.Status = "deleteIntent";
                    Commit();
                    savingIntent = null;
                    at = entry;
                }
#if GOVERNOR_TEST_HOOKS
                if (InterruptAfterDeleteIntent)
                {
                    InterruptAfterDeleteIntent = false;
                    throw new IOException("Interrupted after saving the delete intent.");
                }
#endif
                DeleteAndVerify(source);
                held.Remove(entry.Original.Path);
                entry.Status = "deleted";
                Commit();
            }
            Settle(journal);
            Commit();
        }
        catch (Exception error)
        {
            if (savingIntent is not null) savingIntent.Status = "backedUp";
            journal.Status = "needsReconciliation";
            var active = at ?? savingIntent ?? journal.Entries.FirstOrDefault(entry => entry.Status is "deleteIntent" or "pending") ?? journal.Entries.First();
            var reason = at is null ? error.Message : Named(at, error);
            foreach (var entry in journal.Entries) entry.Error = WithKept(entry, entry == active ? reason : null);
            if (savingIntent is null) DropBackups(journalPath, journal, held);
            Save(journalPath, journal);
        }
        finally { foreach (var source in held.Values) source.Dispose(); }
        return journal;
    }

    public FileCleanupJournal Restore(string journalPath)
    {
        using var lease = OperationFiles.Lock(journalPath);
        var journal = ReadJournal(journalPath);
        currentAuthority().Verify(journal.Preview.AppId, journal.Preview.ProviderIdentityHash);
        var preparing = Preparing(journal.Entries);
        var retirementOnly = journal.Status == "restored" && (journal.VerificationCopies is not null || preparing);
        var retired = RetireVerificationCopies(journalPath, journal);
        if (retirementOnly)
        {
            if (retired) Save(journalPath, journal);
            return journal;
        }
        if (preparing)
        {
            var started = retired || journal.VerificationCopies is not null ||
                journal.Entries.Any(entry => entry.Status != "pending" || entry.BackupIdentity is not null || entry.BackupHash is not null ||
                    NativeFiles.Probe(entry.BackupPath) != NativeFiles.Presence.Missing);
            var complete = DropBackups(journalPath, journal, restoring: true);
            if (complete && !started) return journal;
            journal.Status = complete && journal.VerificationCopies is null ? "restored" : "needsReconciliation";
            Save(journalPath, journal);
            return journal;
        }
        var conflicts = !DropBackups(journalPath, journal, restoring: true);
        var directories = new Dictionary<string, FileIdentity>(StringComparer.OrdinalIgnoreCase);
        var emptied = ParentsOfDeletedEntries(journal);
        var parents = journal.Entries.Where(entry => entry.Original.Directory)
            .ToDictionary(entry => entry.Original.Path, StringComparer.OrdinalIgnoreCase);
        var saving = false;
        void Commit() { saving = true; Save(journalPath, journal); saving = false; }
        foreach (var entry in journal.Entries.Where(entry => entry.Status is "deleted" or "deleteIntent" or "restoreIntent" or "restored").OrderBy(entry => Depth(entry.Original.Path)))
        {
            try
            {
                RequireBackup(entry);
                var parent = Path.GetDirectoryName(entry.Original.Path)!;
                var folder = parents.GetValueOrDefault(parent);
                var expectedParent = folder?.RestoredIdentity ?? folder?.Original.Identity;
                if (entry.RestoreStagingPath is { } reserved && entry.RestoredIdentity is null)
                    RetireReservation(reserved, expectedParent, allowDirectory: false);
                var existing = OpenOriginal(entry.Original.Path);
                if (existing is not null)
                {
                    using (existing)
                    {
                        var current = existing.Capture();
                        var surviving = SurvivingDirectory(entry);
                        var unfinishedDirectory = entry.Original.Directory && !entry.DirectoryMetadataRestored &&
                            (surviving ? emptied.Contains(entry.Original.Path) : entry.RestoredIdentity == current.Identity);
                        if (current.Attributes != entry.Original.Attributes && current.Attributes == InterruptedAttributes(entry) &&
                            current.Identity == (entry.Status == "deleteIntent" ? entry.Original.Identity : entry.RestoredIdentity) &&
                            Matches(entry.Original, current with { Attributes = entry.Original.Attributes }, unfinishedDirectory))
                        {
                            existing.RestoreAttributeFlags(entry.Original);
                            current = existing.Capture();
                        }
                        if (surviving && current.Identity != entry.Original.Identity ||
                            !Matches(entry.Original, current, unfinishedDirectory))
                        {
                            var kept = KeptBackup(entry.Original.Path);
                            if (entry.Status != "deleteIntent" || current.Identity != entry.Original.Identity || current.Attributes != entry.Original.Attributes)
                                throw new InvalidDataException(kept);
                            entry.Status = "backedUp";
                            entry.Error = WithKept(entry, kept);
                            continue;
                        }
                        if (!entry.Original.Directory && (entry.RestoredIdentity is null || entry.RestoredIdentity == current.Identity)) entry.RestoreStagingPath = null;
                        if (unfinishedDirectory || entry.Original.Directory && entry.Status == "restoreIntent" && entry.RestoredIdentity is null)
                        {
                            entry.RestoredIdentity = current.Identity;
                            directories.Add(entry.Original.Path, current.Identity);
                        }
                    }
                    entry.Status = "restored";
                    entry.Error = WithKept(entry);
                    Commit();
                    continue;
                }
                emptied.Add(parent);
                entry.Status = "restoreIntent";
                Commit();
                if (entry.Original.Directory)
                {
                    using var restored = FileLease.Create(entry.Original.Path, true, expectedParent);
                    restored.RestoreData(entry.BackupPath, entry.Original);
                    var snapshot = restored.Capture();
                    if (!entry.Original.SameRestorableData(snapshot)) throw new InvalidDataException("Restored directory data or permissions differ from the backup.");
                    directories.Add(entry.Original.Path, snapshot.Identity);
                    entry.RestoredIdentity = snapshot.Identity;
                    entry.DirectoryMetadataRestored = false;
                    Commit();
                }
                else RestoreFile(entry, expectedParent, Commit);
                entry.Status = "restored";
                entry.Error = WithKept(entry);
                Commit();
            }
            catch (Exception error) when (!saving)
            {
                var reason = NativeFiles.Pending(error) ? new InvalidDataException(StillHeld, error) : error;
                entry.Error = WithKept(entry, Named(entry, reason));
                conflicts = true;
                Save(journalPath, journal);
            }
        }
        foreach (var (path, entry) in parents)
            if (entry.Status == "backedUp" && emptied.Contains(path) && !entry.DirectoryMetadataRestored)
                directories.Add(path, entry.Original.Identity);
        foreach (var entry in journal.Entries.Where(entry => directories.ContainsKey(entry.Original.Path)).OrderByDescending(entry => Depth(entry.Original.Path)))
        {
            try
            {
                var path = entry.Original.Path;
                var children = journal.Entries.Where(child => string.Equals(Path.GetDirectoryName(child.Original.Path), path, StringComparison.OrdinalIgnoreCase)).ToArray();
                var untouched = entry.Status == "backedUp";
                var changed = untouched ? children.FirstOrDefault(child => child.Status == "backedUp" && !Unchanged(child.Original)) : null;
                using (var directory = FileLease.OpenForRestore(path))
                {
                    var current = directory.Capture();
                    if (current.Identity != directories[path])
                        throw new InvalidDataException(KeptBackup(path));
                    if (changed is not null || !Matches(entry.Original, current, childrenChanged: true) ||
                        !directory.Children().SequenceEqual(children.Select(child => child.Original.Path).Order(StringComparer.OrdinalIgnoreCase), StringComparer.OrdinalIgnoreCase))
                    {
                        if (!untouched) throw new InvalidDataException("Directory contents changed during restoration; metadata was left unchanged.");
                        entry.Error = WithKept(entry, KeptAtRestore + (changed?.Original.Path ?? path) +
                            " was kept, and the folder metadata was left unchanged.");
                        continue;
                    }
                    if (journal.Entries.Any(child => child.Original.Path != path && Within(child.Original.Path, path) &&
                        !(untouched && child.Status == "backedUp") && !Restored(child)))
                        throw new InvalidDataException("A directory still has unresolved child data; its metadata was left unchanged.");
                    directory.RestoreMetadata(entry.Original);
                }
                using (var restored = FileLease.Open(entry.Original.Path))
                {
                    var snapshot = restored.Capture();
                    if (snapshot.Identity != directories[entry.Original.Path] || !entry.Original.SameRestorableData(snapshot)) throw new InvalidDataException("Restored directory metadata differs from the backup.");
                }
                entry.DirectoryMetadataRestored = true;
                entry.Error = WithKept(entry);
            }
            catch (Exception error)
            {
                entry.Error = WithKept(entry, Named(entry, error));
                conflicts = true;
            }
        }
        journal.Status = conflicts ? "needsReconciliation" : "restored";
        Save(journalPath, journal);
        return journal;
    }

    private static bool Restored(FileBackupEntry entry) =>
        entry.Status == "restored" && entry.Error == WithKept(entry);

    private static string KeptBackup(string path) => KeptAtRestore + path + " was kept, and its backup stays for recovery.";

    private static void RequireBackup(FileBackupEntry entry)
    {
        if (entry.BackupHash is null || OperationFiles.HashFile(entry.BackupPath) != entry.BackupHash) throw new InvalidDataException("The file backup is missing or changed.");
    }

    private static FileLease? OpenOriginal(string path)
    {
        try { return FileLease.Open(path); }
        catch (Win32Exception error) when (NativeFiles.Missing(error)) { return null; }
    }

    private static bool NonOrdinary(InvalidDataException error) =>
        error.Message == "Reparse, encrypted, compressed, sparse or offline files require a separate recovery contract.";

    private static FileLease? ReopenForRetirement(FileBackupEntry entry)
    {
        try { return OpenOriginal(entry.Original.Path); }
        catch (InvalidDataException error) when (entry.Status == "backedUp" && NonOrdinary(error)) { return null; }
    }

    private static bool Unchanged(FileSnapshot file)
    {
        try
        {
            using var current = OpenOriginal(file.Path);
            return current is not null && file.SameObjectAndContent(current.Capture());
        }
        catch (InvalidDataException error) when (NonOrdinary(error)) { return false; }
    }

    private static bool MatchesReview(FileCleanupPreview preview, FileSnapshot file, FileLease? source)
    {
        if (source is null || !file.SameObjectAndContent(source.Capture())) return false;
        if (!file.Directory) return true;
        var expected = preview.Files.Where(child => string.Equals(Path.GetDirectoryName(child.Path), file.Path, StringComparison.OrdinalIgnoreCase))
            .Select(child => child.Path).Order(StringComparer.OrdinalIgnoreCase);
        return source.Children().SequenceEqual(expected, StringComparer.OrdinalIgnoreCase);
    }

    private static bool SurvivingDirectory(FileBackupEntry entry) =>
        entry.Original.Directory && (entry.Status == "deleteIntent" ||
            entry.Status == "restored" && entry.RestoredIdentity == entry.Original.Identity);

    private static HashSet<string?> ParentsOfDeletedEntries(FileCleanupJournal journal) =>
        journal.Entries
            .Where(entry => entry.Status switch
            {
                "deleted" or "restoreIntent" => true,
                "restored" => entry.RestoredIdentity is not null && !SurvivingDirectory(entry),
                _ => false
            })
            .Select(entry => Path.GetDirectoryName(entry.Original.Path))
            .ToHashSet(StringComparer.OrdinalIgnoreCase);

    private static bool Matches(FileSnapshot original, FileSnapshot current, bool childrenChanged) =>
        original.SameRestorableData(original.Directory && childrenChanged ? current with { LastWriteTime = original.LastWriteTime } : current);

    private static void Reopen(FileCleanupJournal journal, Dictionary<string, FileLease> held)
    {
        var emptied = ParentsOfDeletedEntries(journal);
        foreach (var entry in journal.Entries.Where(entry => entry.Status != "deleted").OrderByDescending(entry => Depth(entry.Original.Path)))
        {
            bool changed;
            try
            {
                FileLease source;
                try { source = FileLease.Open(entry.Original.Path, writable: !entry.Original.Directory); }
                catch (Win32Exception error) when (entry.Status == "deleteIntent" && NativeFiles.Missing(error))
                {
                    entry.Status = "deleted";
                    emptied.Add(Path.GetDirectoryName(entry.Original.Path));
                    continue;
                }
                held.Add(entry.Original.Path, source);
                var current = source.Capture();
                changed = current.Identity != entry.Original.Identity || entry.BackupHash is null || OperationFiles.HashFile(entry.BackupPath) != entry.BackupHash ||
                    !Matches(entry.Original, current, emptied.Contains(entry.Original.Path));
            }
            catch (Win32Exception error) when (entry.Status == "deleteIntent" && NativeFiles.Pending(error)) { throw DeletePending(entry.Original.Path); }
            catch (Exception error) { throw Unreadable(entry.Original.Path, error); }
            if (changed) throw new InvalidDataException(ChangedAfterReview + entry.Original.Path);
        }
    }

    private static T Recheck<T>(string path, Func<T> read)
    {
        try { return read(); }
        catch (Exception error) { throw Unreadable(path, error); }
    }

    private static InvalidDataException Unreadable(string path, Exception error) => new(RecheckFailed + path + ": " + Plain(error), error);
    internal static string Plain(Exception error) => error is Win32Exception win32 ? new Win32Exception(win32.NativeErrorCode).Message : error.Message;

    private static string Named(FileBackupEntry entry, Exception error) =>
        new[] { ChangedAfterReview, RecheckFailed, KeptAtRestore, StoppedAt }.Any(prefix => error.Message.StartsWith(prefix, StringComparison.Ordinal)) ? error.Message : StoppedAt + entry.Original.Path + ": " + Plain(error);

    private static bool Preparing(IEnumerable<FileBackupEntry> entries) =>
        entries.All(entry => entry.Status is "pending" or "backedUp" or "retiring");

    private const string KeptBackupSuffix = " was kept.";
    private static string KeptNotice(FileBackupEntry entry) => KeptAtRestore + entry.BackupPath + KeptBackupSuffix;

    internal static bool IsKept(string line) => line.StartsWith(KeptAtRestore, StringComparison.Ordinal);

    internal static IEnumerable<string> KeptLines(IEnumerable<string?> messages) =>
        messages.OfType<string>().SelectMany(message => message.Split(Environment.NewLine)).Where(IsKept).Distinct();

    internal static IEnumerable<string> SavedNotices(CleanupPart? files, IEnumerable<string?> previous)
    {
        try
        {
            if (files is null || !OperationFiles.Published(files.JournalPath)) return KeptLines(previous);
            var journal = ReadJournal(files.JournalPath, files.ReviewHash);
            return KeptLines(journal.Entries.Select(entry => entry.Error));
        }
        catch (Exception error) when (error is Win32Exception or IOException or UnauthorizedAccessException or InvalidDataException or JsonException)
        {
            return KeptLines(previous);
        }
    }

    private static string? WithKept(FileBackupEntry entry, string? error = null)
    {
        if (entry.Error is null) return error;
        var current = KeptNotice(entry);
        var prefix = KeptAtRestore + Path.Combine(Path.GetDirectoryName(entry.BackupPath)!, "file-backup-");
        var previous = KeptLines([entry.Error]).Where(line => line != current &&
            line.StartsWith(prefix, StringComparison.Ordinal) && line.EndsWith(KeptBackupSuffix, StringComparison.Ordinal));
        var text = string.Join(Environment.NewLine, error is null ? previous : previous.Append(error));
        return text.Length == 0 ? null : text;
    }

    private static bool DropBackups(string journalPath, FileCleanupJournal journal, Dictionary<string, FileLease>? held = null, bool restoring = false)
    {
        IEnumerable<FileBackupEntry> entries = journal.Entries;
        if (!Preparing(entries))
        {
            if (!restoring) return false;
            if (!entries.Any(entry => entry.Status is "backedUp" or "retiring")) return true;
            entries = entries.GroupBy(entry => journal.Preview.Roots.First(root => Within(entry.Original.Path, root)))
                .Where(Preparing).SelectMany(group => group);
        }
        var complete = true;
        foreach (var entry in entries) complete &= Retire(entry);
        if (!complete) journal.Status = "needsReconciliation";
        return complete;

        bool Retire(FileBackupEntry entry)
        {
            var retiring = entry.Status == "retiring";
            if (retiring && NativeFiles.Probe(entry.BackupPath) == NativeFiles.Presence.Missing)
            {
                Retired(entry);
                return true;
            }

            var original = entry.Original;
            var verify = entry.Status == "backedUp" || entry.BackupHash is not null;
            FileLease? reopened = null;
            try
            {
                try
                {
                    var source = held?.GetValueOrDefault(original.Path);
                    if (verify && source is null) reopened = ReopenForRetirement(entry);
                    if (verify && !MatchesReview(journal.Preview, original, source ?? reopened))
                    {
                        if (entry.Status == "pending") throw new InvalidDataException(ChangedAfterReview + original.Path);
                        RequireBackup(entry);
                        entry.Status = "backedUp";
                        entry.Error = WithKept(entry, restoring ? KeptBackup(original.Path) : ChangedAfterReview + original.Path);
                        return restoring;
                    }
                }
                catch (Exception error) when (error is Win32Exception or IOException or InvalidDataException or UnauthorizedAccessException)
                {
                    if (entry.Status == "pending") entry.Status = "retiring";
                    entry.Error = WithKept(entry, Named(entry, error));
                    return false;
                }

                if (entry.Status == "backedUp")
                {
                    entry.Status = "retiring";
                    Save(journalPath, journal);
                }

                try
                {
#if GOVERNOR_TEST_HOOKS
                    DeletingBackup?.Invoke(false);
#endif
                    if (!FileLease.DeleteBackup(entry.BackupPath, entry.BackupIdentity, entry.BackupHash))
                    {
                        entry.Status = entry.BackupHash is null ? "pending" : "backedUp";
                        var notice = KeptNotice(entry);
                        entry.Error = held is not null && entry.Error is not null ? entry.Error + Environment.NewLine + notice : WithKept(entry, notice);
                        return true;
                    }
#if GOVERNOR_TEST_HOOKS
                    DeletingBackup?.Invoke(true);
#endif
                }
                catch (Exception error) when (error is Win32Exception or IOException or InvalidDataException or UnauthorizedAccessException)
                {
                    var reason = StoppedAt + entry.BackupPath + ": " + Plain(error);
                    entry.Error = !retiring && entry.Error is not null ? entry.Error + Environment.NewLine + reason : WithKept(entry, reason);
                    entry.Status = "retiring";
                    return false;
                }
                Retired(entry, held is not null && !retiring);
                return true;
            }
            finally { reopened?.Dispose(); }
        }
    }

    private static void Retired(FileBackupEntry entry, bool keepError = false)
    {
        if (!keepError) entry.Error = WithKept(entry);
        entry.BackupIdentity = null;
        entry.BackupHash = null;
        entry.Status = "pending";
    }

    private static bool StillPending(string path)
    {
        try { FileLease.Open(path).Dispose(); return false; }
        catch (Win32Exception error) when (NativeFiles.Missing(error)) { return false; }
        catch (Win32Exception error) when (NativeFiles.Pending(error)) { return true; }
    }

    internal static InvalidDataException DeletePending(string path) => new(StoppedAt + path + ": " + new Win32Exception(32).Message);

    internal static void DeleteAndVerify(FileLease source)
    {
        bool immediate;
        using (source) immediate = source.MarkDelete();
        if (!immediate) VerifyDeleted(source.Path);
    }

    private static void VerifyDeleted(string path)
    {
        try { FileLease.Open(path).Dispose(); }
        catch (Win32Exception error) when (NativeFiles.Missing(error)) { return; }
        catch (Win32Exception error) when (NativeFiles.Pending(error)) { throw DeletePending(path); }
        throw new InvalidDataException(StoppedAt + path + ": Data exists again. It will not be removed again.");
    }

    private static void Settle(FileCleanupJournal journal)
    {
        journal.Status = "applied";
        foreach (var entry in journal.Entries)
        {
            try { VerifyDeleted(entry.Original.Path); entry.Error = WithKept(entry); }
            catch (Exception error)
            {
                entry.Error = WithKept(entry, Named(entry, error));
                journal.Status = "needsReconciliation";
            }
        }
    }

    private static FileLease? OpenReservation(string path, FileIdentity? expectedParent)
    {
        try { return FileLease.OpenForRestore(path, expectedParent); }
        catch (Win32Exception error) when (NativeFiles.Missing(error)) { return null; }
    }

    private static void RetireReservation(string path, FileIdentity? expectedParent, bool allowDirectory)
    {
        using var reserved = OpenReservation(path, expectedParent);
        if (reserved is not null && reserved.EmptyReservation(allowDirectory)) DeleteAndVerify(reserved);
    }

    private static void RestoreFile(FileBackupEntry entry, FileIdentity? expectedParent, Action commit)
    {
        FileLease? staging = null, keeper = null;
        FileIdentity placed;
        var created = false;
        var renamed = false;
        try
        {
            try
            {
                if (entry.RestoreStagingPath is not null && entry.RestoredIdentity is not null)
                {
                    staging = OpenReservation(entry.RestoreStagingPath, expectedParent);
                    if (staging is not null && staging.Identity() != entry.RestoredIdentity)
                    {
                        staging.Dispose();
                        staging = null;
                    }
                    if (staging is not null && !entry.Original.SameRestorableData(staging.Capture()))
                    {
                        DeleteAndVerify(staging);
                        staging = null;
                    }
                }
                if (staging is null)
                {
                    entry.RestoreStagingPath = Path.Combine(Path.GetDirectoryName(entry.Original.Path)!, BrandCompatibility.RestorePrefix + Guid.NewGuid().ToString("N"));
                    entry.RestoredIdentity = null;
                    commit();
                    staging = FileLease.CreateProtected(entry.RestoreStagingPath, false, expectedParent);
                    created = true;
                    entry.RestoredIdentity = staging.Identity();
                    commit();
                    staging.RestoreStreams(entry.BackupPath);
                }
                using (PrivilegeScope.FilePolicy()) keeper = FileLease.OpenAttributes(staging.Path);
                if (created) staging.RestoreMetadata(entry.Original);
                var snapshot = staging.Capture();
                if (!entry.Original.SameRestorableData(snapshot)) throw new InvalidDataException("An unfinished restore file needs review before retrying.");
                placed = snapshot.Identity;
                if (keeper.Identity() != placed) throw new InvalidDataException("The restore file changed before publication.");
                staging.RenameToSibling(Path.GetFileName(entry.Original.Path));
                renamed = true;
            }
            finally
            {
                if (created && !renamed)
                {
                    keeper?.Dispose();
                    DeleteAndVerify(staging!);
                }
                else staging?.Dispose();
            }
            keeper.RestoreAttributes(entry.Original);
        }
        finally { keeper?.Dispose(); }
        VerifyRestored(entry, placed);
        entry.RestoreStagingPath = null;
    }

    private static FileSnapshot VerifyRestored(FileBackupEntry entry, FileIdentity placed)
    {
        using var restored = FileLease.Open(entry.Original.Path);
        var current = restored.Capture();
        if (current.Identity != placed || !entry.Original.SameRestorableData(current)) throw new InvalidDataException("Restored file data or permissions differ from the backup.");
        return current;
    }

    internal static string VerificationPath(string journalPath, Guid id) => Path.ChangeExtension(journalPath, null) + "-verify-" + id.ToString("N");

    private static bool RetireVerificationCopies(string journalPath, FileCleanupJournal journal)
    {
        if (journal.VerificationCopies is not { } copies) return false;
        var count = copies.Count;
        foreach (var (id, identity) in copies.ToArray())
        {
            var path = VerificationPath(journalPath, id);
            try
            {
                using var policy = PrivilegeScope.FilePolicy();
                if (identity is null) RetireReservation(path, null, allowDirectory: true);
                else
                {
                    FileIdentity current;
                    try { current = FileLease.IdentityOf(path); }
                    catch (Win32Exception error) when (NativeFiles.Missing(error))
                    {
                        copies.Remove(id);
                        continue;
                    }
                    if (current == identity) FileLease.DeleteTree(path, identity);
                }
                copies.Remove(id);
            }
            catch (Exception error) when (error is Win32Exception or IOException or InvalidDataException or UnauthorizedAccessException) { continue; }
        }
        if (copies.Count == 0) journal.VerificationCopies = null;
        return copies.Count != count;
    }

    private static void VerifyBackup(FileBackupEntry entry, string journalPath, FileCleanupJournal journal, Action commit)
    {
        var id = Guid.NewGuid();
        var path = VerificationPath(journalPath, id);
        (journal.VerificationCopies ??= []).Add(id, null);
        commit();
        using var restored = Written(path, () => FileLease.CreateProtected(path, entry.Original.Directory));
        try
        {
            journal.VerificationCopies[id] = restored.Identity();
            commit();
            Written(path, () => { restored.RestoreData(entry.BackupPath, entry.Original); return restored; });
#if GOVERNOR_TEST_HOOKS
            Verifying?.Invoke(path);
#endif
            var readback = restored.Capture();
            var differences = entry.Original.Differences(readback);
            if (differences.Length != 0) throw new InvalidDataException("Backup verification differs in " + string.Join(", ", differences) + ".");
        }
        finally
        {
            try
            {
                restored.Protect();
#if GOVERNOR_TEST_HOOKS
                Verifying?.Invoke(path);
#endif
            }
            finally
            {
                restored.DeleteTree();
                if (journal.VerificationCopies is { } copies && copies.Remove(id) && copies.Count == 0) journal.VerificationCopies = null;
            }
        }
    }

    private static T Written<T>(string path, Func<T> write)
    {
        try { return write(); }
        catch (Exception error) when (error is Win32Exception or IOException or UnauthorizedAccessException) { throw new IOException("Windows could not write " + path + ": " + error.Message, error); }
    }

    private static FileSnapshot[] CaptureTree(string[] roots)
    {
        var files = new List<FileSnapshot>();
        var pending = new Queue<string>(roots);
        while (pending.TryDequeue(out var path))
        {
            if (files.Count >= 100000 || Depth(path) > 128) throw new InvalidDataException("File cleanup review exceeded its entry or depth limit.");
            using var source = FileLease.Open(path);
            var snapshot = source.Capture();
            files.Add(snapshot);
            if (snapshot.Directory) foreach (var child in source.Children()) pending.Enqueue(child);
        }
        if (files.Select(file => file.Identity).Distinct().Count() != files.Count) throw new InvalidDataException("File selections alias the same underlying objects.");
        return files.OrderBy(file => Depth(file.Path)).ThenBy(file => file.Path, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    private static FileCleanupJournal ReadJournal(string path, string? expectedReviewHash = null)
    {
        var journal = OperationFiles.Read<FileCleanupJournal>(path);
        ValidatePreview(journal.Preview);
        if (journal.SchemaVersion is not (1 or 2)) throw new InvalidDataException("The file journal uses an unsupported version.");
        if (expectedReviewHash is not null && journal.ReviewHash != expectedReviewHash) throw new InvalidDataException("The file journal belongs to another review.");
        var original = OperationFiles.Read<FileCleanupPreview>(journal.PreviewPath, journal.ReviewHash);
        if (JsonSerializer.Serialize(original, OperationFiles.Json) != JsonSerializer.Serialize(journal.Preview, OperationFiles.Json) || journal.Entries.Count != original.Files.Length)
            throw new InvalidDataException("The recovery journal does not match the reviewed files.");
        var directory = Path.GetDirectoryName(Path.GetFullPath(path));
        var reviewedFiles = original.Files.ToDictionary(file => file.Path, StringComparer.Ordinal);
        foreach (var entry in journal.Entries)
        {
            if (entry.Status is not ("pending" or "backedUp" or "retiring" or "deleteIntent" or "deleted" or "restoreIntent" or "restored"))
                throw new InvalidDataException("Unknown file recovery state.");
            if (!reviewedFiles.Remove(entry.Original.Path, out var reviewed) || JsonSerializer.Serialize(reviewed, OperationFiles.Json) != JsonSerializer.Serialize(entry.Original, OperationFiles.Json))
                throw new InvalidDataException("A recovery entry changed its original file binding.");
            var name = Path.GetFileName(entry.BackupPath);
            if (!string.Equals(Path.GetDirectoryName(entry.BackupPath), directory, StringComparison.OrdinalIgnoreCase) ||
                !name.StartsWith("file-backup-", StringComparison.Ordinal) || !Guid.TryParseExact(name["file-backup-".Length..], "N", out _))
                throw new InvalidDataException("The backup path is outside its cleanup journal folder.");
            if (original.Roots.Any(root => Within(entry.BackupPath, root))) throw new InvalidDataException("Backup data overlaps a deletion target.");
            if (entry.RestoreStagingPath is { } stage)
            {
                var leaf = Path.GetFileName(stage);
                var prefix = leaf.StartsWith(BrandCompatibility.LegacyRestorePrefix, StringComparison.Ordinal) ? BrandCompatibility.LegacyRestorePrefix : BrandCompatibility.RestorePrefix;
                if (entry.Original.Directory || !string.Equals(Path.GetDirectoryName(stage), Path.GetDirectoryName(entry.Original.Path), StringComparison.OrdinalIgnoreCase) ||
                    !BrandCompatibility.IsRestoreStage(leaf) || !Guid.TryParseExact(leaf.AsSpan(prefix.Length), "N", out _))
                    throw new InvalidDataException("Restore staging path is outside its bound destination parent.");
            }
        }
        return journal;
    }

    private static void ValidatePreview(FileCleanupPreview preview)
    {
        if (preview.SchemaVersion != 1 || !Guid.TryParseExact(preview.OperationId, "N", out _) || preview.ProviderIdentityHash is not { Length: 64 } ||
            string.IsNullOrWhiteSpace(preview.AppId) || preview.Files is not { Length: > 0 }) throw new InvalidDataException("The file cleanup review is incomplete.");
        preview.Owner.Verify();
        ValidateRoots(preview.Roots);
        if (preview.Files.Select(file => file.Path).Distinct(StringComparer.OrdinalIgnoreCase).Count() != preview.Files.Length) throw new InvalidDataException("Duplicate reviewed file path.");
        foreach (var file in preview.Files)
        {
            if (FileLease.NormalizePath(file.Path) != file.Path || !preview.Roots.Any(root => Within(file.Path, root)) || file.SecurityCoverage != 7 || file.Security is not { Length: > 0 } || file.Identity.Id.Length != 32)
                throw new InvalidDataException("Reviewed file identity, scope or recovery coverage is incomplete.");
        }
    }

    private static void ValidateRoots(string[] roots)
    {
        if (roots.Length == 0) throw new InvalidDataException("Select file or directory targets.");
        for (var index = 0; index < roots.Length; index++)
        {
            var root = FileLease.NormalizePath(roots[index]);
            if (IsProtectedPath(root)) throw new InvalidDataException("A shared system, package payload or user-data root cannot be removed as an app leftover.");
            if (roots.Take(index).Any(other => Within(root, other) || Within(other, root))) throw new InvalidDataException("Selected file roots overlap.");
        }
    }

    internal static bool IsProtectedPath(string path)
    {
        var protectedRoots = new[] { Environment.SpecialFolder.UserProfile, Environment.SpecialFolder.CommonApplicationData, Environment.SpecialFolder.ProgramFiles,
            Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.CommonProgramFiles, Environment.SpecialFolder.CommonProgramFilesX86,
            Environment.SpecialFolder.DesktopDirectory, Environment.SpecialFolder.MyDocuments, Environment.SpecialFolder.StartMenu,
            Environment.SpecialFolder.Programs, Environment.SpecialFolder.Startup, Environment.SpecialFolder.CommonStartMenu,
            Environment.SpecialFolder.CommonPrograms, Environment.SpecialFolder.CommonStartup }
            .Select(Environment.GetFolderPath).Where(root => !string.IsNullOrWhiteSpace(root)).ToList();
        var local = RuntimeEnvironment.LocalAppData;
        protectedRoots.AddRange([Path.GetTempPath().TrimEnd('\\'), RuntimeEnvironment.UserTemp, local, RuntimeEnvironment.RoamingAppData, Path.GetDirectoryName(local)!, Path.Combine(local, "Packages"),
            Path.Combine(RuntimeEnvironment.Profile, "AppData", "LocalLow")]);
        var roots = protectedRoots.SelectMany(root => new CleanupPath(root).Forms).ToArray();
        var windows = new CleanupPath(Environment.GetFolderPath(Environment.SpecialFolder.Windows)).Forms;
        var packages = new CleanupPath(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "WindowsApps")).Forms;
        return new CleanupPath(path).Forms.Any(form => roots.Any(root => CleanupPath.Within(root, form)) || windows.Concat(packages).Any(root => CleanupPath.Within(form, root)) ||
            CleanupPath.Within(form, Path.Combine(Path.GetPathRoot(form)!, "WindowsApps")));
    }

    private static bool Within(string path, string root) => string.Equals(path, root, StringComparison.OrdinalIgnoreCase) || path.StartsWith(root.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase);
    private static int Depth(string path) => path.Count(character => character == '\\');
    private static uint? InterruptedAttributes(FileBackupEntry entry) => entry.Status switch
    {
        "deleteIntent" when (entry.Original.Attributes & (uint)FileAttributes.ReadOnly) != 0 => NativeFiles.WithoutReadOnly(entry.Original.Attributes),
        "restoreIntent" when !entry.Original.Directory => (entry.Original.Attributes & ~(uint)FileAttributes.Normal) | (uint)FileAttributes.Archive,
        _ => null
    };

    private static void Save(string path, FileCleanupJournal journal)
    {
        var hasBackupIdentities = false;
        var needsVersionTwo = journal.VerificationCopies is not null;
        var committed = false;
        foreach (var entry in journal.Entries)
        {
            hasBackupIdentities |= entry.BackupIdentity is not null;
            needsVersionTwo |= entry.Status == "retiring" || entry.RestoreStagingPath is not null ||
                InterruptedAttributes(entry) is { } attributes && attributes != entry.Original.Attributes;
            committed |= entry.Status is "deleted" or "restoreIntent" or "restored";
        }
        if (committed && hasBackupIdentities)
        {
            foreach (var entry in journal.Entries) entry.BackupIdentity = null;
            hasBackupIdentities = false;
        }
        journal.SchemaVersion = needsVersionTwo || hasBackupIdentities ? 2 : 1;
        journal.UpdatedAtUtc = DateTime.UtcNow;
        OperationFiles.Write(path, journal);
    }
}
