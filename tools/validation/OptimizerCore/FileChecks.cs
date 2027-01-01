using System.Text;
using RooIndustries.Optimizer;

static class FileChecks
{
    public static void Run(Action<bool, string> check, string? records = null)
    {
        var root = TestFixtures.InheritingRoot("file-controls");
        var source = Path.Combine(root, "Application files");
        var operations = Path.Combine(root, "Operations");
        Directory.CreateDirectory(Path.Combine(source, "Settings"));
        Directory.CreateDirectory(operations);
        var text = Path.Combine(source, "read only.txt");
        var settings = Path.Combine(source, "Settings", "data.bin");
        var sentinel = Path.Combine(root, "sentinel.txt");
        File.WriteAllText(text, "original λ settings", new UTF8Encoding(false));
        File.WriteAllBytes(text + ":extra", [1, 2, 0, 4, 255]);
        File.WriteAllBytes(settings, [4, 3, 2, 1, 0]);
        File.WriteAllText(sentinel, "unrelated");
        File.SetAttributes(text, FileAttributes.ReadOnly);
        var originalText = File.ReadAllBytes(text);
        var originalSettings = File.ReadAllBytes(settings);
        var originalStreams = File.ReadAllBytes(text + ":extra");
        var identityHash = OperationFiles.Hash(Encoding.UTF8.GetBytes("independent file fixture"));
        var authority = new CleanupAuthority
        {
            AppId = "fixture:files", ProviderIdentityHash = identityHash, Owner = OperationOwner.Current(),
            RegistrationPresent = false, ProviderQueryComplete = true, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        try
        {
            var engine = new FileCleanupEngine(() => authority);
            var preview = engine.Preview(authority.AppId, identityHash, [source], true);
            check(preview.Files.Length == 4 && preview.Files.Single(file => file.Path == text).Streams.Length == 2, "Handle-based preview captures the exact directory tree and alternate stream");
            var reviews = records ?? operations;
            var reviewPath = Path.Combine(reviews, "review.json");
            var journalPath = Path.Combine(operations, "journal.json");
            OperationFiles.Write(reviewPath, preview);
#if GOVERNOR_TEST_HOOKS
            var steps = FileCleanupLog.StepsPath(journalPath);
            byte[] latest = [];
            var (compared, different) = (0, 0);
            string Settled(FileCleanupJournal journal)
            {
                (journal.SchemaVersion, journal.UpdatedAtUtc, journal.StepsId) = (0, default, null);
                return System.Text.Json.JsonSerializer.Serialize(journal, OperationFiles.Json);
            }
            OperationFiles.Writing = (path, bytes) => { if (path == journalPath) latest = bytes; };
            OperationFiles.Written = path =>
            {
                if (path != journalPath) return;
                compared++;
                if (Settled(FileCleanupLog.Read(path)) != Settled(OperationFiles.Deserialize<FileCleanupJournal>(latest))) different++;
            };
#endif
            var applied = engine.Apply(reviewPath, OperationFiles.HashFile(reviewPath), journalPath);
            if (applied.Status != "applied") Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(applied, OperationFiles.Json));
            check(applied.Status == "applied" && !Directory.Exists(source) && File.ReadAllText(sentinel) == "unrelated", "Verified backups precede deletion of exactly the reviewed file objects");
            var restored = engine.Restore(journalPath);
            if (restored.Status != "restored") Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(restored, OperationFiles.Json));
            check(restored.Status == "restored" && File.ReadAllBytes(text).SequenceEqual(originalText) && File.ReadAllBytes(text + ":extra").SequenceEqual(originalStreams) && File.ReadAllBytes(settings).SequenceEqual(originalSettings), "File restoration returns main data and alternate-stream bytes independently");
#if GOVERNOR_TEST_HOOKS
            (OperationFiles.Writing, OperationFiles.Written) = (null, null);
            check(compared > 30 && different == 0 && !File.Exists(steps), $"The saved cleanup steps read back the same as memory after every step ({different} of {compared} differ) and go away at the end");
            using (var log = new FileCleanupLog(journalPath))
            {
                var kept = Settled(FileCleanupLog.Read(journalPath));
                var changing = FileCleanupLog.Read(journalPath);
                log.SaveStep(changing);
                log.Dispose();
                File.AppendAllText(steps, "{\"status\":\"applied\"");
                check(Settled(FileCleanupLog.Read(journalPath)) == kept && OperationFiles.Read<FileCleanupJournal>(journalPath).SchemaVersion == 3,
                    "A step cut off by a power loss is ignored, and older app versions refuse the unfinished log");
                File.AppendAllText(steps, "\0\0\0\n");
                var damagedLast = Settled(FileCleanupLog.Read(journalPath)) == kept;
                File.AppendAllText(steps, "{}\n");
                var damagedEarlier = false;
                try { FileCleanupLog.Read(journalPath); }
                catch (System.Text.Json.JsonException) { damagedEarlier = true; }
                check(damagedLast && damagedEarlier, "A damaged last step is ignored, and a damaged earlier one is refused");
                string Refused() { try { FileCleanupLog.Read(journalPath); return ""; } catch (InvalidDataException error) { return error.Message; } }
                File.WriteAllText(steps, Guid.NewGuid().ToString("N") + "\n");
                var foreign = Refused();
                File.Delete(steps);
                check(foreign.Contains("another save") && Refused().Contains("missing"), "Missing or foreign cleanup steps are refused instead of read as an older state");
                log.Save(changing);
            }
#endif
            check((File.GetAttributes(text) & FileAttributes.ReadOnly) != 0 && File.ReadAllText(sentinel) == "unrelated", "Read-only metadata and unrelated sibling data survive file recovery");
            var renamed = restored.Entries.Single(entry => entry.Original.Path == text);
            renamed.Status = "restoreIntent";
            renamed.RestoreStagingPath = Path.Combine(source, ".roo-industries-restore-" + Guid.NewGuid().ToString("N"));
            restored.Status = "needsReconciliation";
            OperationFiles.Write(journalPath, restored);
            File.SetAttributes(text, FileAttributes.ReadOnly | FileAttributes.Hidden);
            check(engine.Restore(journalPath).Status == "needsReconciliation" && File.GetAttributes(text).HasFlag(FileAttributes.Hidden),
                "Restart leaves an unrelated attribute change on the published restore file alone");
            check(FileCleanupLog.Read(journalPath).SchemaVersion == 2, "An unfinished rename that can change file attributes requires the newer recovery host");
            File.SetAttributes(text, FileAttributes.ReadOnly | FileAttributes.Archive);
            var finished = engine.Restore(journalPath);
            var placed = finished.Entries.Single(entry => entry.Original.Path == text);
            check(finished.Status == "restored" && finished.SchemaVersion == 1 && placed.RestoreStagingPath is null && placed.RestoredIdentity == renamed.RestoredIdentity &&
                File.GetAttributes(text) == FileAttributes.ReadOnly && File.ReadAllBytes(text + ":extra").SequenceEqual(originalStreams),
                "Undo resumes after rename and verifies the recorded file with its original attributes and streams");
            var copyId = Guid.NewGuid();
            var copy = Directory.CreateDirectory(FileCleanupEngine.VerificationPath(journalPath, copyId)).FullName;
            finished.VerificationCopies = new() { [copyId] = FileLease.IdentityOf(copy) };
            OperationFiles.Write(journalPath, finished);
            File.WriteAllBytes(copy + ":extra", originalStreams);
            check(engine.Restore(journalPath) is { Status: "restored", VerificationCopies: null } && !Path.Exists(copy),
                "Undo removes a recorded verification folder with a new stream and finishes recovery");
            check(engine.Restore(journalPath) is { Status: "restored", VerificationCopies: null } && !Path.Exists(copy),
                "Repeated Undo leaves no verification folder or pending copy");
            File.WriteAllText(copy, "replacement");
            OperationFiles.Write(journalPath, finished);
            check(FileLease.IdentityOf(copy) != finished.VerificationCopies[copyId] && engine.Restore(journalPath).Status == "restored" &&
                FileCleanupLog.Read(journalPath).VerificationCopies is null && File.ReadAllText(copy) == "replacement",
                "Undo clears the stale verification record and keeps a replacement at the same path");
            File.SetAttributes(text, FileAttributes.Normal);
            File.WriteAllText(text, "new user data");
            var keptNewer = engine.Restore(journalPath);
            check(keptNewer.Status == "needsReconciliation" && keptNewer.Entries.Any(entry => (entry.Error ?? "").Contains(FileCleanupEngine.KeptAtRestore + text + " was kept")) && File.ReadAllText(text) == "new user data", "Repeated file restore preserves newer destination data");
            var refused = false;
            try { using var invalid = new Microsoft.Win32.SafeHandles.SafeFileHandle(); NativeFiles.HasExtendedAttributes(invalid); }
            catch (IOException) { refused = true; }
            check(refused, "An unsuccessful extended attribute query cannot authorize deleting a backup by hash");
            foreach (var folder in new[] { operations, reviews }.Distinct())
            {
                var legacy = Path.Combine(folder, "legacy-backup");
                File.WriteAllText(legacy, "saved");
                FileLease.DeleteBackup(legacy, null, OperationFiles.HashFile(legacy));
                check(!File.Exists(legacy), "A plain earlier backup with a verified hash is removed on " + new DriveInfo(folder).DriveFormat);
            }
            if (records is not null)
            {
                File.SetAttributes(reviewPath, FileAttributes.ReadOnly);
                using (var lease = FileLease.Open(reviewPath, writable: true))
                    check(!lease.MarkDelete(), "The read-only review is pending classic deletion until its handle closes");
                check(NativeFiles.Probe(reviewPath) == NativeFiles.Presence.Missing, "Closing the cleanup handle removes the read-only review on the refusing volume");
            }

            var partialRoot = Path.Combine(root, "Partial recovery");
            Directory.CreateDirectory(partialRoot);
            File.WriteAllText(Path.Combine(partialRoot, "first.txt"), "first original");
            File.WriteAllText(Path.Combine(partialRoot, "second.txt"), "second original");
            var partialPreview = engine.Preview(authority.AppId, identityHash, [partialRoot], true);
            var partialPath = Path.Combine(reviews, "partial-preview.json");
            var partialJournal = Path.Combine(operations, "partial-journal.json");
            OperationFiles.Write(partialPath, partialPreview);
            var partial = engine.Apply(partialPath, OperationFiles.HashFile(partialPath), partialJournal);
            check(partial.Status == "applied", "Partial-recovery fixture starts from a verified deletion with complete backups");
            var broken = partial.Entries.Single(entry => entry.Original.Path.EndsWith("second.txt"));
            var saved = File.ReadAllBytes(broken.BackupPath);
            File.WriteAllBytes(broken.BackupPath, [1, 2, 3]);
            var interrupted = engine.Restore(partialJournal);
            check(interrupted.Status == "needsReconciliation" && File.ReadAllText(Path.Combine(partialRoot, "first.txt")) == "first original" && !File.Exists(Path.Combine(partialRoot, "second.txt")),
                "A corrupt later backup preserves completed restoration and reports the incomplete directory");
            File.WriteAllBytes(broken.BackupPath, saved);
            var added = Path.Combine(partialRoot, "new.txt");
            File.WriteAllText(added, "new data");
            var gained = engine.Restore(partialJournal);
            check(gained.Status == "needsReconciliation" && gained.Entries.Single(entry => entry.Original.Directory).Error == FileCleanupEngine.StoppedAt + partialRoot + ": Directory contents changed during restoration; metadata was left unchanged." &&
                File.ReadAllText(Path.Combine(partialRoot, "second.txt")) == "second original" && File.ReadAllText(added) == "new data",
                "Restore again into a folder that gained a new file puts the missing file back, keeps the new one and stops naming the folder");
            File.Delete(added);
            var firstFile = Path.Combine(partialRoot, "first.txt");
            File.WriteAllText(firstFile, "first changed");
            var keptChild = engine.Restore(partialJournal);
            check(keptChild.Status == "needsReconciliation" && keptChild.Entries.Single(entry => entry.Original.Directory).Error == FileCleanupEngine.StoppedAt + partialRoot + ": A directory still has unresolved child data; its metadata was left unchanged." &&
                keptChild.Entries.Single(entry => entry.Original.Path == firstFile).Error == FileCleanupEngine.KeptAtRestore + firstFile + " was kept, and its backup stays for recovery." && File.ReadAllText(firstFile) == "first changed",
                "Restore again into a folder whose restored file changed keeps that file and names it, and leaves the folder's metadata unchanged naming the folder");
            File.Delete(firstFile);
            var resumed = engine.Restore(partialJournal);
            if (resumed.Status != "restored") Console.WriteLine(string.Join("\n", resumed.Entries.Select(entry => entry.Error)));
            check(resumed.Status == "restored" && File.ReadAllText(Path.Combine(partialRoot, "second.txt")) == "second original" && File.ReadAllText(firstFile) == "first original" && resumed.Entries.Single(entry => entry.Original.Directory).DirectoryMetadataRestored,
                "Retry uses the recorded directory identity and finalizes metadata after all child data is restored");

#if GOVERNOR_TEST_HOOKS
            var downloads = Path.Combine(root, "downloads");
            var address = new ControlAddress("download-blocker", "fixture:" + downloads, "blocked");
            var store = new WindowsControlStore();
            var before = store.Read(address);
            var plan = new ControlPlan([before], [new(before, ControlValues.From(true))], []);
            ControlExecution.Apply(plan, store, _ => { });
            var receipt = downloads + ".blocker.json";
            var active = OperationFiles.Read<DownloadBlockerReceipt>(receipt);
            OperationFiles.Write(receipt, active with { Phase = "restoring" });
            var restoringHash = OperationFiles.HashFile(receipt);
            Directory.Move(downloads, downloads + ".moved");
            foreach (var occupied in new[] { "vacant", "file", "folder" })
            {
                if (occupied == "folder") Directory.CreateDirectory(downloads);
                if (occupied == "file") File.WriteAllText(downloads, "other");
                bool moved = false, blocked = false;
                try { store.Read(address); }
                catch (TweakResourceChangedException) { moved = true; }
                try { ControlExecution.Rollback(plan, 1, store); }
                catch (InvalidOperationException error) when (error.Message.Contains("missing or was replaced")) { blocked = true; }
                check(moved && blocked && OperationFiles.HashFile(receipt) == restoringHash,
                    "Read and Undo keep the moved download folder's receipt when its old path holds " + (occupied == "vacant" ? "nothing" : "a " + occupied));
                if (occupied == "file") File.Delete(downloads);
            }
            Directory.Delete(downloads);
            Directory.Move(downloads + ".moved", downloads);
            ControlExecution.Rollback(plan, 1, store);

            ControlPlan Unblock()
            {
                var on = store.Read(address);
                return new([on], [new(on, before.Value)], []);
            }
            ControlPlan InterruptUnblock()
            {
                var off = Unblock();
                var attempted = 0;
                try { ControlExecution.Apply(off, store, count => { attempted = count; throw new OperationCanceledException(); }); }
                catch (OperationCanceledException) when (attempted == 1) { return off; }
                throw new InvalidOperationException("The unblock attempt was not saved.");
            }
            foreach (var reuse in new[] { "folder", "file", "vacant" })
            {
                ControlExecution.Apply(plan, store, _ => { });
                var unblock = InterruptUnblock();
                var pending = false;
                using (NativeFiles.OpenEntry(downloads, false))
                {
                    FileLease.ClassicDeletePath = downloads;
                    try { ControlExecution.Rollback(plan, 1, store); }
                    catch (InvalidOperationException)
                    {
                        pending = NativeFiles.Probe(downloads) == NativeFiles.Presence.DeletePending && File.Exists(receipt) &&
                            OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase == "restoring" && store.Read(address).LostLease;
                    }
                    finally { FileLease.ClassicDeletePath = null; }
                }
                check(pending && NativeFiles.Probe(downloads) == NativeFiles.Presence.Missing, "Undo keeps the download blocker receipt until the pending deletion finishes");
                if (reuse == "folder") Directory.CreateDirectory(downloads);
                if (reuse == "file")
                {
                    File.WriteAllText(downloads, "replacement");
                    File.SetAttributes(downloads, FileAttributes.Hidden);
                }
                byte[] Permissions() => reuse == "file" ? new FileInfo(downloads).GetAccessControl().GetSecurityDescriptorBinaryForm() :
                    new DirectoryInfo(downloads).GetAccessControl().GetSecurityDescriptorBinaryForm();
                var permissions = reuse == "vacant" ? null : Permissions();
                var attributes = reuse == "vacant" ? 0 : File.GetAttributes(downloads);
                void RecoverUnblock(string phase)
                {
                    var hash = OperationFiles.HashFile(receipt);
                    var lost = store.Read(address);
                    var acl = reuse == "vacant" ? null : Permissions();
                    var remaining = ControlExecution.Rollback(unblock, 1, store);
                    check(remaining.Length == 0 && lost.LostLease == (reuse == "vacant") && store.Read(address).Unchanged(lost) && OperationFiles.HashFile(receipt) == hash &&
                        (acl is null || Permissions().SequenceEqual(acl)), $"Unblock recovery keeps the {phase} receipt and leaves the reused name alone: {reuse}");
                }
                RecoverUnblock("restoring");
                ControlExecution.Rollback(plan, 1, store);
                var after = store.Read(address);
                if (reuse == "file")
                {
                    var refusedBlock = false;
                    try { store.Write(after, ControlValues.From(true)); }
                    catch (TweakResourceChangedException error) when (error.Data[ControlExecution.Unwritten] is true) { refusedBlock = true; }
                    check(refusedBlock, "Blocking again refuses a file at the download folder path before changing it");
                }
                check(!File.Exists(receipt) && (reuse == "vacant" ? after.Unchanged(before) : !after.LostLease && !after.Value.GetBoolean() &&
                    File.GetAttributes(downloads) == attributes && Permissions().SequenceEqual(permissions!) && (reuse != "file" || File.ReadAllText(downloads) == "replacement")),
                    reuse == "vacant" ? "Undo finishes once the download folder disappears" : $"Undo retires the receipt without changing the replacement {reuse}");
                if (reuse == "file") File.Move(downloads, downloads + ".file");
                var ready = store.Read(address);
                var block = new ControlPlan([ready], [new(ready, ControlValues.From(true))], []);
                ControlExecution.Apply(block, store, _ => { });
                unblock = InterruptUnblock();
                var activeHash = OperationFiles.HashFile(receipt);
                var folderId = OperationFiles.Read<DownloadBlockerReceipt>(receipt).Original!.Id;
                Directory.Move(downloads, downloads + ".moved");
                var marker = Path.Combine(downloads, "other.txt");
                if (reuse == "folder") { Directory.CreateDirectory(downloads); File.WriteAllText(marker, "other"); }
                if (reuse == "file") File.Move(downloads + ".file", downloads);
                var keptActive = false;
                try { ControlExecution.Rollback(block, 1, store); }
                catch (InvalidOperationException error) when (error.Message.Contains("missing or was replaced")) { keptActive = OperationFiles.HashFile(receipt) == activeHash; }
                Directory.Delete(downloads + ".moved");
                var lost = store.Read(address);
                RecoverUnblock("active");
                ControlExecution.Rollback(block, 1, store);
                var released = store.Read(address);
                check(keptActive && !released.LostLease && !File.Exists(receipt) &&
                    lost.Unchanged(released with { LostLease = reuse == "vacant", EvidenceHash = $"removed:{folderId}:{released.EvidenceHash}" }) &&
                    (reuse != "folder" || File.ReadAllText(marker) == "other") &&
                    (reuse != "file" || Permissions().SequenceEqual(permissions!) && File.ReadAllText(downloads) == "replacement"),
                    "Undo keeps a moved active download blocker until the original is deleted, then leaves the name alone: " + reuse);
                if (reuse == "file") File.Delete(downloads);
                if (reuse == "folder") Directory.Delete(downloads, true);
                if (reuse != "file")
                {
                    var key = @"Software\RooIndustriesTweakTests\" + Guid.NewGuid().ToString("N");
                    using var owned = OwnedRegistryKey.Create(Microsoft.Win32.Registry.CurrentUser, key);
                    var profiles = new TweakEngine(new(1, "shared", [new("block", "Block", "Fixture", "Downloads", 10240, null, ["*"], "none",
                        [new("on", "On", [], Controls: [new(address, ControlValues.From(true))])], [new("Roo Industries", "fixture", "Shared folder")])], []),
                        new RegistryTweakStore(new("CurrentUser", "Registry64", key + @"\Recovery", "value", "State")));
                    (TweakPlan Review, TweakApplyResult Result) Apply(string profile, params TweakSelection[] choices)
                    {
                        var review = profiles.Preview(profile, choices);
                        var file = Path.Combine(reviews, review.OperationId + ".json");
                        OperationFiles.Write(file, review);
                        return (review, profiles.Apply(file, OperationFiles.HashFile(file)));
                    }
                    Apply("A", new TweakSelection("block", "on"));
                    Apply("B", new TweakSelection("block", "on"));
                    var shared = OperationFiles.HashFile(receipt);
                    Directory.Delete(downloads);
                    if (reuse == "folder") { Directory.CreateDirectory(downloads); File.WriteAllText(marker, "other"); }
                    var acl = reuse == "folder" ? Permissions() : null;
                    var flags = reuse == "folder" ? File.GetAttributes(downloads) : 0;
                    bool Untouched() => acl is null ? NativeFiles.Probe(downloads) == NativeFiles.Presence.Missing :
                        Permissions().SequenceEqual(acl) && File.GetAttributes(downloads) == flags && File.ReadAllText(marker) == "other";
                    var (release, first) = Apply("A");
                    check(!first.Changed && release.LeftAsChanged is ["block"] && first.State.Profiles is [{ Id: "B" }] &&
                        first.State.Controls is [{ Applied.ValueKind: System.Text.Json.JsonValueKind.True }] && OperationFiles.HashFile(receipt) == shared && Untouched(),
                        "Undo A leaves the shared download block changed and keeps B and its original receipt: " + reuse);
                    check(!Apply("B").Result.Restorable && !File.Exists(receipt) && Untouched(), "Undo B retires only the shared download receipt: " + reuse);
                    if (reuse == "folder") Directory.Delete(downloads, true);
                }
                if (reuse == "vacant") continue;

                ControlExecution.Apply(plan, store, _ => { });
                unblock = Unblock();
                var attempted = 0;
                ControlExecution.Apply(unblock, store, count => attempted = count);
                check(attempted == 1 && !File.Exists(receipt) && !Directory.Exists(downloads), "Unblock retires the receipt before the saved attempt is cleared");
                if (reuse == "folder") Directory.CreateDirectory(downloads);
                var data = reuse == "folder" ? marker : downloads;
                File.WriteAllText(data, "other");
                var replacement = store.Read(address);
                var access = Permissions();
                bool Intact() => !File.Exists(receipt) && store.Read(address).Unchanged(replacement) && Permissions().SequenceEqual(access) && File.ReadAllText(data) == "other";
                check(ControlExecution.Rollback(unblock, attempted, store).Length == 0 && Intact(), "Unblock recovery leaves the replacement " + reuse + " alone after receipt retirement");
                ControlExecution.Rollback(plan, 1, store);
                check(Intact(), "Later Undo leaves the replacement " + reuse + " alone after receipt retirement");
                File.Delete(data);
                if (reuse == "folder") Directory.Delete(downloads);
            }

            TweakControlRead FolderPolicy()
            {
                using var folder = FileLease.OpenPolicy(downloads);
                return FileAccessControl.Snapshot(new("file-acl", address.Target, "permissions"), folder);
            }
            Directory.CreateDirectory(downloads);
            var inherited = FolderPolicy().Value;
            Directory.Delete(downloads);
            foreach (var cut in new[] { "before created", "created", "active", "creating", "changed time", "foreign", "cancel reservation", "cancel created", "cancel created with stream" })
            {
                ControlExecution.Apply(plan, store, _ => { });
                var unblock = Unblock();
                ControlExecution.Apply(unblock, store, _ => { });
                var phase = cut switch { "foreign" or "creating" => "creating", "active" => "active", _ => "created" };
                void Stop(string _) => throw new IOException("Interrupted download folder recovery");
                OperationFiles.Writing = (path, bytes) =>
                {
                    if (path != receipt || OperationFiles.Deserialize<DownloadBlockerReceipt>(bytes).Phase != phase) return;
                    if (cut is "active" or "before created" or "cancel reservation") Stop(path);
                    else OperationFiles.Written = Stop;
                };
                try { ControlExecution.Rollback(unblock, 1, store); throw new InvalidDataException("Missed interruption at " + cut); }
                catch (InvalidOperationException error) when (error.Message.Contains("Interrupted download folder recovery")) { }
                finally { OperationFiles.Writing = null; OperationFiles.Written = null; }
                if (cut == "cancel created with stream")
                {
                    var created = OperationFiles.Read<DownloadBlockerReceipt>(receipt);
                    File.WriteAllBytes(downloads + ":extra", originalStreams);
                    File.SetAttributes(downloads, (FileAttributes)created.Attributes);
                    check(created.Phase == "created" && (uint)File.GetAttributes(downloads) == created.Attributes && !Directory.EnumerateFileSystemEntries(downloads).Any(),
                        "Only a named stream was added to the newly created download folder");
                    foreach (var attempt in new[] { "Undo", "Repeated Undo", "Resumed Undo" })
                    {
                        if (attempt == "Resumed Undo" && Directory.Exists(downloads)) OperationFiles.Write(receipt, created with { Phase = "restoring" });
                        ControlExecution.Rollback(plan, 1, store);
                        check(Directory.Exists(downloads) && File.ReadAllBytes(downloads + ":extra").SequenceEqual(originalStreams) &&
                            OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase == "retained" && ControlValues.Equal(inherited, FolderPolicy().Value),
                            attempt + " keeps the download folder stream and restores inherited permissions");
                    }
                    continue;
                }
                if (cut is "cancel reservation" or "cancel created")
                {
                    ControlExecution.Rollback(plan, 1, store);
                    check(!Directory.Exists(downloads) && !File.Exists(receipt), "Undo removes the protected download folder after " + cut);
                    continue;
                }
                if (cut == "foreign")
                {
                    Directory.CreateDirectory(downloads);
                    var other = FolderPolicy();
                    check(ControlExecution.Rollback(unblock, 1, store).Length == 0 && FolderPolicy().Same(other),
                        "Recovery leaves a foreign folder that appeared after the creation intent untouched");
                    ControlExecution.Rollback(plan, 1, store);
                    check(!File.Exists(receipt) && FolderPolicy().Same(other), "Undo leaves the foreign download folder untouched");
                    Directory.Delete(downloads);
                    continue;
                }
                if (cut == "changed time") Directory.SetCreationTimeUtc(downloads, DateTime.UtcNow.AddDays(-1));
                ControlExecution.Rollback(unblock, 1, store);
                var recovered = store.Read(address);
                var finishedBlock = OperationFiles.Read<DownloadBlockerReceipt>(receipt);
                check(recovered.Value.GetBoolean() && !recovered.LostLease && finishedBlock.Phase == "active" && ControlValues.Equal(inherited, finishedBlock.Original!.Value),
                    "Unblock recovery finishes the download folder restriction after interruption at " + cut);
                ControlExecution.Rollback(plan, 1, store);
                check(!Directory.Exists(downloads) && !File.Exists(receipt), "Undo removes the recovered download folder and receipt after interruption at " + cut);
            }

            foreach (var cut in new[] { "held", "reserved", "replaced", "stream" })
            {
                var target = Path.Combine(root, cut + ".txt");
                File.WriteAllText(target, "reviewed");
                var review = Path.Combine(reviews, cut + "-review.json");
                var journal = Path.Combine(operations, cut + "-journal.json");
                OperationFiles.Write(review, engine.Preview(authority.AppId, identityHash, [target], true));
                var hash = OperationFiles.HashFile(review);
                FileStream? held = null;
                string? backup = null;
                byte[]? checkpointBytes = null;
                string? stepsId = null;
                OperationFiles.Writing = (path, bytes) =>
                {
                    if (path != journal || backup is not null) return;
                    var saved = OperationFiles.Deserialize<FileCleanupJournal>(bytes);
                    var entry = saved.Entries.Single();
                    if (cut is "held" or "stream" && entry.BackupHash is null || cut == "replaced" && saved.Status != "deleting") return;
                    backup = entry.BackupPath;
                    stepsId = cut == "reserved" ? saved.StepsId : null;
                    checkpointBytes = cut == "reserved" ? bytes : System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(FileCleanupLog.Read(path), OperationFiles.Json);
                    if (cut == "held") held = File.OpenRead(backup);
                    else if (cut == "stream") File.WriteAllBytes(backup + ":extra", originalStreams);
                    else
                    {
                        if (cut == "replaced") File.Move(backup, backup + ".old");
                        File.WriteAllText(backup, "other");
                    }
                    if (cut != "reserved") throw new IOException("Interrupted backup");
                };
                try
                {
                    var stopped = engine.Apply(review, hash, journal);
                    if (cut == "stream")
                    {
                        check(stopped.Entries.Single().Error?.Split(Environment.NewLine) is ["Interrupted backup", var line] &&
                            line == FileCleanupEngine.KeptAtRestore + backup + " was kept.", "Failed Apply names the kept backup alongside the original error");
                        var kept = engine.Restore(journal);
                        var retained = kept.Entries.Single();
                        check(stopped.Status == "needsReconciliation" && kept.Status == "restored" && retained.Status == "backedUp" &&
                            retained.BackupPath == backup && retained.Error?.StartsWith(FileCleanupEngine.KeptAtRestore + backup) == true &&
                            File.ReadAllBytes(backup + ":extra").SequenceEqual(originalStreams), "Undo keeps a backup with a new stream and finishes recovery");
                    }
                    OperationFiles.WriteBytes(journal, checkpointBytes!);
                    if (stepsId is not null) File.WriteAllText(FileCleanupLog.StepsPath(journal), stepsId + "\n");
                    var retry = engine.Apply(review, hash, journal);
                    var undo = engine.Restore(journal);
                    var blocked = FileCleanupLog.Read(journal);
                    var recorded = blocked.Entries.Single();
                    if (cut == "stream")
                    {
                        check(retry.Status == "applied" && undo.Status == "restored" && recorded.BackupPath != backup &&
                            File.ReadAllText(target) == "reviewed" && File.ReadAllBytes(backup + ":extra").SequenceEqual(originalStreams),
                            "Retry uses a fresh backup and Undo leaves the stream backup intact");
                        continue;
                    }
                    check(OperationFiles.Deserialize<FileCleanupJournal>(checkpointBytes!).SchemaVersion == (cut == "reserved" ? 3 : 2) && blocked.SchemaVersion == 2 &&
                        stopped.Status == "needsReconciliation" && retry.Status == "needsReconciliation" && undo.Status == "needsReconciliation" &&
                        backup is not null && recorded.BackupPath == backup && recorded.Error?.Contains(backup) == true && File.ReadAllText(target) == "reviewed" &&
                        (cut == "held" ? held!.Length > 0 && File.Exists(backup) : File.ReadAllText(backup) == "other"),
                        "Retry and undo keep the " + cut + " backup path and leave unrelated files alone");
                }
                finally { OperationFiles.Writing = null; held?.Dispose(); }
                if (cut == "replaced")
                {
                    var flags = File.GetAttributes(target);
                    File.SetAttributes(target, flags | FileAttributes.Hidden);
                    check(engine.Restore(journal).Status == "needsReconciliation" && File.ReadAllText(backup!) == "other",
                        "Undo of a changed original refuses a replacement backup");
                    File.Move(backup!, backup + ".other");
                    File.Move(backup + ".old", backup!);
                    var retirement = File.ReadAllBytes(journal);
                    var kept = engine.Restore(journal);
                    check(kept.Status == "restored" && kept.Entries.Single().Status == "backedUp" && File.Exists(backup) &&
                        File.GetAttributes(target) == (flags | FileAttributes.Hidden) && kept.Entries.Single().Error?.StartsWith(FileCleanupEngine.KeptAtRestore + target) == true,
                        "Undo keeps the valid backup and the user's attribute change when retirement resumes");
                    OperationFiles.WriteBytes(journal, retirement);
                    File.SetAttributes(target, flags);
                }
                else if (cut == "reserved") File.Move(backup!, backup + ".other");
                var settled = engine.Restore(journal);
                check(settled.Status == "restored" && !File.Exists(backup) && File.Exists(target) && File.ReadAllText(target) == "reviewed" && FileCleanupLog.Read(journal).Entries.Single().BackupHash is null,
                    "Undo finishes retiring the " + cut + " backup once the path is clear");
            }
#endif

            var checkpointRoot = Path.Combine(root, "Creation checkpoint");
            Directory.CreateDirectory(checkpointRoot);
            File.WriteAllText(Path.Combine(checkpointRoot, "data.txt"), "checkpoint data");
            var checkpointPreview = engine.Preview(authority.AppId, identityHash, [checkpointRoot], true);
            var checkpointPath = Path.Combine(reviews, "checkpoint-preview.json");
            var checkpointJournal = Path.Combine(operations, "checkpoint-journal.json");
            OperationFiles.Write(checkpointPath, checkpointPreview);
            var checkpoint = engine.Apply(checkpointPath, OperationFiles.HashFile(checkpointPath), checkpointJournal);
            check(checkpoint.Status == "applied", "Creation-checkpoint fixture has a complete verified backup");
            var directoryEntry = checkpoint.Entries.Single(entry => entry.Original.Directory);
            directoryEntry.Status = "restoreIntent";
            OperationFiles.Write(checkpointJournal, checkpoint);
            using (var created = FileLease.Create(checkpointRoot, true)) created.RestoreData(directoryEntry.BackupPath, directoryEntry.Original);
            check(directoryEntry.RestoredIdentity is null, "The interrupted checkpoint preserves missing directory identity evidence");
            var checkpointResult = engine.Restore(checkpointJournal);
            using (var recovered = FileLease.Open(checkpointRoot))
                check(checkpointResult.Status == "restored" && directoryEntry.Original.SameRestorableData(recovered.Capture()) && File.ReadAllText(Path.Combine(checkpointRoot, "data.txt")) == "checkpoint data",
                    "Recovery after directory creation verifies existing backup-equivalent data before completing children and metadata");
        }
        finally
        {
            foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "File validation removes its reviewed, backup and mirror fixtures");
    }
}
