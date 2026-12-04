#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class JournalSaveChecks
{
    static bool Stops(string journal, string status, Action run)
    {
        var denied = new UnauthorizedAccessException("Access to the journal is denied.");
        var armed = true;
        OperationFiles.Writing = (path, bytes) =>
        {
            if (!string.Equals(path, Path.GetFullPath(journal), StringComparison.OrdinalIgnoreCase)) return;
            if (!armed) throw new IOException("A later save of the journal also failed.");
            if (!Encoding.UTF8.GetString(bytes).Contains("\"" + status + "\"", StringComparison.Ordinal)) return;
            armed = false;
            throw denied;
        };
        try { run(); return false; }
        catch (Exception error) { return ReferenceEquals(error, denied); }
        finally { OperationFiles.Writing = null; }
    }

    public static void Run(Action<bool, string> check)
    {
        RunProcessControls(check);
        RunFileCleanup(check);
        RunRestorePoint(check);
        RunRestorePointFrequency(check);
        RunFirmware(check);
        RunTimerWorker(check);
        RunTimerReleaseError(check);
        RunApplicationCleanup(check);
    }

    static void RunProcessControls(Action<bool, string> check)
    {
        var parent = Path.Combine(Path.GetTempPath(), "roo-industries-journal-save-" + Guid.NewGuid().ToString("N"));
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        try
        {
            probeJob.ReadLine(60000, "The ready probe");
            probe.PriorityClass = ProcessPriorityClass.Normal;
            var engine = new ProcessControlEngine(_ => false);
            (string Preview, string Hash, string Journal) Review(string name)
            {
                var directory = Path.Combine(parent, name);
                var preview = Path.Combine(directory, "preview.json");
                var desired = new Dictionary<string, JsonElement> { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") };
                OperationFiles.Write(preview, engine.Preview(probe.Id, desired));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            }
            string State(string journal)
            {
                probe.Refresh();
                return OperationFiles.Read<ProcessControlJournal>(journal).Changes.Single().Status + " " + probe.PriorityClass;
            }

            var apply = Review("apply");
            var stopped = Stops(apply.Journal, "applyIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            var state = State(apply.Journal);
            check(stopped && state == "pending Normal",
                "An Apply whose intent can't be saved stops with that error and its record still says the setting was never tried | got: " + state);
            stopped = Stops(apply.Journal, "applyIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            state = State(apply.Journal);
            check(stopped && state == "pending Normal",
                "A resumed Apply whose intent can't be saved stops the same way | got: " + state);
            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var undone = engine.Restore(apply.Journal);
            state = State(apply.Journal);
            check(undone.Status == "restored" && state == "pending BelowNormal",
                "Undo keeps another program's value on a setting the Apply never tried, even when it matches the proposal | got: "
                + undone.Status + " " + state);

            probe.PriorityClass = ProcessPriorityClass.Normal;
            var restore = Review("restore");
            engine.Apply(restore.Preview, restore.Hash, restore.Journal);
            stopped = Stops(restore.Journal, "restoreIntent", () => engine.Restore(restore.Journal));
            state = State(restore.Journal);
            check(stopped && state == "applied BelowNormal",
                "An Undo whose intent can't be saved stops with that error and its record still says the change is applied | got: " + state);
            var restored = engine.Restore(restore.Journal);
            state = State(restore.Journal);
            check(restored.Status == "restored" && state == "restored Normal", "The next Undo puts the original back | got: " + state);
        }
        finally
        {
            OperationFiles.Writing = null;
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
        }
        check(!Directory.Exists(parent), "Journal save validation removes its process and records");
    }

    static void RunFileCleanup(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-files");
        var identityHash = OperationFiles.Hash(Encoding.UTF8.GetBytes("journal save file fixture"));
        var authority = new CleanupAuthority
        {
            AppId = "fixture:journal-save", ProviderIdentityHash = identityHash, Owner = OperationOwner.Current(),
            RegistrationPresent = false, ProviderQueryComplete = true, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        try
        {
            var engine = new FileCleanupEngine(() => authority);
            (string Preview, string Hash, string Journal, string File) Review(string name)
            {
                var source = Path.Combine(root, name, "App files");
                Directory.CreateDirectory(source);
                var file = Path.Combine(source, "settings.txt");
                File.WriteAllText(file, name + " original");
                var preview = Path.Combine(root, name, "review.json");
                OperationFiles.Write(preview, engine.Preview(authority.AppId, identityHash, [source], true));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(root, name, "journal.json"), file);
            }
            string State(string journal, string file) =>
                string.Join(",", OperationFiles.Read<FileCleanupJournal>(journal).Entries.Select(entry => entry.Status)) + " " + (File.Exists(file) ? File.ReadAllText(file) : "gone");

            var apply = Review("apply");
            var stopped = Stops(apply.Journal, "deleteIntent", () => engine.Apply(apply.Preview, apply.Hash, apply.Journal));
            var state = State(apply.Journal, apply.File);
            check(stopped && state == "backedUp,backedUp apply original",
                "A file cleanup whose delete intent can't be saved stops with that error and never records a delete it didn't start | got: " + state);

            var restore = Review("restore");
            engine.Apply(restore.Preview, restore.Hash, restore.Journal);
            stopped = Stops(restore.Journal, "restoreIntent", () => engine.Restore(restore.Journal));
            state = State(restore.Journal, restore.File);
            check(stopped && state == "deleted,deleted gone",
                "A file cleanup Undo whose intent can't be saved stops with that error and its record still says the files are deleted | got: " + state);
            var restored = engine.Restore(restore.Journal);
            state = State(restore.Journal, restore.File);
            check(restored.Status == "restored" && state == "restored,restored restore original", "The next file cleanup Undo puts the files back | got: " + state);
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "Journal save validation removes its cleanup fixtures");
    }

    static void RunRestorePoint(Action<bool, string> check)
    {
        var directory = TestFixtures.InheritingRoot("journal-save-restore-point");
        try
        {
            var id = Guid.NewGuid().ToString("N");
            var preview = Path.Combine(directory, "preview.json");
            var journal = Path.Combine(directory, "journal.json");
            OperationFiles.Write(preview, new RestorePointPreview(OperationOwner.Current(), id, "Roo Industries settings " + id, [], null));
            var stopped = Stops(journal, "creating", () => RestorePoints.Create(preview, OperationFiles.HashFile(preview), journal));
            var saved = OperationFiles.Read<RestorePointJournal>(journal);
            check(stopped && saved is { Phase: "prepared", Sequence: 0 },
                "A restore point whose creating step can't be saved stops with that error before asking Windows, and its record never claims a creation that would block the next request | got: "
                + saved.Phase + " " + saved.Sequence);
        }
        finally { Directory.Delete(directory, true); }
        check(!Directory.Exists(directory), "Journal save validation removes its restore point records");
    }

    static void RunRestorePointFrequency(Action<bool, string> check)
    {
        var directory = TestFixtures.InheritingRoot("journal-save-restore-frequency");
        try
        {
            var settings = Path.Combine(directory, "settings.json");
            var store = FileTweakStore.Create(settings);
            var id = Guid.NewGuid().ToString("N");
            var plan = new RestorePointPreview(OperationOwner.Current(), id, "Roo Industries settings " + id, [], RestorePoints.FrequencyEngine(store).Preview("restore-point-" + id, [new("restore-point-frequency", "allow")]));
            var preview = Path.Combine(directory, "preview.json");
            var journal = Path.Combine(directory, "journal.json");
            OperationFiles.Write(preview, plan);
            var denied = new UnauthorizedAccessException("Access to the frequency review is denied.");
            OperationFiles.Writing = (path, _) =>
            {
                if (Path.GetFileName(path) != "frequency-review.json") return;
                File.WriteAllText(settings, "unreadable");
                throw denied;
            };
            Exception? thrown = null;
            try { RestorePoints.Create(preview, OperationFiles.HashFile(preview), journal, () => new FileTweakStore(settings)); }
            catch (Exception error) { thrown = error; }
            finally { OperationFiles.Writing = null; }
            var saved = OperationFiles.Read<RestorePointJournal>(journal);
            check(plan.Frequency is not null && ReferenceEquals(thrown, denied) && thrown.Data.Contains("RooIndustries.LaterError") && saved is { Phase: "prepared", Sequence: 0 },
                "A restore point whose frequency step fails and whose frequency cleanup then fails stops with the first error, before asking Windows | got: "
                + thrown?.GetType().Name + " " + thrown?.Message + " " + saved.Phase);
        }
        finally { Directory.Delete(directory, true); }
        check(!Directory.Exists(directory), "Journal save validation removes its restore point frequency records");
    }

    static void RunFirmware(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-firmware");
        try
        {
            var script = new FirmwareScript(Encoding.UTF8.GetBytes(FirmwareChecks.ExportText));
            var edits = new Dictionary<string, string> { [script.Questions.Single(q => q.Name == "Performance mode").Id] = "01", [script.Questions.Single(q => q.Name == "Startup delay").Id] = "7" };
            var provider = new FirmwareChecks.FixtureProvider();
            var flow = new FirmwareWorkflow(provider, root);
            var directory = flow.Load();
            var hash = flow.Review(directory, edits);
            var journal = Path.Combine(directory, "journal.json");
            var stopped = Stops(journal, "restartRequired", () => flow.Apply(directory, hash));
            var saved = OperationFiles.Read<FirmwareJournal>(journal);
            check(stopped && provider.ImportCalls == 1 && saved.Status == "importing",
                "A firmware import whose result and attention notes both can't be saved stops with the first error and keeps the import marked unfinished | got: " + saved.Status);
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "Journal save validation removes its firmware records");
    }

    static void RunTimerWorker(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-timer");
        try
        {
            var assembly = System.Reflection.Assembly.GetEntryAssembly()!.Location;
            var launch = Path.Combine(root, "launch.json");
            OperationFiles.Write(launch, new TimerLaunch(OperationOwner.Current(), Guid.NewGuid().ToString("N"), root, assembly, OperationFiles.HashFile(assembly)));
            var state = Path.Combine(root, "session.json");
            var denied = new UnauthorizedAccessException("Access to the timer state is denied.");
            var saves = 0;
            OperationFiles.Writing = (path, _) =>
            {
                if (!string.Equals(path, state, StringComparison.OrdinalIgnoreCase)) return;
                if (++saves == 2) throw denied;
                if (saves > 2) throw new IOException("A later save of the timer state also failed.");
            };
            Exception? thrown = null;
            try { TimerControl.RunWorker(launch); }
            catch (Exception error) { thrown = error; }
            finally { OperationFiles.Writing = null; }
            check(ReferenceEquals(thrown, denied) && saves == 3,
                "A timer worker whose acquired and final states both can't be saved releases the timer and stops with the first error | got: " + thrown?.GetType().Name + " " + thrown?.Message + " after " + saves + " saves");
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "Journal save validation removes its timer records");
    }

    [System.Runtime.InteropServices.DllImport("ntdll.dll")] static extern int NtSetTimerResolution(uint requested, [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.U1)] bool acquire, out uint current);

    static void RunTimerReleaseError(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-timer-release");
        try
        {
            var assembly = System.Reflection.Assembly.GetEntryAssembly()!.Location;
            var launch = Path.Combine(root, "launch.json");
            OperationFiles.Write(launch, new TimerLaunch(OperationOwner.Current(), Guid.NewGuid().ToString("N"), root, assembly, OperationFiles.HashFile(assembly)));
            var state = Path.Combine(root, "session.json");
            var denied = new UnauthorizedAccessException("Access to the timer state is denied.");
            var saves = 0;
            OperationFiles.Writing = (path, _) =>
            {
                if (!string.Equals(path, state, StringComparison.OrdinalIgnoreCase) || ++saves != 2) return;
                NtSetTimerResolution(5000, false, out var interval);
                throw denied;
            };
            Exception? thrown = null;
            try { TimerControl.RunWorker(launch); }
            catch (Exception error) { thrown = error; }
            finally { OperationFiles.Writing = null; }
            var saved = OperationFiles.Read<TimerWorkerState>(state);
            check(thrown is null && saved.Error == denied.Message && saved.ReleaseStatus < 0,
                "A timer worker whose acquired state can't be saved and whose release then fails keeps the first error in its record | got: " + thrown?.Message + " " + saved.Error + " release " + saved.ReleaseStatus);
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "Journal save validation removes its timer release records");
    }

    static void RunApplicationCleanup(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("journal-save-application");
        var registryRoot = "Software\\RooIndustriesJournalSaveTests\\" + Guid.NewGuid().ToString("N");
        var registryPath = registryRoot + "\\Roo Industries Journal Example";
        var source = Path.Combine(root, "Roo Industries Journal Example");
        Directory.CreateDirectory(source);
        File.WriteAllText(Path.Combine(source, "settings.txt"), "original settings");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        OwnedRegistryKey? owned = null;
        var previews = new List<ApplicationCleanupPreview>();
        try
        {
            owned = OwnedRegistryKey.Create(hive, registryRoot);
            using (var key = hive.CreateSubKey(registryPath)) { key.SetValue("Setting", "original registry"); }
            var authority = new CleanupAuthority
            {
                AppId = "fixture:journal-save-app", ProviderIdentityHash = new string('C', 64), Owner = OperationOwner.Current(),
                ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
            };
            var application = new CleanupApplication { AppId = authority.AppId, DisplayName = "Roo Industries Journal Example", Publisher = "Roo Industries", InstallLocation = source, PackageFamilyName = null };
            var context = new CleanupContext(Path.Combine(root, "queue.json"), authority, application, [], true);
            var engine = new ApplicationCleanup(() => context, [root], [new("CurrentUser", "Registry64", registryRoot, "key", null)]);
            var selected = engine.Scan(CancellationToken.None).Candidates.Select(item => item.ItemId).ToArray();
            (string Review, string Hash, string Journal, string Registry) Review(string name)
            {
                var review = Path.Combine(root, name, "review.json");
                var preview = engine.Preview(review, selected, true, true);
                previews.Add(preview);
                return (review, OperationFiles.HashFile(review), Path.Combine(root, name, "journal.json"), preview.Registry!.JournalPath);
            }
            string Present()
            {
                using var key = hive.OpenSubKey(registryPath);
                return (key?.GetValue("Setting") as string ?? "gone") + " " + (File.Exists(Path.Combine(source, "settings.txt")) ? File.ReadAllText(Path.Combine(source, "settings.txt")) : "gone");
            }

            var apply = Review("apply");
            var stopped = Stops(apply.Journal, "applying", () => engine.Apply(apply.Review, apply.Hash, apply.Journal));
            var saved = OperationFiles.Read<ApplicationCleanupJournal>(apply.Journal);
            var state = saved.RegistryStatus + "|" + saved.FileStatus + " " + Present();
            check(stopped && state == "| original registry original settings",
                "An application cleanup whose step can't be saved stops with that error and never records a step it didn't start | got: " + state);
            stopped = Stops(apply.Registry, "commitIntent", () => engine.Apply(apply.Review, apply.Hash, apply.Journal));
            state = OperationFiles.Read<RegistryCleanupJournal>(apply.Registry).Status + " " + Present();
            check(stopped && state == "preparing original registry original settings",
                "A registry cleanup whose commit intent can't be saved stops with that error and commits nothing | got: " + state);

            var restore = Review("restore");
            var applied = engine.Apply(restore.Review, restore.Hash, restore.Journal);
            var registry = new RegistryCleanupEngine(() => authority);
            stopped = Stops(restore.Registry, "restoreIntent", () => registry.Restore(restore.Registry));
            state = OperationFiles.Read<RegistryCleanupJournal>(restore.Registry).Status + " " + Present();
            check(applied.Status == "applied" && stopped && state == "applied gone gone",
                "A registry cleanup Undo whose intent can't be saved stops with that error and its record still says the cleanup is applied | got: " + state);
            var restored = engine.Restore(restore.Journal);
            state = Present();
            check(restored.Status == "restored" && state == "original registry original settings", "The next application cleanup Undo puts the registry and files back | got: " + state);
        }
        finally
        {
            foreach (var preview in previews)
                if (preview.Registry is { } part && File.Exists(part.PreviewPath))
                    hive.DeleteSubKeyTree(OperationFiles.Read<RegistryCleanupPreview>(part.PreviewPath).Receipt.KeyPath, false);
            owned?.Dispose();
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Journal save validation removes its application cleanup files, registry data and receipts");
    }
}
#endif
