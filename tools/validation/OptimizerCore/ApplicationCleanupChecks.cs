using Microsoft.Win32;
using RooIndustries.Optimizer;

static class ApplicationCleanupChecks
{
#if GOVERNOR_TEST_HOOKS
    internal static void StopBeforeDelete(string review, string journal)
    {
        var preview = OperationFiles.Read<ApplicationCleanupPreview>(review);
        var context = OperationFiles.Read<CleanupContext>(preview.Source);
        OperationFiles.Writing = (path, bytes) =>
        {
            if (path == preview.Files!.JournalPath && OperationFiles.Deserialize<FileCleanupJournal>(bytes).Entries.Any(entry =>
                entry.Status == "deleteIntent" && Path.GetFileName(entry.Original.Path) == "settings.txt")) Environment.Exit(73);
        };
        new ApplicationCleanup(() => context).Apply(review, OperationFiles.HashFile(review), journal);
    }

    static void LostBackup(Action<bool, string> check, ApplicationCleanup engine, CleanupContext context, string operation)
    {
        var source = context.Application.InstallLocation!;
        var original = Path.Combine(source, "settings.txt");
        foreach (var scenario in new[] { "file removed", "file changed", "folder removed", "held" })
        {
            var review = Path.Combine(operation, scenario + ".json");
            var journal = Path.Combine(operation, scenario + "-journal.json");
            var item = engine.Scan(CancellationToken.None).Candidates.Single(item => item.Target == source);
            var files = engine.Preview(review, [item.ItemId], true, true).Files!;
            var reached = false;
            var refused = 0;
            OperationFiles.Writing = (path, bytes) =>
            {
                if (reached || path != files.JournalPath) return;
                var saved = OperationFiles.Deserialize<FileCleanupJournal>(bytes);
                var file = saved.Entries.Single(entry => !entry.Original.Directory);
                var folder = saved.Entries.Single(entry => entry.Original.Directory);
                var moment = scenario switch { "folder removed" => "deleted", "held" => "deleteIntent", _ => "backedUp" };
                if (saved.Status != "deleting" || file.Status != moment) return;
                reached = true;
                if (scenario == "file removed") File.Delete(file.BackupPath);
                if (scenario == "file changed") File.AppendAllText(file.BackupPath, "changed");
                if (scenario == "folder removed") File.Delete(folder.BackupPath);
                if (scenario != "held") return;
                try { File.Delete(file.BackupPath); } catch (IOException) { refused++; }
                try { File.AppendAllText(file.BackupPath, "changed"); } catch (IOException) { refused++; }
            };
            ApplicationCleanupJournal applied;
            try { applied = engine.Apply(review, OperationFiles.HashFile(review), journal); }
            finally { OperationFiles.Writing = null; }
            var stoppedAt = FileCleanupEngine.StoppedAt + (scenario == "folder removed" ? source : original) + ": ";
            check(reached && (scenario == "held" ? refused == 2 && applied.Status == "applied" && !Directory.Exists(source) :
                    applied.Status == "needsReconciliation" && Directory.Exists(source) && File.Exists(original) == (scenario != "folder removed") &&
                    applied.Errors.Any(error => error.StartsWith(stoppedAt, StringComparison.Ordinal))),
                $"Nothing is deleted without its own intact backup ({scenario}): {applied.Status}, refused {refused}, {string.Join("; ", applied.Errors)}");
            if (scenario.StartsWith("file", StringComparison.Ordinal))
                check(engine.Apply(review, OperationFiles.HashFile(review), journal).Status == "applied" && !Directory.Exists(source),
                    $"Trying again after a lost backup makes a new one and finishes ({scenario})");
            var undo = engine.Restore(journal);
            check(undo.Status == "restored" && File.ReadAllText(original) == "original settings",
                $"Undo after a lost backup ({scenario}): {undo.Status}, {string.Join("; ", undo.Errors)}");
        }
    }

    static void InterruptedDelete(Action<bool, string> check, ApplicationCleanup engine, CleanupContext context, string operation)
    {
        var source = context.Application.InstallLocation!;
        var original = Path.Combine(source, "settings.txt");
        var extra = Path.Combine(source, "new.txt");
        if (new DriveInfo(original).DriveFormat != "NTFS") return;
        OperationFiles.Write(context.Source, context);
        foreach (var scenario in new[] { "control", "compressed original", "compressed sibling" })
        {
            var sibling = scenario == "compressed sibling";
            var compressed = scenario != "control";
            File.WriteAllText(original, "original settings");
            File.WriteAllText(original + ":extra", "original stream");
            if (sibling) File.WriteAllText(extra, "earlier deletion");
            Directory.SetLastWriteTimeUtc(source, DateTime.UtcNow.AddDays(-1));
            var review = Path.Combine(operation, scenario + ".json");
            var journal = Path.Combine(operation, scenario + "-journal.json");
            var item = engine.Scan(CancellationToken.None).Candidates.Single(item => item.Target == source);
            var files = engine.Preview(review, [item.ItemId], true, true).Files!;
            FileCleanupJournal Saved() => OperationFiles.Read<FileCleanupJournal>(files.JournalPath);
            var child = DataRootHarness.Child(["--stop-before-delete", review, journal]);
            if (child.Exit != 73) throw new InvalidOperationException($"Apply did not stop before deletion ({child.Exit}): {child.Output}");
            var stopped = Saved();
            var backup = stopped.Entries.Single(entry => entry.Original.Path == original);
            var backupId = FileLease.IdentityOf(backup.BackupPath);
            check(stopped.Entries.Count == (sibling ? 3 : 2) && !File.Exists(extra) &&
                stopped.Entries.All(entry => entry.Status == (entry.Original.Path == extra ? "deleted" : "backedUp")) &&
                OperationFiles.HashFile(backup.BackupPath) == backup.BackupHash, $"Apply stopped before deleting settings for {scenario}");
            if (compressed)
            {
                InheritedPermissionChecks.Compress(original);
                string? refusal = null;
                try { using var lease = FileLease.Open(original); }
                catch (InvalidDataException error) { refusal = error.Message; }
                check(File.GetAttributes(original).HasFlag(FileAttributes.Compressed) && FileLease.IdentityOf(original) == backup.Original.Identity &&
                    refusal == "Reparse, encrypted, compressed, sparse or offline files require a separate recovery contract.",
                    $"NTFS preserved the file ID and FileLease refused the {scenario} as non-ordinary");
            }
            var notice = FileCleanupEngine.KeptAtRestore + original + (sibling ? " was kept, and the folder metadata was left unchanged." : " was kept, and its backup stays for recovery.");
            DateTime? modified = null;
            if (sibling) OperationFiles.Written = path => { if (path == files.JournalPath && File.Exists(extra)) modified ??= Directory.GetLastWriteTimeUtc(source); };
            foreach (var attempt in new[] { "Undo", "Undo retry" })
            {
                ApplicationCleanupJournal undo;
                try { undo = engine.Restore(journal); }
                finally { OperationFiles.Written = null; }
                var saved = Saved();
                var file = saved.Entries.Single(entry => entry.Original.Path == original);
                var folder = saved.Entries.Single(entry => entry.Original.Directory);
                check(FileLease.IdentityOf(original) == backup.Original.Identity && File.ReadAllText(original) == "original settings" &&
                    File.ReadAllText(original + ":extra") == "original stream" && File.GetAttributes(original).HasFlag(FileAttributes.Compressed) == compressed &&
                    (compressed ? file.Status == "backedUp" && file.BackupPath == backup.BackupPath && FileLease.IdentityOf(file.BackupPath) == backupId &&
                        OperationFiles.HashFile(file.BackupPath) == backup.BackupHash : file.Status == "pending" && !File.Exists(backup.BackupPath)) &&
                    (!sibling || folder.Status == "backedUp" && !folder.DirectoryMetadataRestored && Directory.GetLastWriteTimeUtc(source) == modified &&
                        File.ReadAllText(extra) == "earlier deletion"),
                    $"{attempt} preserves the {scenario} and its streams, accounts for the backup and respects folder metadata");
                check(undo.Status == "restored" && undo.FileStatus == "restored" && saved.Status == "restored" &&
                    (compressed ? undo.Errors.SequenceEqual([notice]) && (sibling ? folder : file).Error == notice : undo.Errors.Count == 0),
                    $"{attempt} after {scenario}: app {undo.Status}, files {saved.Status}, {string.Join("; ", undo.Errors)}");
            }
            File.Delete(original);
        }
    }
#endif

    public static void Run(Action<bool, string> check, string? records = null)
    {
        var root = TestFixtures.InheritingRoot("application-cleanup");
        var registryRoot = "Software\\RooIndustriesApplicationCleanupTests\\" + Guid.NewGuid().ToString("N");
        var registryPath = registryRoot + "\\Roo Industries Composite Example";
        var source = Path.Combine(root, "Roo Industries Composite Example");
        Directory.CreateDirectory(source);
        File.WriteAllText(Path.Combine(source, "settings.txt"), "original settings");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        OwnedRegistryKey? owned = null;
        ApplicationCleanupPreview? preview = null;
        try
        {
            owned = OwnedRegistryKey.Create(hive, registryRoot);
            using (var key = hive.CreateSubKey(registryPath)) { key.SetValue("Setting", "original registry"); }
            var authority = new CleanupAuthority
            {
                AppId = "fixture:composite", ProviderIdentityHash = new string('B', 64), Owner = OperationOwner.Current(),
                ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
            };
            var application = new CleanupApplication { AppId = authority.AppId, DisplayName = "Roo Industries Composite Example", Publisher = "Roo Industries", InstallLocation = source, PackageFamilyName = null };
            var context = new CleanupContext(Path.Combine(root, "queue.json"), authority, application, [], true);
            var engine = new ApplicationCleanup(() => context, [root], [new("CurrentUser", "Registry64", registryRoot, "key", null)]);
            var scan = engine.Scan(CancellationToken.None);
            var selected = scan.Candidates.Select(item => item.ItemId).ToArray();
            var operation = Path.Combine(root, "operation");
            var reviewPath = Path.Combine(operation, "review.json");
            var journalPath = Path.Combine(records ?? operation, "journal.json");
            context = context with { Peers = [application with { AppId = "fixture:another", DisplayName = "Another owner", InstallLocation = Path.Combine(source, "shared") }] };
            var rejected = false;
            try { engine.Preview(reviewPath, selected, true, true); } catch (InvalidDataException) { rejected = true; }
            check(rejected && Directory.Exists(source), "A general ownership checkbox cannot authorize a known shared file target");
            context = context with { Peers = [], InventoryComplete = false };
            rejected = false;
            try { engine.Preview(reviewPath, selected, true, true); } catch (InvalidDataException) { rejected = true; }
            check(rejected, "Incomplete peer inventory independently blocks cleanup despite confirmed registration absence");
            context = context with { InventoryComplete = true };
            preview = engine.Preview(reviewPath, selected, true, true);
            var hash = OperationFiles.HashFile(reviewPath);
            context = context with { Peers = [application with { AppId = "fixture:new-owner", DisplayName = "New owner" }] };
            var changed = engine.Apply(reviewPath, hash, journalPath);
            using (var unchanged = hive.OpenSubKey(registryPath))
                check(changed.Status == "needsReconciliation" && unchanged?.GetValue("Setting") as string == "original registry" && Directory.Exists(source), "Ownership changes after review prevent both registry and file dispatch");
            context = context with { Peers = [] };
            var applied = engine.Apply(reviewPath, hash, journalPath);
            if (applied.Status != "applied") Console.WriteLine(string.Join("\n", applied.Errors));
            using (var removed = hive.OpenSubKey(registryPath))
                check(applied.Status == "applied" && removed is null && !Directory.Exists(source), "One reviewed application cleanup executes both registry and files with durable part journals");
            var restored = engine.Restore(journalPath);
            if (restored.Status != "restored") Console.WriteLine(string.Join("\n", restored.Errors));
            using (var key = hive.OpenSubKey(registryPath))
                check(restored.Status == "restored" && key?.GetValue("Setting") as string == "original registry" && File.ReadAllText(Path.Combine(source, "settings.txt")) == "original settings", "Combined recovery restores independent original file and registry data");
            check(engine.Apply(reviewPath, hash, journalPath).Status == "restored" && Directory.Exists(source), "A duplicate apply cannot restart deletion after restoration begins");
#if GOVERNOR_TEST_HOOKS
            LostBackup(check, engine, context, operation);
            InterruptedDelete(check, engine, context, operation);
            var original = Path.Combine(source, "settings.txt");
            var extra = Path.Combine(source, "new.txt");
            string[] steps = ["start", "folder saved", "before folder delete", "after folder delete", "file saved", "before file delete", "after file delete", "files restored", "part saved", "finished"];
            foreach (var cut in steps)
            foreach (var change in new[] { "none", "edit", "remove", "add", "held" })
            {
                File.Delete(extra);
                File.WriteAllText(original, "original settings");
                var review = Path.Combine(operation, "cut.json");
                var journal = Path.Combine(records ?? operation, Guid.NewGuid().ToString("N") + ".json");
                var item = engine.Scan(CancellationToken.None).Candidates.Single(item => item.Target == source);
                var files = engine.Preview(review, [item.ItemId], true, true).Files!;
                FileCleanupJournal Saved() => OperationFiles.Read<FileCleanupJournal>(files.JournalPath);
                OperationFiles.Writing = (path, bytes) =>
                {
                    if (path == files.JournalPath && OperationFiles.Deserialize<FileCleanupJournal>(bytes).Entries.Any(entry => entry.Status == "deleteIntent"))
                        throw new UnauthorizedAccessException("Access is denied.");
                };
                var stopped = false;
                var appSaves = new Queue<string>(["start", "part saved", "finished"]);
                var fileSaves = new Queue<string>(["folder saved", "file saved", "files restored"]);
                void Stop(string step)
                {
                    if (step != cut) return;
                    OperationFiles.Writing = (_, _) => throw new OperationCanceledException();
                    throw new OperationCanceledException();
                }
                try
                {
                    var appliedCut = engine.Apply(review, OperationFiles.HashFile(review), journal);
                    if (appliedCut.Status != "needsReconciliation" || Saved().Entries.Any(entry => entry.Status != "backedUp")) throw new InvalidOperationException("Expected both backups.");
                    OperationFiles.Writing = null;
                    OperationFiles.Written = path => Stop((path == journal ? appSaves : fileSaves).Dequeue());
                    FileCleanupEngine.DeletingBackup = after => Stop((after ? "after " : "before ") + (fileSaves.Count == 2 ? "folder delete" : "file delete"));
                    engine.Restore(journal);
                }
                catch (OperationCanceledException) { stopped = true; }
                finally { OperationFiles.Writing = null; OperationFiles.Written = null; FileCleanupEngine.DeletingBackup = null; }
                var saved = Saved();
                var folder = saved.Entries.Single(entry => entry.Original.Directory);
                var file = saved.Entries.Single(entry => !entry.Original.Directory);
                var folderLive = cut is "start" or "folder saved" or "before folder delete";
                var fileLive = folderLive || cut is "after folder delete" or "file saved" or "before file delete";
                stopped &= File.Exists(folder.BackupPath) == folderLive && File.Exists(file.BackupPath) == fileLive;
                var keepFolder = folderLive && change is "remove" or "add";
                var keepFile = fileLive && change is "edit" or "remove";
                if (change == "edit") File.WriteAllText(original, "edited");
                if (change == "remove") File.Delete(original);
                if (change == "add") { File.WriteAllText(extra, "added"); Directory.SetLastWriteTimeUtc(source, DateTime.FromFileTimeUtc(folder.Original.LastWriteTime)); }
                if (change == "held")
                {
                    using var held = File.Open(original, FileMode.Open, FileAccess.Read, FileShare.None);
                    var blocked = engine.Restore(journal);
                    stopped &= fileLive ? blocked.Status == "needsReconciliation" && blocked.Errors.Contains(FileCleanupEngine.StoppedAt + original + ": " + new System.ComponentModel.Win32Exception(32).Message)
                        : blocked.Status == "restored";
                }
                var undo = engine.Restore(journal);
                var final = Saved();
                bool Accounted(FileBackupEntry before, bool keep)
                {
                    var entry = final.Entries.Single(entry => entry.Original.Path == before.Original.Path);
                    return entry.BackupPath == before.BackupPath && (keep ? entry.Status == "backedUp" && entry.BackupHash == before.BackupHash &&
                        File.Exists(entry.BackupPath) && OperationFiles.HashFile(entry.BackupPath) == before.BackupHash && undo.Errors.Contains(FileCleanupEngine.KeptAtRestore + entry.Original.Path + " was kept, and its backup stays for recovery.")
                        : entry.Status == "pending" && entry.BackupHash is null && entry.BackupIdentity is null && !File.Exists(entry.BackupPath));
                }
                check(stopped && undo.Status == "restored" && final.Status == "restored" && final.SchemaVersion == (keepFolder || keepFile ? 2 : 1) &&
                    (change == "remove" ? !File.Exists(original) : File.ReadAllText(original) == (change == "edit" ? "edited" : "original settings")) &&
                    (change == "add" ? File.ReadAllText(extra) == "added" : !File.Exists(extra)) && Accounted(folder, keepFolder) && Accounted(file, keepFile),
                    $"Undo cut {cut}, {change}: {undo.Status}, {string.Join("; ", undo.Errors)}");
            }
            foreach (var cut in new[] { "before retirement", "after retirement", "edited", "removed", "unchanged", "stream", "stream retry", "stream pending", "stream failed" })
            {
                var stream = cut.StartsWith("stream", StringComparison.Ordinal);
                var first = stream || cut is "before retirement" or "after retirement";
                var target = stream ? original : Path.Combine(root, "settings.txt");
                context = context with { Application = application with { InstallLocation = stream ? source : target } };
                File.WriteAllText(target, "reviewed");
                if (stream) File.WriteAllText(target + ":extra", "original stream");
                var items = engine.Scan(CancellationToken.None).Candidates.Where(item => item.Target == context.Application.InstallLocation || !first && item.Target == source);
                var review = Path.Combine(operation, cut + ".json");
                var journal = Path.Combine(records ?? operation, cut + "-journal.json");
                var files = engine.Preview(review, items.Select(item => item.ItemId).ToArray(), true, true).Files!;
                FileCleanupJournal Saved() => OperationFiles.Read<FileCleanupJournal>(files.JournalPath);
                FileBackupEntry Target(FileCleanupJournal state) => state.Entries.Single(entry => entry.Original.Path == target);
                var refused = false;
                var stopped = false;
                OperationFiles.Writing = (path, bytes) =>
                {
                    if (path != files.JournalPath) return;
                    var status = Target(OperationFiles.Deserialize<FileCleanupJournal>(bytes)).Status;
                    if (!refused && status == "deleteIntent") refused = true;
                    else if (!stopped && first && refused && status is "retiring" or "pending" && (cut == "before retirement" || status == "pending")) stopped = true;
                    else return;
                    throw new UnauthorizedAccessException("Access is denied.");
                };
                FileBackupEntry backup;
                bool interrupted;
                try
                {
                    var result = engine.Apply(review, OperationFiles.HashFile(review), journal);
                    backup = Target(Saved());
                    interrupted = refused && result.Status == "needsReconciliation" && backup.Status == "backedUp" && Directory.Exists(source) == first;
                    if (first && !stream)
                    {
                        var blocked = engine.Restore(journal);
                        var saved = Saved();
                        interrupted &= stopped && blocked.Status == "needsReconciliation" && saved.SchemaVersion == 2 &&
                            Target(saved).Status == (cut == "before retirement" ? "backedUp" : "retiring") && File.Exists(backup.BackupPath) == (cut == "before retirement");
                    }
                }
                finally { OperationFiles.Writing = null; }
                if (stream)
                {
                    File.WriteAllText(backup.BackupPath + ":extra", "new data");
                    var notice = FileCleanupEngine.KeptAtRestore + backup.BackupPath + " was kept.";
                    var batch = new CleanupBatch((_, _) => engine);
                    var path = Path.Combine(operation, cut + "-batch.json");
                    var log = Path.Combine(operation, cut + "-batch-journal.json");
                    CleanupBatch.Preview(path, [new(review, OperationFiles.HashFile(review), journal)]);
                    CleanupBatchJournal Retry() => batch.Apply(path, OperationFiles.HashFile(path), log);
                    ApplicationCleanupJournal App() => OperationFiles.Read<ApplicationCleanupJournal>(journal);
                    bool Named(string line) => App().Errors.Count(message => message == line) == 1 &&
                        CleanupBatch.ReadJournal(log).Entries.Single().Error?.Split(Environment.NewLine).Count(message => message == line) == 1;
                    if (cut is "stream pending" or "stream failed")
                    {
                        string? second = null;
                        if (cut == "stream pending") FileCleanupEngine.BackingUp = _ => throw new IOException("Interrupted before backup");
                        else FileCleanupEngine.Verifying = _ =>
                        {
                            var current = Target(Saved());
                            if (second is not null || current.BackupHash is null) return;
                            second = current.BackupPath;
                            File.WriteAllText(second + ":extra", "second stream");
                            throw new IOException("Interrupted during verification");
                        };
                        CleanupBatchJournal failed;
                        try { failed = Retry(); }
                        finally { FileCleanupEngine.BackingUp = null; FileCleanupEngine.Verifying = null; }
                        var state = Saved();
                        var secondNotice = FileCleanupEngine.KeptAtRestore + second + " was kept.";
                        check(interrupted && failed.Status == "needsReconciliation" && App().Status == state.Status && state.Status == failed.Status && Named(notice) &&
                            (cut == "stream pending" ? state.Entries.All(item => item.Status == "pending" && !File.Exists(item.BackupPath)) :
                                second != null && Named(secondNotice) && Target(state).Error?.Contains("Interrupted during verification") == true &&
                                Target(state).Error!.Split(Environment.NewLine).Contains(secondNotice)),
                            $"Failed Apply ({cut}) names each kept backup once alongside the failure in all three journals");
                        var undone = batch.Restore(log);
                        var after = Saved();
                        check(undone.Status == "restored" && App().Status == undone.Status && App().FileStatus == after.Status &&
                            CleanupBatch.ReadJournal(log).Entries.Single().Status == undone.Status && Named(notice) && Target(after).Error?.Split(Environment.NewLine).Contains(notice) == true &&
                            File.Exists(backup.BackupPath) && File.ReadAllText(backup.BackupPath + ":extra") == "new data" &&
                            (cut == "stream pending" ? after.Status == state.Status && App().Errors.SequenceEqual([notice]) :
                                after.Status == "restored" && Named(secondNotice) && File.ReadAllText(second + ":extra") == "second stream"),
                            $"Undo after a second interruption ({cut}) names each kept backup in all three journals, file {after.Status}, app {App().Status}, batch {undone.Status}");
                        continue;
                    }
                    if (cut == "stream retry")
                    {
                        OperationFiles.Writing = (name, bytes) =>
                        {
                            if (name == journal && OperationFiles.Deserialize<ApplicationCleanupJournal>(bytes).Status == "applied")
                                throw new IOException("Interrupted app save");
                        };
                        try { check(Retry().Entries.Single().Error?.Split(Environment.NewLine).Contains(notice) == true, "A refused app save keeps the file journal notice in the batch"); }
                        finally { OperationFiles.Writing = null; }
                        context = context with { InventoryComplete = false };
                        check(Retry().Status == "needsReconciliation" && Named(notice), "A refused ownership check on resume keeps the committed file notice");
                        context = context with { InventoryComplete = true };
                    }
                    var retry = Retry();
                    var app = App();
                    check(interrupted && retry.Status == "applied" && retry.Entries.Single() is { Status: "applied" } result && result.Error == notice &&
                        app.Status == "applied" && app.Errors.SequenceEqual([notice]) && Retry().Entries.Single().Error == notice && CleanupBatch.ReadJournal(log).Entries.Single().Error == notice,
                        $"Retry names the kept backup in the applied app and batch results: {app.Status} [{string.Join(", ", app.Errors)}], {retry.Status} [{retry.Entries.Single().Error}]");
                    var again = new FileCleanupEngine(() => authority).Apply(files.PreviewPath, files.ReviewHash, files.JournalPath);
                    check(again.Status == "applied" && Target(again).Error == notice && Target(Saved()).Error == notice && !File.Exists(target) &&
                        File.Exists(backup.BackupPath) && File.ReadAllText(backup.BackupPath + ":extra") == "new data",
                        "Checking the applied file journal again keeps the old backup, its named stream and its notice");
                    if (cut == "stream retry")
                    {
                        using var held = File.Open(Target(again).BackupPath, FileMode.Open, FileAccess.Read, FileShare.None);
                        check(batch.Restore(log).Status == "needsReconciliation" && Target(Saved()).Error?.Split(Environment.NewLine).Contains(notice) == true && Named(notice),
                            "A held replacement backup stops Undo without losing the earlier backup notice");
                    }
                    var restoredBatch = batch.Restore(log);
                    var recovered = Saved();
                    var folder = recovered.Entries.Single(entry => entry.Original.Directory);
                    app = App();
                    check(restoredBatch.Status == "restored" && CleanupBatch.ReadJournal(log).Entries.Single() is { Status: "restored" } restoredEntry &&
                        restoredEntry.Error == notice && app.Status == "restored" && app.Errors.SequenceEqual([notice]) &&
                        recovered.Status == "restored" && Target(recovered).Error == notice, $"Undo ({cut}) names the earlier backup in all three journals");
                    using var parent = FileLease.Open(source);
                    check(folder.DirectoryMetadataRestored && folder.Original.SameRestorableData(parent.Capture()) &&
                        File.ReadAllText(target) == "reviewed" && File.ReadAllText(target + ":extra") == "original stream" &&
                        File.ReadAllText(backup.BackupPath + ":extra") == "new data", $"Undo ({cut}) restores the folder, file and stream and keeps the earlier backup stream");
                    continue;
                }
                if (cut == "removed") File.Delete(target);
                else if (cut != "unchanged") File.WriteAllText(target, "new data");
                var undo = engine.Restore(journal);
                var final = Saved();
                var entry = Target(final);
                var kept = cut is not ("unchanged" or "after retirement");
                check(interrupted && undo.Status == "restored" && File.ReadAllText(Path.Combine(source, "settings.txt")) == "original settings" &&
                    (cut == "removed" ? !File.Exists(target) : File.ReadAllText(target) == (cut == "unchanged" ? "reviewed" : "new data")) &&
                    final.SchemaVersion == (cut == "before retirement" ? 2 : 1) && (kept ? entry.Status == "backedUp" && entry.BackupPath == backup.BackupPath &&
                        File.Exists(entry.BackupPath) && OperationFiles.HashFile(entry.BackupPath) == backup.BackupHash && undo.Errors.Contains(FileCleanupEngine.KeptAtRestore + target + " was kept, and its backup stays for recovery.")
                        : entry.Status == "pending" && entry.BackupHash is null && !File.Exists(backup.BackupPath) && undo.Errors.Count == 0),
                    $"Undo after a refused intent ({cut}) preserves the independent file and accounts for its backup. Interrupted {interrupted}, undo {undo.Status}, file {entry.Status}, {string.Join("; ", undo.Errors)}");
            }
#endif
        }
        finally
        {
            if (preview?.Registry is { } part)
            {
                var registry = OperationFiles.Read<RegistryCleanupPreview>(part.PreviewPath);
                hive.DeleteSubKeyTree(registry.Receipt.KeyPath, false);
            }
            owned?.Dispose();
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Combined cleanup validation removes all owned files, registry data and commit receipts");
    }
}
