using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class InheritedPermissionChecks
{
    sealed record EarlierEntry(FileSnapshot Original, string BackupPath, string? BackupHash, string Status, string? Error,
        string? RestoreStagingPath, FileIdentity? RestoredIdentity, bool DirectoryMetadataRestored);
    sealed record EarlierJournal(int SchemaVersion, string PreviewPath, string ReviewHash, FileCleanupPreview Preview,
        EarlierEntry[] Entries, string Status, DateTime UpdatedAtUtc);

    public static void Run(Action<bool, string> check)
    {
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        RoundTrip(check, "LocalAppData", local, explicitDefault: true, probe: false);
        RoundTrip(check, "ProgramData", Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), explicitDefault: false, probe: true);
        RoundTrip(check, "Program Files", Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), explicitDefault: false, probe: false);
#if GOVERNOR_TEST_HOOKS
        foreach (var cut in new[] { "backup", "verification", "stage" }) InterruptedCreation(check, cut);
        foreach (var retry in new[] { "Apply", "Undo" }) InterruptedCreation(check, "verifying", retry);
        foreach (var stage in new[] { "recorded", "reserved" }) InterruptedCreation(check, "stage", stage);
        foreach (var occupant in new[] { "directory", "file" }) InterruptedCreation(check, "path", occupant);
        CheckCopy(check, hold: false);
        CheckCopy(check, hold: true);
        CheckCopy(check, hold: true, restore: true);
        UnfilledRestoreFile(check, "held");
#endif
        RefusedCopy(check);
        UnfilledRestoreFile(check, "owned");
        UnfilledRestoreFile(check, "replaced");
        UnfilledRestoreFile(check, "unrecorded");
        UnfilledRestoreFile(check, "stream");
    }

    static CleanupAuthority Authority(string name) => new()
    {
        AppId = "fixture:" + name, ProviderIdentityHash = new string('F', 64), Owner = OperationOwner.Current(),
        ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
    };

    static string Operations(string root, string deny = "")
    {
        var operations = Path.Combine(root, "operations");
        var security = new DirectorySecurity();
        security.SetSecurityDescriptorSddlForm("O:BAD:P" + deny + "(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;OW)(A;OICI;0x1200a9;;;" + WindowsIdentity.GetCurrent().User!.Value + ")");
        Directory.CreateDirectory(operations).SetAccessControl(security);
        return operations;
    }

    static string Location(string root, string location)
    {
        var own = Sddl(location);
        var inheritable = Regex.IsMatch(own, @"\(A;[A-Z]*OI") && Regex.IsMatch(own, @"\(A;[A-Z]*CI");
        if (!inheritable || (BitConverter.ToUInt16(Read(location), 2) & 0x400) == 0 || !string.Equals(Path.GetPathRoot(Path.GetFullPath(location)), Path.GetPathRoot(Path.GetFullPath(root)), StringComparison.OrdinalIgnoreCase))
        {
            var parent = Path.Combine(root, "location");
            var mirror = new DirectorySecurity();
            mirror.SetSecurityDescriptorSddlForm("D:P" + (inheritable ? Aces(own, "ID") : Regex.Replace(Aces(own, "ID|OI|CI|IO"), @"\(([A-Z]+);;", "($1;OICI;")));
            Directory.CreateDirectory(parent).SetAccessControl(mirror);
            return parent;
        }
        return location;
    }

    static void RoundTrip(Action<bool, string> check, string name, string location, bool explicitDefault, bool probe)
    {
        var root = TestFixtures.InheritingRoot("inherited-" + name.Replace(" ", "-").ToLowerInvariant());
        var parent = Location(root, location);
        var app = Path.Combine(parent, "RooIndustriesInheritedFixture-" + Guid.NewGuid().ToString("N"));
        var data = Path.Combine(app, "data");
        var file = Path.Combine(data, "settings.txt");
        var made = Path.Combine(app, "defaults.txt");
        var authority = Authority("inherited-" + name);
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            var operations = Operations(root);
            Directory.CreateDirectory(data);
            File.WriteAllText(file, "inherited " + name);
            if (explicitDefault)
            {
                File.WriteAllText(made, "defaults " + name);
                SetDacl(made, "D:" + Aces(Sddl(location), "ID|OI|CI|IO"));
            }
            var inheritedOnly = new[] { app, data, file }.All(path => Regex.Matches(Sddl(path), @"\(A;[A-Z]*ID[A-Z]*;").Count > 0 && !Regex.IsMatch(Sddl(path), @"\((A|D);(?![A-Z]*ID)[A-Z]*;"));
            var madeShape = !explicitDefault || !Sddl(made).Contains("ID;", StringComparison.Ordinal) && !Sddl(made).Contains("D:P", StringComparison.Ordinal);
            check(inheritedOnly && madeShape, "The " + name + " fixture's folder and file carry only inherited permissions" + (explicitDefault ? " and its defaults file carries only the location's own entries, unprotected" : "") + (parent == location ? "" : ", in a folder carrying the location's entries") + ": " + Sddl(file));
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            var preview = engine.Preview(authority.AppId, authority.ProviderIdentityHash, [app], true);
            OperationFiles.Write(review, preview);
            var before = probe ? DataRootHarness.Standard("open-write", operations) : "";
#if GOVERNOR_TEST_HOOKS
            var during = "not run";
            if (probe) FileCleanupEngine.Verifying = path => { if (during == "not run" && File.Exists(path)) during = DataRootHarness.Standard("open-write", operations); };
#endif
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var after = probe ? DataRootHarness.Standard("open-write", operations) : "";
            var gone = !Directory.Exists(app);
            var earlier = OperationFiles.Read<EarlierJournal>(journal);
            check(earlier.SchemaVersion == 1 && earlier.Entries.All(entry => entry.Status == "deleted" && entry.BackupHash == OperationFiles.HashFile(entry.BackupPath)),
                "The earlier version can read the completed " + name + " cleanup and verify every backup before Undo");
            var restored = engine.Restore(journal);
            var exact = preview.Files.Where(saved => !File.Exists(saved.Path) && !Directory.Exists(saved.Path) || !Read(saved.Path).SequenceEqual(saved.Security)).Select(saved => Path.GetFileName(saved.Path)).ToArray();
            var content = File.Exists(file) && File.ReadAllText(file) == "inherited " + name && (!explicitDefault || File.ReadAllText(made) == "defaults " + name);
            check(applied.Status == "applied" && gone && restored.Status == "restored" && exact.Length == 0 && content,
                "A reviewed cleanup of an app folder under " + name + (explicitDefault ? ", with a file made with the location's defaults," : "") + " whose entries inherit their permissions finishes, and Undo puts every entry back with the saved permissions byte for byte: applied " +
                applied.Status + ", gone " + gone + ", undo " + restored.Status + ", differ " + string.Join(", ", exact) + ", content " + content +
                ", reason " + string.Join("; ", applied.Entries.Select(entry => entry.Error).OfType<string>()) + ", undo reason " + string.Join(" | ", restored.Entries.Select(entry => entry.Error).OfType<string>()));
            if (probe)
            {
#if GOVERNOR_TEST_HOOKS
                check(Closed(during), "A standard account cannot open any file in operations for write while Apply checks a backup copy of a ProgramData app file: " + during);
#endif
                check(Closed(before), "A standard account cannot open any file in operations for write before Apply of a ProgramData app folder: " + before);
                check(Closed(after), "A standard account cannot open any file in operations for write after Apply of a ProgramData app folder: " + after);
                foreach (var undo in new[] { false, true })
                {
                    var plan = engine.Preview(authority.AppId, authority.ProviderIdentityHash, [file], true);
                    var path = Path.Combine(operations, plan.OperationId + ".json");
                    var saved = Path.Combine(operations, plan.OperationId + "-journal.json");
                    OperationFiles.Write(path, plan);
                    var entry = earlier.Entries.Single(item => item.Original.Path == file);
                    var backup = Path.Combine(operations, "file-backup-" + Guid.NewGuid().ToString("N"));
                    File.Copy(entry.BackupPath, backup);
                    var old = entry with { Original = plan.Files.Single(), BackupPath = backup, Status = "backedUp" };
                    OperationFiles.Write(saved, new EarlierJournal(1, path, OperationFiles.HashFile(path), plan, [old], "preparing", DateTime.UtcNow));
                    if (undo)
                    {
                        File.WriteAllText(backup, "other");
                        var blocked = engine.Apply(path, OperationFiles.HashFile(path), saved);
                        var refused = engine.Restore(saved);
                        check(blocked.Status == "needsReconciliation" && refused.Status == "needsReconciliation" && refused.Entries.Single().BackupHash == old.BackupHash &&
                            File.ReadAllText(backup) == "other" && File.ReadAllText(file) == "inherited " + name, "Retry and Undo refuse a mismatched earlier backup and keep its record");
                        File.Copy(entry.BackupPath, backup, true);
                    }
                    var retried = undo || engine.Apply(path, OperationFiles.HashFile(path), saved).Status == "applied" && !File.Exists(file);
                    check(retried && engine.Restore(saved).Status == "restored" && !File.Exists(backup) && File.ReadAllText(file) == "inherited " + name,
                        (undo ? "Undo after a mismatch" : "Retry then Undo") + " retires the earlier version's verified backup without an identity");
                }
            }
        }
        finally
        {
#if GOVERNOR_TEST_HOOKS
            FileCleanupEngine.Verifying = null;
#endif
            if (Directory.Exists(app)) Directory.Delete(app, true);
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(app) && !Directory.Exists(root), "The " + name + " permissions fixture is removed");
    }

#if GOVERNOR_TEST_HOOKS
    internal static void StopBeforeIdentity(string cut, string review, string journal)
    {
        var engine = new FileCleanupEngine(() => Authority("interrupted-creation"));
        if (cut == "verifying") FileCleanupEngine.Verifying = _ => Environment.Exit(73);
        OperationFiles.Writing = (path, bytes) =>
        {
            if (path != journal) return;
            var next = OperationFiles.Deserialize<FileCleanupJournal>(bytes);
            if (cut == "path" && next.Entries.Any(entry => entry.RestoreStagingPath is not null)) OperationFiles.Written = _ => Environment.Exit(73);
            if (cut == "backup" && next.Entries.Any(entry => entry.BackupIdentity is not null) ||
                cut == "verification" && next.VerificationCopies?.Values.Any(identity => identity is not null) == true ||
                cut == "stage" && next.Entries.Any(entry => entry.RestoreStagingPath is not null && entry.RestoredIdentity is not null))
                Environment.Exit(73);
        };
        if (cut is "stage" or "path") engine.Restore(journal);
        else engine.Apply(review, OperationFiles.HashFile(review), journal);
    }

    static void InterruptedCreation(Action<bool, string> check, string cut, string? scenario = null)
    {
        var root = TestFixtures.InheritingRoot("interrupted-creation");
        var app = cut == "verifying"
            ? Path.Combine(Location(root, Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData)), "RooIndustriesCheckCopyFixture-" + Guid.NewGuid().ToString("N"))
            : Path.Combine(root, "app");
        try
        {
            Directory.CreateDirectory(app);
            var file = Path.Combine(app, "data.txt");
            File.WriteAllText(file, "original");
            if (cut == "path") Directory.SetLastWriteTimeUtc(app, DateTime.UtcNow.AddDays(-1));
            var operations = Operations(root);
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            var authority = Authority("interrupted-creation");
            var engine = new FileCleanupEngine(() => authority);
            if (cut == "verifying")
            {
                File.WriteAllText(file + ":extra", "stream");
                SetDacl(file, "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;0x12019f;;;BU)");
                bool Intact(string path) => File.ReadAllBytes(path).AsSpan().SequenceEqual("original"u8) &&
                    File.ReadAllBytes(path + ":extra").AsSpan().SequenceEqual("stream"u8);
                OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [file], true));
                var exit = DataRootHarness.Child(["--stop-before-identity", cut, review, journal]).Exit;
                var recorded = OperationFiles.Read<FileCleanupJournal>(journal).VerificationCopies!.Single();
                var copy = FileCleanupEngine.VerificationPath(journal, recorded.Key);
                check(exit == 73 && recorded.Value == FileLease.IdentityOf(copy) && Intact(file) && Intact(copy) &&
                    DataRootHarness.Standard("open-write", operations).Contains("OPENED " + Path.GetFileName(copy), StringComparison.Ordinal),
                    $"The interrupted ProgramData verification copy is writable by a standard account before {scenario}");
                var apply = scenario == "Apply";
                var recovered = apply ? engine.Apply(review, OperationFiles.HashFile(review), journal) : engine.Restore(journal);
                check(recovered.Status == (apply ? "applied" : "restored") && !Path.Exists(copy) &&
                    OperationFiles.Read<FileCleanupJournal>(journal).VerificationCopies is null,
                    $"{scenario} removes the interrupted verification copy with its named stream and clears the journal entry");
                check((!apply || engine.Restore(journal).Status == "restored") && Intact(file),
                    $"The source bytes and named stream survive interrupted verification and {(apply ? "Apply then Undo" : "Undo")}");
                return;
            }
            var occupant = scenario;
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [app], true));
            if (cut is "stage" or "path") engine.Apply(review, OperationFiles.HashFile(review), journal);
            var stopped = DataRootHarness.Child(["--stop-before-identity", cut, review, journal]);
            var saved = OperationFiles.Read<FileCleanupJournal>(journal);
            var entry = saved.Entries.Single(item => !item.Original.Directory);
            var reserved = cut switch
            {
                "path" => saved.SchemaVersion == 2 && entry.RestoredIdentity is null && entry.RestoreStagingPath is { } path && !Path.Exists(path),
                "stage" => saved.SchemaVersion == 2 && entry.RestoredIdentity is null && File.Exists(entry.RestoreStagingPath),
                "verification" => saved.VerificationCopies is { Count: 1 } copies && copies.Single().Value is null &&
                    Directory.Exists(FileCleanupEngine.VerificationPath(journal, copies.Single().Key)),
                _ => saved.Entries.Any(item => item.BackupIdentity is null && File.Exists(item.BackupPath))
            };
            if (cut == "path")
            {
                var stage = entry.RestoreStagingPath!;
                var data = occupant == "directory" ? Path.Combine(Directory.CreateDirectory(stage).FullName, "child") : stage;
                var contents = occupant == "directory" ? "child" : "";
                File.WriteAllText(data, contents);
                File.WriteAllText(stage + ":extra", "outside");
                var identity = FileLease.IdentityOf(stage);
                var result = engine.Restore(journal);
                var parent = result.Entries.Single(item => item.Original.Directory);
                check(stopped.Exit == 73 && reserved && result.Status == "needsReconciliation" && parent.Error is not null &&
                    parent.RetainedStages is null && !parent.DirectoryMetadataRestored && Directory.GetLastWriteTimeUtc(app).ToFileTimeUtc() != parent.Original.LastWriteTime &&
                    FileLease.IdentityOf(stage) == identity && File.ReadAllText(data) == contents && File.ReadAllText(stage + ":extra") == "outside",
                    "Undo leaves a foreign " + occupant + " at the saved staging path and the parent metadata alone");
                return;
            }
            if (occupant is not null)
            {
                var stage = entry.RestoreStagingPath!;
                var identity = FileLease.IdentityOf(stage);
                if (occupant == "recorded")
                {
                    entry.RestoredIdentity = identity;
                    OperationFiles.Write(journal, saved);
                }
                File.WriteAllText(stage + ":extra", "outside");
                OperationFiles.Written = path =>
                {
                    if (path == journal && OperationFiles.Read<FileCleanupJournal>(journal).Entries.Any(item => item.RetainedStages is not null))
                        throw new IOException("Interrupted after keeping the stage");
                };
                try { engine.Restore(journal); }
                catch (IOException error) when (error.Message == "Interrupted after keeping the stage") { }
                finally { OperationFiles.Written = null; }
                var checkpoint = OperationFiles.Read<FileCleanupJournal>(journal);
                var aside = Path.Combine(root, "kept");
                File.Move(stage, aside);
                if (occupant == "reserved") FileLease.CreateProtected(stage, false).Dispose();
                File.WriteAllText(stage + ":extra", "other");
                var retry = engine.Restore(journal);
                check(stopped.Exit == 73 && reserved && checkpoint.SchemaVersion == 2 && checkpoint.Entries.Any(item => item.RetainedStages is not null) &&
                    retry.Status == "needsReconciliation" && retry.Entries.Single(item => item.Original.Directory).RetainedStages?[Path.GetFileName(stage)] == identity &&
                    File.ReadAllText(stage + ":extra") == "other", "Undo refuses a different file at the retained staging name (" + occupant + ")");
                File.Delete(stage);
                File.Move(aside, stage);
                check(engine.Restore(journal) is { Status: "restored", SchemaVersion: 1 } && engine.Restore(journal).Status == "restored" &&
                    File.ReadAllText(file) == "original" && File.ReadAllText(stage + ":extra") == "outside",
                    "Undo keeps a nested staging file with a new stream and finishes restoring its parent after interruption");
                return;
            }
            var restored = engine.Restore(journal);
            check(stopped.Exit == 73 && reserved && restored.SchemaVersion == 1 && restored.Status == "restored" &&
                Directory.GetFileSystemEntries(app).SequenceEqual([file]) && File.ReadAllText(file) == "original" &&
                !Directory.EnumerateFileSystemEntries(operations, "*-verify-*").Any() &&
                (cut == "stage" ? restored.Entries.Single(item => item.Original.Directory).DirectoryMetadataRestored :
                    !Directory.EnumerateFiles(operations, "file-backup-*").Any()),
                $"Undo finishes after stopping before the {cut} identity save: exit {stopped.Exit}, reserved {reserved}, status {restored.Status} {stopped.Output}");
        }
        finally { DataRootHarness.Delete(app, root); }
    }

    static void CheckCopy(Action<bool, string> check, bool hold, bool restore = false)
    {
        var name = restore ? "restore" : hold ? "held" : "planted";
        var root = TestFixtures.InheritingRoot("check-copy-" + name);
        var app = Path.Combine(Location(root, Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData)), "RooIndustriesCheckCopyFixture-" + Guid.NewGuid().ToString("N"));
        var file = Path.Combine(app, "settings.txt");
        var target = Path.Combine(root, "target");
        var signal = Path.Combine(DataRootHarness.Local, "RooIndustriesDataFix-hold-" + Guid.NewGuid().ToString("N"));
        var authority = Authority("check-copy-" + name);
        var product = new CleanupApplication { AppId = authority.AppId, DisplayName = name, Publisher = null, InstallLocation = app, PackageFamilyName = null };
        var engine = new ApplicationCleanup(() => new(Path.Combine(root, "queue.json"), authority, product, [], true), [], []);
        var batch = new CleanupBatch((_, _) => engine);
        Task<string>? holder = null;
        try
        {
            var operations = Operations(root);
            Directory.CreateDirectory(app);
            File.WriteAllText(file, name);
            Directory.CreateDirectory(target);
            File.WriteAllText(Path.Combine(target, "kept.txt"), "kept");
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            var files = engine.Preview(review, [engine.Scan(CancellationToken.None).Candidates.Single().ItemId], true, true).Files!;
            var plan = Path.Combine(operations, "batch.json");
            CleanupBatch.Preview(plan, [new(review, OperationFiles.HashFile(review), Path.Combine(operations, "app.json"))]);
            var hash = OperationFiles.HashFile(plan);
            CleanupBatchJournal Retry() => restore ? batch.Restore(journal) : batch.Apply(plan, hash, journal);
            var before = DataRootHarness.Standard("open-write", operations);
            string scratch = "", planted = "not run", late = "not run";
            FileCleanupEngine.Verifying = path =>
            {
                if (scratch.Length == 0 && Directory.Exists(path))
                {
                    scratch = path;
                    if (!hold) planted = DataRootHarness.Standard("plant-owned", path, target);
                    else
                    {
                        holder = Task.Run(() => DataRootHarness.Standard("hold", Path.Combine(path, "held.txt"), signal));
                        for (var index = 0; index < 300 && DataRootHarness.Read(signal + ".ready") is null; index++) Thread.Sleep(100);
                        planted = DataRootHarness.Read(signal + ".ready") ?? "not held";
                    }
                }
                else if (!hold && path == scratch && late == "not run") late = DataRootHarness.Standard("plant", path, "late.txt|late");
            };
            var applied = batch.Apply(plan, hash, journal);
            FileCleanupEngine.Verifying = null;
            var reason = string.Join("; ", applied.Entries.Select(entry => entry.Error).OfType<string>());
            var left = Directory.GetFileSystemEntries(operations, "*verify-*");
            var leftNames = string.Join(", ", left.SelectMany(entry => DataRootHarness.Names(entry).Select(child => Path.GetFileName(entry) + "\\" + child).Prepend(Path.GetFileName(entry))));
            if (!hold)
            {
                var after = DataRootHarness.Standard("open-write", operations);
                bool kept;
                try { kept = Directory.GetFiles(target).Length == 1 && File.ReadAllText(Path.Combine(target, "kept.txt")) == "kept"; }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { kept = false; }
                check(planted == "PLANTED CONVERTED" && late.StartsWith("DENIED", StringComparison.Ordinal) && left.Length == 0 && kept,
                    "A standard account plants an owner-only file, a folder and a junction in a ProgramData folder's backup check copy while it carries the source permissions, cannot write into it after the compare, and Apply removes everything planted without touching the junction's target: planted " + planted + ", after the compare " + late + ", left " + leftNames + ", target kept " + kept + ", apply " + applied.Status + ", reason " + reason);
                check(Closed(before) && Closed(after), "A standard account cannot open any file in operations for write before or after Apply when it planted items in a ProgramData folder's backup check copy: before " + before + ", after " + after);
            }
            else
            {
                var untouched = File.Exists(file) && File.ReadAllText(file) == name;
                bool Shown(CleanupBatchJournal state) => (state.Entries.Single().Error ?? "").Split(Environment.NewLine).Any(line => line.StartsWith(FileCleanupEngine.StoppedAt + scratch + ": ", StringComparison.Ordinal));
                var again = Retry();
                var pending = OperationFiles.Read<FileCleanupJournal>(files.JournalPath);
                var kept = Directory.GetFileSystemEntries(operations, "*verify-*").Length;
                var expected = restore ? pending.Status == "needsReconciliation" && File.ReadAllText(file) == name : pending.Status == "applied" && !Directory.Exists(app);
                check(expected && pending.SchemaVersion == 2 && pending.VerificationCopies?.Count == 1 && kept == 1 && again.Status == "needsReconciliation" && CleanupBatch.HasRestorableEntries(again) &&
                    Shown(again),
                    $"The {name} cleanup names the held copy and remains retryable after {(restore ? "Restore leaves the app intact" : "Apply removes the app")}: {again.Status}, copies {kept}, {again.Entries.Single().Error}");
                File.WriteAllText(signal + ".release", "");
                var released = holder?.Wait(60000) == true ? holder.Result : "not released";
                var last = Retry();
                var rest = Directory.GetFileSystemEntries(operations, "*verify-*");
                check(planted == "HELD" && applied.Status == "needsReconciliation" && scratch.Length > 0 && Shown(applied) && untouched,
                    "A standard account that plants a file in a ProgramData folder's backup check copy and holds it open without delete sharing makes Apply fail and name the copy, and the app is untouched: held " + planted + ", apply " + applied.Status + ", reason " + reason + ", copy " + scratch + ", left " + leftNames + ", app untouched " + untouched);
                var settled = OperationFiles.Read<EarlierJournal>(files.JournalPath);
                var recorded = OperationFiles.Read<ApplicationCleanupJournal>(Path.Combine(operations, "app.json"));
                check(settled.Status == last.Status && settled.Entries.All(entry => entry.Error is null) && recorded.FileStatus == last.Status,
                    $"After release the {name} cleanup records the same outcome throughout: batch {last.Status}, app files {recorded.FileStatus}, files {settled.Status}, errors {settled.Entries.Count(entry => entry.Error is not null)}");
                check(released.Contains("RELEASED", StringComparison.Ordinal) && last.Status == (restore ? "restored" : "applied") && rest.Length == 0 &&
                    settled.SchemaVersion == 1 && !File.ReadAllText(files.JournalPath).Contains("\"verificationCopies\"", StringComparison.Ordinal) &&
                    (restore ? File.ReadAllText(file) == name && !CleanupBatch.HasRestorableEntries(last) : !Directory.Exists(app)),
                    $"After release the {name} cleanup removes its check copy through the batch: {released}, {last.Status}, left {string.Join(", ", rest.Select(Path.GetFileName))}");
                if (!restore)
                {
                    var sibling = Path.ChangeExtension(files.JournalPath, null) + "-verify-" + Guid.NewGuid().ToString("N");
                    var others = new[] { scratch, sibling }.Select(path => Path.Combine(Directory.CreateDirectory(path).FullName, "other.txt")).ToArray();
                    foreach (var path in others) File.WriteAllText(path, "other");
                    pending.SchemaVersion = 1;
                    foreach (var entry in pending.Entries) entry.BackupIdentity = FileLease.IdentityOf(entry.BackupPath);
                    OperationFiles.Write(files.JournalPath, pending);
                    var retried = batch.Restore(journal);
                    check(retried.Status == "restored" && OperationFiles.Read<EarlierJournal>(files.JournalPath).SchemaVersion == 1 && others.All(path => File.Exists(path) && File.ReadAllText(path) == "other"),
                        "Retry leaves a replaced backup check folder and an unrelated folder with the same name pattern intact.");
                }
                check(Closed(before), "A standard account cannot open any file in operations for write before Apply when it holds a file it planted in a ProgramData folder's backup check copy: " + before);
            }
        }
        finally
        {
            FileCleanupEngine.Verifying = null;
            File.WriteAllText(signal + ".release", "");
            holder?.ContinueWith(_ => { }).Wait(60000);
            DataRootHarness.Delete(app, root, signal + ".ready", signal + ".release");
        }
        check(!Directory.Exists(app) && !Directory.Exists(root), "The " + name + " check copy fixture is removed");
    }
#endif

    static void RefusedCopy(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("refused-copy");
        var app = Path.Combine(Location(root, Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData)), "RooIndustriesRefusedCopyFixture-" + Guid.NewGuid().ToString("N"));
        var file = Path.Combine(app, "settings.txt");
        var authority = Authority("refused-copy");
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            var operations = Operations(root, "(D;;0x4;;;BA)");
            Directory.CreateDirectory(app);
            File.WriteAllText(file, "refused");
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [app], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var reason = string.Join("; ", applied.Entries.Select(entry => entry.Error).OfType<string>());
            var left = Directory.GetFileSystemEntries(operations).Select(Path.GetFileName).Where(name => name!.Contains("verify-") || name.StartsWith("file-backup-", StringComparison.Ordinal)).ToArray();
            var untouched = File.Exists(file) && File.ReadAllText(file) == "refused";
            check(applied.Status == "needsReconciliation" && reason.Contains(Path.Combine(operations, "journal-verify-"), StringComparison.OrdinalIgnoreCase) && reason.Contains("0xC0000022", StringComparison.Ordinal) && untouched && left.Length == 0,
                "When Windows refuses to create a ProgramData folder's backup check copy in operations, Apply fails naming the copy and the Windows error, deletes nothing and keeps no backup: apply " + applied.Status + ", reason " + reason + ", app untouched " + untouched + ", left " + string.Join(", ", left));
        }
        finally { DataRootHarness.Delete(app, root); }
        check(!Directory.Exists(app) && !Directory.Exists(root), "The refused check copy fixture is removed");
    }

    static void UnfilledRestoreFile(Action<bool, string> check, string kind)
    {
        var root = TestFixtures.InheritingRoot("unfilled-restore");
        var app = Path.Combine(root, "app");
        var file = Path.Combine(app, "settings.txt");
        var authority = Authority("unfilled-restore");
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            Directory.CreateDirectory(app);
            File.WriteAllText(file, "kept in the backup");
            if (kind == "held") File.SetAttributes(file, FileAttributes.Normal);
            var operations = Operations(root);
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [file], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var entry = applied.Entries.Single();
            var stage = Path.Combine(app, ".roo-industries-restore-" + Guid.NewGuid().ToString("N"));
            entry.RestoreStagingPath = stage;
            File.WriteAllBytes(stage, []);
            if (kind != "unrecorded") entry.RestoredIdentity = FileLease.IdentityOf(stage);
            if (kind == "replaced") File.Move(stage, Path.Combine(root, "original"));
            var owned = kind is "owned" or "held";
            var other = kind == "stream" ? stage + ":extra" : stage;
            if (!owned) File.WriteAllText(other, "other");
            OperationFiles.Write(journal, applied);
            var waited = true;
#if GOVERNOR_TEST_HOOKS
            if (kind == "held")
            {
                using var holder = NativeFiles.OpenEntry(stage, false);
                FileLease.ClassicDeletePath = stage;
                FileCleanupJournal waiting;
                try { waiting = engine.Restore(journal); }
                finally { FileLease.ClassicDeletePath = null; }
                waited = waiting.Status == "needsReconciliation" && waiting.SchemaVersion == 2 && waiting.Entries.Single().RestoreStagingPath == stage &&
                    NativeFiles.Probe(stage) == NativeFiles.Presence.DeletePending && !File.Exists(file);
            }
#endif
            var restored = engine.Restore(journal);
            var left = Directory.GetFiles(app, ".roo-industries-restore-*").Select(Path.GetFileName).ToArray();
            var back = File.Exists(file) && File.ReadAllText(file) == "kept in the backup";
            var kept = owned ? left.Length == 0 : left.Length == 1 && File.Exists(stage) && File.ReadAllText(other) == "other";
            check(applied.Status == "applied" && waited && restored.Status == "restored" && back && kept,
                "Undo recovers after a stop and removes only its own staging file (" + kind + "): applied " + applied.Status + ", waited " + waited + ", undo " + restored.Status + ", back " + back +
                ", left " + string.Join(", ", left) + ", undo reason " + string.Join(" | ", restored.Entries.Select(item => item.Error).OfType<string>()));
        }
        finally { Directory.Delete(root, true); }
    }

    static bool Closed(string output) => !output.Contains("OPENED", StringComparison.Ordinal) && Regex.IsMatch(output, @"CHECKED [1-9]");

    static string Aces(string sddl, string drop)
    {
        var dacl = sddl[(sddl.IndexOf("D:", StringComparison.Ordinal) + 2)..];
        var sacl = dacl.IndexOf("S:", StringComparison.Ordinal);
        if (sacl >= 0) dacl = dacl[..sacl];
        dacl = dacl[dacl.IndexOf('(')..];
        return Regex.Replace(dacl, @"\(([A-Z]+);([A-Z]*);", match => "(" + match.Groups[1].Value + ";" + Regex.Replace(match.Groups[2].Value, "(" + drop + ")", "") + ";");
    }

    static byte[] Read(string path)
    {
        using var handle = Open(path, 0x20000);
        GetKernelObjectSecurity(handle, 7, null, 0, out var needed);
        var bytes = new byte[needed];
        if (!GetKernelObjectSecurity(handle, 7, bytes, needed, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
        return bytes;
    }

    static string Sddl(string path)
    {
        if (!ConvertSecurityDescriptorToStringSecurityDescriptor(Read(path), 1, 7, out var text, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try { return Marshal.PtrToStringUni(text) ?? ""; } finally { LocalFree(text); }
    }

    static void SetDacl(string path, string sddl)
    {
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var descriptor, out var size)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            var bytes = new byte[size];
            Marshal.Copy(descriptor, bytes, 0, (int)size);
            using var handle = Open(path, 0x40000);
            if (!SetKernelObjectSecurity(handle, 4, bytes)) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally { LocalFree(descriptor); }
    }

    static SafeFileHandle Open(string path, uint access)
    {
        var handle = CreateFile(path, access, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
        return handle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetKernelObjectSecurity(SafeHandle handle, uint information, [Out] byte[]? descriptor, uint size, out uint needed);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetKernelObjectSecurity(SafeHandle handle, uint information, byte[] descriptor);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool ConvertSecurityDescriptorToStringSecurityDescriptor(byte[] descriptor, uint revision, uint information, out IntPtr text, out uint length);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string text, uint revision, out IntPtr descriptor, out uint size);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
}
