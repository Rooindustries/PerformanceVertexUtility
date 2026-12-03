using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using Microsoft.Win32.SafeHandles;
using H = DataRootHarness;

static partial class DataFolderChecks
{
    static partial void RegisterNew(List<(string Name, Action<Action<bool, string>> Run)> scenarios)
    {
        scenarios.Add(("timer-uninstall", TimerUninstall));
        scenarios.Add(("timer-refused", TimerRefused));
        scenarios.Add(("timer-late-exit", TimerLateExit));
        scenarios.Add(("timer-unwind", TimerUnwind));
        scenarios.Add(("stop-identity", StopIdentity));
        scenarios.Add(("timer-unverified", TimerUnverified));
        scenarios.Add(("marked-missing", check => MarkedRootRecovery(check, "missing")));
        scenarios.Add(("marked-damaged", check => MarkedRootRecovery(check, "damaged")));
        scenarios.Add(("marked-reparse", check => MarkedRootRecovery(check, "reparse")));
        foreach (var refusal in new[] { "other-sid", "other-parent", "malformed", "foreign-receipt" })
            scenarios.Add(("marked-" + refusal, check => RefusedMarkedRoot(check, refusal)));
        scenarios.Add(("marked-interrupted-moved", check => InterruptedMarkedRoot(check, "moved")));
        scenarios.Add(("marked-interrupted-created", check => InterruptedMarkedRoot(check, "created")));
        scenarios.Add(("marked-crash-moved", check => CrashedMarkedRoot(check, "moved")));
        scenarios.Add(("marked-crash-created", check => CrashedMarkedRoot(check, "created")));
        scenarios.Add(("marked-repair-path-swap", RepairPathSwap));
        scenarios.Add(("inflight-script", InflightScript));
        scenarios.Add(("marker-repair", MarkerRepair));
        scenarios.Add(("legacy-planted", LegacyPlanted));
        scenarios.Add(("earlier-version", EarlierVersionGate));
        scenarios.Add(("external-path", ExternalPath));
        scenarios.Add(("claims-carry", ClaimsCarry));
        scenarios.Add(("old-carveout", OldCarveOut));
        scenarios.Add(("orphan-temp", OrphanTemp));
        scenarios.Add(("rules-links", RulesLinks));
        scenarios.Add(("rules-vanished", RulesVanished));
        scenarios.Add(("schtasks-hang", SchtasksHang));
        scenarios.Add(("migration-time", MigrationTime));
        scenarios.Add(("timer-split", TimerSplit));
        scenarios.Add(("timer-migration", TimerMigration));
        scenarios.Add(("timer-autostart", TimerAutostart));
    }

    private static bool WrittenAfter(string file)
    {
        try { PolicyRootSecurity.RequireWrittenAfterProtection(file, "earlier"); return true; }
        catch (InvalidDataException) { return false; }
    }

    private static void ForgetProtectionTime(string root)
    {
        using var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!;
        key.DeleteValue(PolicyRootSecurity.MarkerName(root) + PolicyRootSecurity.ProtectedAtSuffix, false);
    }

    private static void MarkerRepair(Action<bool, string> check)
    {
        var id = H.Name("marker");
        var root = Path.Combine(H.Local, id);
        try
        {
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            ForgetProtectionTime(root);
            check(PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(root)) && PolicyRootSecurity.ProtectedAt(root) is null, "The marker of a folder protected by an intermediate build has no protection time");
            var intermediate = Path.Combine(root, "made-before-the-repair.txt");
            File.WriteAllText(intermediate, "intermediate build");
            Thread.Sleep(100);
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            var repaired = PolicyRootSecurity.ProtectedAt(root);
            check(repaired is not null && repaired > File.GetCreationTimeUtc(intermediate), "The next start gives that marker the current time as its protection time");
            Thread.Sleep(100);
            var later = Path.Combine(root, "made-after-the-repair.txt");
            File.WriteAllText(later, "after");
            check(WrittenAfter(later) && !WrittenAfter(intermediate),
                "A backup made after the repair is recognized as written after protection and one from the intermediate build is still refused");
            ForgetProtectionTime(root);
            check(H.Has(typeof(PolicyRootSecurity), "RepairMarker"), "A startup repair exists for markers without a protection time");
            if (H.Has(typeof(PolicyRootSecurity), "RepairMarker")) H.Api(typeof(PolicyRootSecurity), "RepairMarker", root);
            check(PolicyRootSecurity.ProtectedAt(root) is not null, "The startup repair gives a marker without a protection time the current time");
        }
        finally { H.Forget(root); H.Delete(root); H.Sweep(id); }
    }

    private static void LegacyPlanted(Action<bool, string> check)
    {
        var id = H.Name("legacy");
        var selection = Path.Combine(H.Local, id);
        var junctioned = Path.Combine(H.Local, id + "-junctioned");
        var target = Path.Combine(H.Local, id + "-target");
        var legacy = Path.Combine(selection, BrandCompatibility.LegacyDataFolder);
        var current = Path.Combine(selection, "RooIndustriesOptimizationSuite");
        var linked = Path.Combine(junctioned, BrandCompatibility.LegacyDataFolder);
        try
        {
            Directory.CreateDirectory(selection); Directory.CreateDirectory(junctioned); TestFixtures.Own(target);
            File.WriteAllText(Path.Combine(target, "sentinel.txt"), "outside bytes");
            var planted = H.Standard("plant", legacy, @"settings\custom-windows-settings.json|{""catalog"":""planted""}", @"tools\tool.exe|planted program", @"firmware\packages\p1\SCEWIN64.exe|planted package",
                @"operations\cpu-1\journal.json|planted journal", "cleanup-exclusions.json|planted exclusions", @"process-rules\rules\rule.json|planted rule");
            check(planted == "PLANTED", "A standard user creates the legacy-named data folder before the app ever ran: " + planted);
            check(BrandCompatibility.DataRoot(selection) == legacy, "The planted legacy-named folder becomes the data folder");
            var migrated = PolicyRootSecurity.Secure(legacy, DataFolder.Kind);
            check(migrated && PolicyRootSecurity.Problem(legacy, DataFolder.Kind) is null && PolicyRootSecurity.WriterOf(legacy) is null, "The planted folder is replaced by a protected data folder");
            check(H.Names(legacy).All(name => name == ".migrated" || name.StartsWith("logs", StringComparison.OrdinalIgnoreCase)), "Nothing a standard user created is carried into the protected data folder: " + string.Join(", ", H.Names(legacy)));
            var aside = H.Aside(legacy);
            check(aside.Length == 1 && File.Exists(Path.Combine(aside[0], "settings", "custom-windows-settings.json")) && File.Exists(Path.Combine(aside[0], "operations", "cpu-1", "journal.json")) && File.Exists(Path.Combine(aside[0], "cleanup-exclusions.json")),
                "What the standard user created is kept aside, unread");
            check(!PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(current)), "No marker is written for the current-named folder");

            var made = H.Standard("mkdir", linked);
            check(made == "CREATED", "A standard user creates the legacy-named folder on another profile path: " + made);
            var converted = H.Standard("junction", linked, target);
            check(converted == "CONVERTED" && H.IsLink(linked), "A standard user turns that empty folder into a junction to a folder outside (" + converted + ")");
            check(BrandCompatibility.DataRoot(junctioned) == linked, "The junction becomes the data folder path");
            PolicyRootSecurity.Secure(linked, DataFolder.Kind);
            check(!H.IsLink(linked) && Directory.Exists(linked) && PolicyRootSecurity.Problem(linked, DataFolder.Kind) is null, "The junction is replaced by a protected data folder");
            check(H.Read(Path.Combine(target, "sentinel.txt")) == "outside bytes" && H.Names(target).SequenceEqual(["sentinel.txt"]), "Nothing was created, changed or deleted in the folder the junction pointed to: " + string.Join(", ", H.Names(target)));
            check(H.Aside(linked).Length == 1 && H.IsLink(H.Aside(linked)[0]), "The junction itself is kept aside");
        }
        finally
        {
            H.Forget(legacy, current, linked);
            H.Delete(selection, junctioned, target); H.Sweep(id);
        }
    }

    private static void EarlierVersionGate(Action<bool, string> check)
    {
        var id = H.Name("earlier");
        var root = Path.Combine(H.Local, id);
        try
        {
            Legacy(root, (@"operations\cpu-1\journal.json", "{}"), (@"settings\process-profile-recovery.json", "{}"));
            check(PolicyRootSecurity.Secure(root, DataFolder.Kind), "A legacy data folder with undo data is migrated");
            var carried = Path.Combine(root, "operations", "cpu-1", "journal.json");
            check(H.Has(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion") && H.Has(typeof(PolicyRootSecurity), "SavedBeforeProtection"), "The confirmation gate for undo data from before protection exists");
            if (!H.Has(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion")) return;
            Exception? refusal = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", carried, false); } catch (Exception error) { refusal = error; }
            check(refusal?.GetType().Name == "EarlierVersionException" && refusal.Message.StartsWith("This backup was saved by an older version of the app, before its data folder was protected."),
                "Undo data carried from before protection is refused without confirmation, with a plain line: " + refusal?.Message);
            Exception? confirmed = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", carried, true); } catch (Exception error) { confirmed = error; }
            check(confirmed is null, "The same undo data is accepted once the user confirmed it");
            var stranded = OperationFiles.TemporaryPath(carried);
            File.Move(carried, stranded);
            Exception? temporary = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", carried, false); } catch (Exception error) { temporary = error; }
            File.Move(stranded, carried);
            check(temporary?.GetType().Name == "EarlierVersionException",
                "Undo data carried from before protection and left under its temporary name still needs confirmation | got: " + temporary?.Message);
            Thread.Sleep(100);
            var fresh = Path.Combine(root, "operations", "cpu-2", "journal.json");
            Directory.CreateDirectory(Path.GetDirectoryName(fresh)!); File.WriteAllText(fresh, "{}");
            Exception? unasked = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", fresh, false); } catch (Exception error) { unasked = error; }
            check(unasked is null, "Undo data written after protection needs no confirmation");
            var outside = Path.Combine(Path.GetTempPath(), "roo-industries-df-outside-" + Guid.NewGuid().ToString("N") + ".json");
            File.WriteAllText(outside, "{}");
            Exception? unmarked = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", outside, false); } catch (Exception error) { unmarked = error; }
            File.Delete(outside);
            check(unmarked is null, "A file outside every protected folder was not carried from before protection, so it needs no confirmation");
            var missing = Path.Combine(root, "operations", "cpu-3", "journal.json");
            Exception? absent = null;
            try { H.Api(typeof(PolicyRootSecurity), "RequireConfirmedEarlierVersion", missing, false); } catch (Exception error) { absent = error; }
            check(absent is null, "A journal that does not exist is left to the normal missing-file message");
        }
        finally { H.Forget(root, Path.Combine(root, "operations")); H.Delete(root); H.Sweep(id); }
    }

    private static void ExternalPath(Action<bool, string> check)
    {
        var present = H.Has(typeof(OperationFiles), "ExternalPathProblem");
        check(present, "A check for paths handed over by another program exists");
        if (!present) return;
        var file = Path.Combine(Path.GetTempPath(), "roo-industries-df-external-" + Guid.NewGuid().ToString("N") + ".txt");
        var folder = Path.Combine(Path.GetTempPath(), "roo-industries-df-external-" + Guid.NewGuid().ToString("N"));
        try
        {
            File.WriteAllText(file, "x"); Directory.CreateDirectory(folder);
            string? Problem(string? path) => (string?)H.Api(typeof(OperationFiles), "ExternalPathProblem", path ?? "");
            check(Problem(file) is null && Problem(folder) is null, "A plain full path to an existing file or folder on a local drive is accepted");
            foreach (var (label, path) in new[]
            {
                ("an empty path", ""), ("a blank path", "   "), ("a network path", @"\\server\share\file.txt"), ("an extended-length path", @"\\?\" + file), ("a device path", @"\\.\PhysicalDrive0"),
                ("a path with parent steps", Path.Combine(folder, "..", Path.GetFileName(file))), ("a path with forward slashes", file.Replace('\\', '/')), ("a relative path", "notepad.exe"),
                ("a data stream", file + ":stream"), ("a missing file", Path.Combine(folder, "missing-" + Guid.NewGuid().ToString("N"))), ("a path with a wildcard", Path.Combine(folder, "*")),
                ("a path longer than 1024 characters", Path.Combine(folder, new string('a', 1100))),
            })
                check(Problem(path) is not null, "A path handed over by another program is ignored: " + label);
        }
        finally { File.Delete(file); if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }

    private static bool Shell => H.GetShellWindow() != IntPtr.Zero;

    private static int WorkerId(string state)
    {
        try { using var document = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(state, "session.json"))); return document.RootElement.GetProperty("processId").GetInt32(); }
        catch (Exception error) when (error is IOException or JsonException or KeyNotFoundException or UnauthorizedAccessException) { return 0; }
    }

    private static string OwnerOf(string path)
    {
        FileSystemSecurity security = Directory.Exists(path) ? new DirectoryInfo(path).GetAccessControl() : new FileInfo(path).GetAccessControl();
        return security.GetOwner(typeof(SecurityIdentifier))?.Value ?? "";
    }

    private static void TimerSplit(Action<bool, string> check)
    {
        var id = H.Name("timer");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        var control = Path.Combine(operations, OperationsFolder.TimerFolder);
        var state = Path.Combine(H.Local, id + "-state");
        var victim = Path.Combine(H.Local, id + "-victim");
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User!.Value;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", control);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        if (!Shell) Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        try
        {
            OperationsFolder.Ensure(operations);
            var store = new WindowsControlStore();
            var address = new ControlAddress("timer", "system", "half-millisecond");
            TweakControlRead before;
            try { before = store.Read(address); }
            catch (InvalidDataException error) { Console.WriteLine("NOTE The 0.5 ms timer scenario is not meaningful on this PC: " + error.Message); return; }
            check(!Directory.Exists(state), "The per-user timer state folder does not exist until the signed-in user's own worker creates it");
            if (!Shell)
            {
                Exception? refusal = null;
                try { store.Write(before, ControlValues.From(true)); } catch (Exception error) { refusal = error; }
                check(refusal is InvalidOperationException && refusal.Message.Contains("normal rights") && !Directory.Exists(state) && File.Exists(Path.Combine(control, "launch.json")) == false,
                    "With no desktop shell of the signed-in user, the elevated app refuses to start the timer instead of running an elevated worker that writes where ordinary programs can: " + refusal?.Message);
                Console.WriteLine("NOTE Running the 0.5 ms timer end to end needs an interactive desktop session; this run had none.");
                return;
            }
            store.Write(before, ControlValues.From(true));
            var running = store.Read(address);
            check(running.Value.GetBoolean(), "The timer starts and the app reads it as active through the per-user state");
            var worker = WorkerId(state);
            check(worker > 0 && (H.ShellElevated || H.Elevated(worker) == false), "The timer worker runs with the signed-in user's normal rights, not elevated (pid " + worker + ")" + (H.ShellElevated ? "; the signed-in user's own desktop shell is elevated on this PC (UAC is off), so a normal-rights token does not exist and the worker has the rights of that shell" : ""));
            check(WorkerId(control) == 0 && !File.Exists(Path.Combine(control, "session.json")), "The worker state is not kept in the data folder");
            string[] stateOwners = H.ShellElevated ? [user, "S-1-5-32-544"] : [user];
            check(Directory.Exists(state) && stateOwners.Contains(OwnerOf(state)) && Directory.EnumerateFileSystemEntries(state).All(entry => stateOwners.Contains(OwnerOf(entry))),
                "Everything in the per-user state folder was created by the signed-in user, so the elevated app never wrote there" + (H.ShellElevated ? " (this PC's desktop shell is elevated, UAC is off, so the user's own elevated worker owns its files as Administrators)" : "") + ": " + string.Join(", ", Directory.EnumerateFileSystemEntries(state).Select(entry => Path.GetFileName(entry) + "=" + OwnerOf(entry))));
            check(PolicyRootSecurity.WriterOf(control) is null && File.Exists(Path.Combine(control, "launch.json")) && OwnerOf(control) is "S-1-5-32-544" or "S-1-5-18", "The control folder stays administrators-only and holds the launch request");
            store.Write(running, ControlValues.From(false));
            var stopped = store.Read(address);
            check(!stopped.Value.GetBoolean(), "The timer stops again and the app reads it as stopped");
            var gone = false;
            for (var index = 0; index < 50 && !gone; index++) { try { using var process = System.Diagnostics.Process.GetProcessById(worker); gone = process.HasExited; } catch (ArgumentException) { gone = true; } if (!gone) Thread.Sleep(100); }
            check(gone, "The worker has ended");

            TestFixtures.Own(victim);
            File.WriteAllText(Path.Combine(victim, "session.json"), File.ReadAllText(Path.Combine(state, "session.json")));
            var renamed = H.Standard("rename", state, state + "-moved");
            check(renamed == "RENAMED", "A standard user moves the state folder away (" + renamed + ")");
            var linked = H.Standard("junction-new", state, victim);
            check(linked == "CONVERTED" && H.IsLink(state), "A standard user puts a junction to a folder outside in its place (" + linked + ")");
            var victimBytes = File.ReadAllBytes(Path.Combine(victim, "session.json"));
            var after = store.Read(address);
            check(!after.Value.GetBoolean() && !after.LostLease, "The elevated app does not follow the junction and reads the timer as stopped");
            check(File.ReadAllBytes(Path.Combine(victim, "session.json")).SequenceEqual(victimBytes) && H.Names(victim).SequenceEqual(["session.json"]), "Reading through the junction created, changed or deleted nothing outside");
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null);
            var stray = WorkerId(state);
            if (stray > 0) { try { using var process = System.Diagnostics.Process.GetProcessById(stray); process.Kill(true); } catch (Exception error) when (error is ArgumentException or InvalidOperationException) { } }
            H.Forget(root, operations); H.Delete(root, state, state + "-moved", victim); H.Sweep(id);
        }
    }

    private static void TimerMigration(Action<bool, string> check)
    {
        var id = H.Name("tmig");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        var control = Path.Combine(operations, OperationsFolder.TimerFolder);
        var state = Path.Combine(H.Local, id + "-state");
        System.Diagnostics.Process? legacy = null;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", control);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        if (!Shell) Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        try
        {
            try { new WindowsControlStore().Read(new ControlAddress("timer", "system", "half-millisecond")); }
            catch (InvalidDataException error) { Console.WriteLine("NOTE The 0.5 ms timer migration scenario is not meaningful on this PC: " + error.Message); return; }
            Directory.CreateDirectory(control);
            File.WriteAllText(Path.Combine(operations, "journal.json"), "journal bytes");
            var assembly = System.Reflection.Assembly.GetEntryAssembly()!.Location;
            var launchPath = Path.Combine(control, "launch.json");
            OperationFiles.Write(launchPath, new TimerLaunch(OperationOwner.Current(), Guid.NewGuid().ToString("N"), control, assembly, OperationFiles.HashFile(assembly)));
            legacy = H.Start(["--timer-worker", launchPath], new() { ["ROO_INDUSTRIES_TEST_TIMER_CONTROL"] = control, ["ROO_INDUSTRIES_TEST_TIMER_STATE"] = control, ["ROO_INDUSTRIES_TEST_ALLOW_ELEVATED_TIMER_WORKER"] = "1" });
            var clock = System.Diagnostics.Stopwatch.StartNew();
            while (!File.Exists(Path.Combine(control, "session.json")) && !legacy.HasExited && clock.Elapsed < TimeSpan.FromSeconds(20)) Thread.Sleep(100);
            Thread.Sleep(1500);
            check(!legacy.HasExited && File.Exists(Path.Combine(control, "session.json")), "A timer worker of the earlier layout is running with its state in the old timer folder");
            Exception? failure = null; var migrated = false;
            try { migrated = PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
            check(failure is null && migrated && PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "The first migration completes with the earlier timer worker running: " + failure?.Message);
            check(legacy.WaitForExit(15000), "The earlier worker is ended before its folder is moved");
            check(H.Read(Path.Combine(operations, "journal.json")) == "journal bytes" && PolicyRootSecurity.WriterOf(control) is null && !File.Exists(Path.Combine(control, "session.json")), "The data is carried and the timer folder is administrators-only without the old worker state");
            var address = new ControlAddress("timer", "system", "half-millisecond");
            if (Shell)
            {
                var read = new WindowsControlStore().Read(address);
                var worker = WorkerId(state);
                check(read.Value.GetBoolean() && worker > 0 && worker != legacy.Id && (H.ShellElevated || H.Elevated(worker) == false), "The timer is running again under the new layout with the signed-in user's normal rights (pid " + worker + ")" + (H.ShellElevated ? "; the signed-in user's own desktop shell is elevated on this PC (UAC is off), so the worker has the rights of that shell" : ""));
                new WindowsControlStore().Write(read, ControlValues.From(false));
                check(!new WindowsControlStore().Read(address).Value.GetBoolean(), "The restarted timer stops on request");
            }
            else
            {
                using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove");
                var kept = key?.GetValue(PolicyRootSecurity.MarkerName(root)) as string;
                check(kept is not null && kept.Contains("\"timer\":true"), "With no desktop shell to restart it, the migration keeps a record that the timer was running so the next start can restart it: " + kept);
                Console.WriteLine("NOTE The restart of the timer after the migration needs an interactive desktop session; this run had none.");
            }
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null);
            if (legacy is not null && !legacy.HasExited) legacy.Kill(true);
            var stray = WorkerId(state);
            if (stray > 0) { try { using var process = System.Diagnostics.Process.GetProcessById(stray); process.Kill(true); } catch (Exception error) when (error is ArgumentException or InvalidOperationException) { } }
            Thread.Sleep(500);
            H.Forget(root, operations); H.Delete(root, state); H.Sweep(id);
        }
    }

    private static void ClaimsCarry(Action<bool, string> check)
    {
        var id = H.Name("claims");
        var selection = Path.Combine(H.Local, id);
        var legacy = Path.Combine(selection, BrandCompatibility.LegacyDataFolder);
        var current = Path.Combine(selection, "RooIndustriesOptimizationSuite");
        try
        {
            Legacy(legacy, ("settings.json", "{}"));
            Legacy(current, (@"uninstall-claims\0123.json", "{\"queueId\":\"q\"}"));
            var planted = H.Standard("plant", current, @"uninstall-claims\user.json|planted claim");
            check(planted == "PLANTED", "A standard user adds a claim file of their own: " + planted);
            check(BrandCompatibility.DataRoot(selection) == legacy, "The legacy-named folder is the data folder while the claims sit in the current-named folder");
            check(PolicyRootSecurity.Secure(legacy, DataFolder.Kind), "The legacy-named data folder is migrated");
            check(H.Read(Path.Combine(legacy, "uninstall-claims", "0123.json")) == "{\"queueId\":\"q\"}", "A removal claim the earlier version kept in the current-named folder is carried into the protected data folder");
            check(!File.Exists(Path.Combine(legacy, "uninstall-claims", "user.json")), "A claim file that was not written with administrator rights is not carried");
            check(PolicyRootSecurity.Problem(legacy, DataFolder.Kind) is null, "The protected data folder still passes the deep check");
            check(File.Exists(Path.Combine(current, "uninstall-claims", "0123.json")), "The earlier folder is left as it was");
        }
        finally { H.Forget(legacy, current); H.Delete(selection); H.Sweep(id); }
    }

    private static void OrphanTemp(Action<bool, string> check)
    {
        var id = H.Name("orphan");
        var root = Path.Combine(H.Local, id);
        var json = System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, int> { ["generation"] = 7 }, OperationFiles.Json);
        var lonely = "host.json." + Guid.NewGuid().ToString("N") + ".tmp";
        var stale = "settings.json." + Guid.NewGuid().ToString("N") + ".tmp";
        var shortName = Path.GetFileName(OperationFiles.TemporaryPath("session.json"));
        try
        {
            Legacy(root, (@"operations\" + lonely, json), (@"operations\settings.json", "{}"), (@"operations\" + stale, json), (@"operations\scratch.lock", "x"), (@"operations\" + shortName, json));
            File.SetLastWriteTimeUtc(Path.Combine(root, "operations", lonely), DateTime.UtcNow.AddMinutes(-5));
            File.SetLastWriteTimeUtc(Path.Combine(root, "operations", shortName), DateTime.UtcNow.AddMinutes(-5));
            check(PolicyRootSecurity.Secure(root, DataFolder.Kind), "A data folder holding an interrupted write is migrated");
            check(File.Exists(Path.Combine(root, "operations", lonely)), "A complete write left under its temporary name while its file is missing is carried instead of dropped");
            check(!File.Exists(Path.Combine(root, "operations", stale)) && !File.Exists(Path.Combine(root, "operations", "scratch.lock")), "Temporary files whose file exists and lock files are still dropped");
            var recovered = OperationFiles.Read<Dictionary<string, int>>(Path.Combine(root, "operations", "host.json"));
            check(recovered["generation"] == 7 && File.Exists(Path.Combine(root, "operations", "host.json")), "The next read of the missing file recovers the carried write");
            var session = OperationFiles.Read<Dictionary<string, int>>(Path.Combine(root, "operations", "session.json"));
            check(session["generation"] == 7, "A write left under the short temporary name is carried and recovered the same way");
        }
        finally { H.Forget(root, Path.Combine(root, "operations")); H.Delete(root); H.Sweep(id); }
    }

    private static void RulesLinks(Action<bool, string> check)
    {
        var id = H.Name("rules-links");
        var root = Path.Combine(H.Local, id);
        var target = Path.Combine(H.Local, id + "-target");
        var link = Path.Combine(root, "link");
        var require = typeof(PolicyRootSecurity).GetMethod("RequireMigratable", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)!;
        Exception? Refusal(Action action) { try { action(); return null; } catch (System.Reflection.TargetInvocationException error) { return error.InnerException; } catch (Exception error) { return error; } }
        string Linked(string path) => "The saved rules folder contains a link (" + path + "), so it is not trusted. Delete " + root + " and save your rules again.";
        try
        {
            TestFixtures.Own(target);
            File.WriteAllText(Path.Combine(target, "kept.txt"), "outside bytes");
            var missing = Refusal(() => require.Invoke(null, [root, ProtectedFolder.Rules]));
            check(missing is DirectoryNotFoundException && missing.Message == "Could not find a part of the path '" + root + "'.", "A missing saved rules folder is refused as a missing folder: " + missing?.GetType().Name + " " + missing?.Message);
            H.Junction(root, target);
            var linkedRoot = Refusal(() => require.Invoke(null, [root, ProtectedFolder.Rules]));
            check(linkedRoot is UnauthorizedAccessException && linkedRoot.Message == Linked(root), "A saved rules folder that is itself a link is refused as untrusted and named: " + linkedRoot?.GetType().Name + " " + linkedRoot?.Message);
            H.Delete(root);
            TestFixtures.Symlink(root, @"\\192.0.2.139\Share", file: true);
            var fileLinkRoot = Refusal(() => require.Invoke(null, [root, ProtectedFolder.Rules]));
            check(fileLinkRoot is UnauthorizedAccessException && fileLinkRoot.Message == Linked(root), "A saved rules folder that is a file link is refused as untrusted and named, without opening what it points to: " + fileLinkRoot?.GetType().Name + " " + fileLinkRoot?.Message);
            TestFixtures.Remove(root);
            Directory.CreateDirectory(root);
            var owner = new DirectorySecurity();
            owner.SetOwner(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
            new DirectoryInfo(root).SetAccessControl(owner);
            H.Junction(link, target);
            var holding = Refusal(() => PolicyRootSecurity.Secure(root));
            check(holding is UnauthorizedAccessException && holding.Message == Linked(link), "A saved rules folder holding a link is refused as untrusted and names the link: " + holding?.GetType().Name + " " + holding?.Message);
            check(H.Read(Path.Combine(target, "kept.txt")) == "outside bytes" && H.Names(target).SequenceEqual(["kept.txt"]), "Nothing changed in the folder the links point to: " + string.Join(", ", H.Names(target)));
        }
        finally { H.Delete(root, target); H.Sweep(id); }
    }

    private static void RulesVanished(Action<bool, string> check)
    {
        var id = H.Name("rules-vanished");
        var root = Path.Combine(H.Local, id);
        var require = typeof(PolicyRootSecurity).GetMethod("RequireMigratable", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)!;
        var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        try
        {
            PolicyRootSecurity.Secure(root);
            foreach (var (walk, run) in new (string, Func<string?>)[]
            {
                ("The deep protection check", () => PolicyRootSecurity.Problem(root)),
                ("The migration owner check", () => { require.Invoke(null, [root, ProtectedFolder.Rules]); return null; }),
            })
            {
                var first = Path.Combine(root, "a.txt");
                var second = Path.Combine(root, "b.txt");
                var folder = Directory.CreateDirectory(Path.Combine(root, "sub"));
                var inner = Path.Combine(folder.FullName, "c.txt");
                foreach (var file in new[] { first, second, inner })
                {
                    File.WriteAllText(file, "fixture");
                    var owner = new FileSecurity();
                    owner.SetOwner(administrators);
                    new FileInfo(file).SetAccessControl(owner);
                }
                var folderOwner = new DirectorySecurity();
                folderOwner.SetOwner(administrators);
                folder.SetAccessControl(folderOwner);
                var (broke, result, error) = WhileOpened(first, run, () => H.Delete(second, folder.FullName));
                check(broke, walk + " opens the first file while the second file and the subfolder are still listed, and they are removed before it reads them");
                check(error is null && result is null, walk + " skips a file and a subfolder removed between the listing and their read: " + (error is null ? result : error.GetType().Name + " " + error.Message));
                H.Delete(first, second, folder.FullName);
            }
        }
        finally { H.Forget(root); H.Delete(root); H.Sweep(id); }
    }

    private static (bool Broke, string? Result, Exception? Error) WhileOpened(string file, Func<string?> walk, Action removal)
    {
        using var opened = new ManualResetEvent(false);
        var overlapped = Marshal.AllocHGlobal(Marshal.SizeOf<NativeOverlapped>());
        try
        {
            for (var attempt = 0; ; attempt++)
            {
                using var handle = CreateFile(file, 0x80000000, 7, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
                if (handle.IsInvalid) throw new Win32Exception();
                opened.Reset();
                Marshal.StructureToPtr(new NativeOverlapped { EventHandle = opened.SafeWaitHandle.DangerousGetHandle() }, overlapped, false);
                var requested = DeviceIoControl(handle, 0x00090008, IntPtr.Zero, 0, IntPtr.Zero, 0, IntPtr.Zero, overlapped);
                var code = Marshal.GetLastWin32Error();
                if (requested || code != 997) throw new Win32Exception(code, "The batch oplock on " + file + " was not granted");
                if (opened.WaitOne(1000))
                {
                    if (attempt == 4) throw new IOException("Another program kept opening " + file + ", so the order could not be forced");
                    continue;
                }
                var running = Task.Run(walk);
                var broke = opened.WaitOne(TimeSpan.FromSeconds(30));
                if (broke) removal();
                else CancelIoEx(handle, overlapped);
                handle.Dispose();
                opened.WaitOne(TimeSpan.FromSeconds(30));
                try { return (broke, running.Wait(TimeSpan.FromSeconds(60)) ? running.Result : "the walk did not finish", null); }
                catch (AggregateException error) { return (broke, null, error.InnerException is System.Reflection.TargetInvocationException { InnerException: { } inner } ? inner : error.InnerException); }
            }
        }
        finally { Marshal.FreeHGlobal(overlapped); }
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputLength, IntPtr output, uint outputLength, IntPtr returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CancelIoEx(SafeFileHandle handle, IntPtr overlapped);

    private static void SchtasksHang(Action<bool, string> check)
    {
        var id = H.Name("hang");
        var root = Path.Combine(H.Local, id);
        var fake = Path.Combine(Path.GetTempPath(), "roo-industries-df-schtasks-" + Guid.NewGuid().ToString("N") + ".cmd");
        try
        {
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"));
            File.WriteAllLines(fake, ["@echo off", "for /l %%i in (1,1,3000) do @echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 1>&2", "ping -n 40 127.0.0.1 >nul"]);
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var run = H.Child(["--child-secure-data", root], new() { ["ROO_INDUSTRIES_TEST_SCHTASKS"] = fake, ["ROO_INDUSTRIES_TEST_SCHTASKS_TIMEOUT_MS"] = "3000" }, 300000);
            check(run.Exit == 0 && run.Output.Contains("SECURED migrated=True"), "The migration completes while Task Scheduler's tool fills its error output and never answers: " + run.Output);
            check(clock.Elapsed < TimeSpan.FromSeconds(40), "A hung Task Scheduler tool is given up on at the limit instead of holding the migration lock until it exits (" + (int)clock.Elapsed.TotalSeconds + " s)");
            check(H.Read(Path.Combine(root, "A.txt")) == "A", "The data folder keeps its data");
        }
        finally { File.Delete(fake); H.Forget(root); H.Delete(root); H.Sweep(id); }
    }

    private static void MigrationTime(Action<bool, string> check)
    {
        var id = H.Name("time");
        var root = Path.Combine(H.Local, id);
        try
        {
            var random = new Random(7);
            var bulk = new byte[1 << 20];
            for (var index = 0; index < 100; index++)
            {
                var folder = Path.Combine(root, "operations", "removal-" + index.ToString("D3"));
                Directory.CreateDirectory(folder);
                foreach (var (name, size) in new[] { ("journal.json", 20_000), ("preview.json", 50_000), ("review.json", 5_000) })
                {
                    var bytes = new byte[size]; random.NextBytes(bytes);
                    File.WriteAllBytes(Path.Combine(folder, name), bytes);
                }
                random.NextBytes(bulk);
                File.WriteAllBytes(Path.Combine(folder, "file-backup-1"), bulk);
            }
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var run = H.Child(["--child-secure-data", root], null, 600000);
            clock.Stop();
            check(run.Exit == 0 && run.Output.Contains("SECURED migrated=True"), "A data folder with 100 operation folders (400 files, about 105 MB) is migrated: " + run.Output);
            check(H.Length(Path.Combine(root, "operations", "removal-099", "file-backup-1")) == 1 << 20 && PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "Every file arrived and the protected folder passes the deep check");
            Console.WriteLine("NOTE Migrating 400 files (about 105 MB) took " + clock.Elapsed.TotalSeconds.ToString("0.0") + " s on this PC, including starting the helper.");
            check(clock.Elapsed < TimeSpan.FromMinutes(2), "The migration of that folder finishes well inside the helper time limit (" + (int)clock.Elapsed.TotalSeconds + " s)");
        }
        finally { H.Forget(root, Path.Combine(root, "operations")); H.Delete(root); H.Sweep(id); }
    }

    private static void TimerAutostart(Action<bool, string> check)
    {
        var id = H.Name("tauto");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        var control = Path.Combine(operations, OperationsFolder.TimerFolder);
        var state = Path.Combine(H.Local, id + "-state");
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User!.Value;
        var task = "RooIndustries.Timer." + OperationFiles.Hash(System.Text.Encoding.UTF8.GetBytes(user))[..16];
        if (H.Run("schtasks.exe", "/Query /TN \"" + task + "\"").Exit == 0) { Console.WriteLine("NOTE The sign-in timer task already exists on this PC, so the sign-in timer scenario was skipped."); return; }
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", control);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        var store = new WindowsControlStore();
        var timer = new ControlAddress("timer", "system", "half-millisecond");
        var startup = new ControlAddress("timer-startup", "system", "enabled");
        var enabled = false;
        try
        {
            try { store.Read(timer); }
            catch (InvalidDataException error) { Console.WriteLine("NOTE The sign-in timer scenario is not meaningful on this PC: " + error.Message); return; }
            OperationsFolder.Ensure(operations);
            var before = store.Read(startup);
            store.Write(before, ControlValues.From(true)); enabled = true;
            check(store.Read(startup).Value.GetBoolean() && File.Exists(Path.Combine(control, "startup.ps1")) && File.Exists(Path.Combine(control, "startup.json")), "The sign-in timer task is registered and its script and receipt are written in the administrators-only control folder");
            check(PolicyRootSecurity.WriterOf(control) is null, "A standard user cannot change the sign-in script or receipt");
            var env = new Dictionary<string, string>
            {
                ["ROO_INDUSTRIES_TEST_TIMER_CONTROL"] = control, ["ROO_INDUSTRIES_TEST_TIMER_STATE"] = state, ["ROO_INDUSTRIES_TEST_SPLIT_TOKEN"] = "0",
            };
            foreach (var (entry, label, message) in new[] { ("sign-in", "A sign-in", SignInJobRefusal), ("app", "An app", AppJobRefusal) })
            {
                var refused = H.Child(["--child-timer-in-job", entry, control], env);
                check(refused.Output == "FAILED InvalidOperationException: " + message && !store.Read(timer).Value.GetBoolean(),
                    label + " start inside a job that ends its processes, with no breakaway and no desktop shell, " +
                    "refuses instead of starting a worker that job will end: " + refused.Output);
            }
            var script = Path.Combine(control, "startup.ps1");
            var receipt = Path.Combine(control, "startup.json");
            var fixture = "$env:ROO_INDUSTRIES_TEST_TIMER_CONTROL=" + H.Quote(control) + "\n" +
                "$env:ROO_INDUSTRIES_TEST_TIMER_STATE=" + H.Quote(state) + "\n";
            File.WriteAllText(script, fixture + File.ReadAllText(script), new System.Text.UTF8Encoding(false));
            var receiptBefore = OperationFiles.Read<TimerStartupReceipt>(receipt);
            OperationFiles.Write(receipt, receiptBefore with { ScriptHash = OperationFiles.HashFile(script) });
            var run = H.Run("schtasks.exe", "/Run /TN \"" + task + "\"");
            var clock = System.Diagnostics.Stopwatch.StartNew(); var active = false;
            while (!active && clock.Elapsed < TimeSpan.FromSeconds(40)) { try { active = store.Read(timer).Value.GetBoolean(); } catch (Exception error) when (error is IOException or InvalidDataException) { } if (!active) Thread.Sleep(500); }
            check(active, "Task Scheduler runs the registered sign-in task, which acquires the 0.5 ms request " +
                "and the app reads it as active: " + run.Output.Trim());
            var worker = WorkerId(state);
            var finished = TaskFinished(task);
            check(finished && store.Read(timer).Value.GetBoolean() && WorkerId(state) == worker && Alive(worker),
                "After the sign-in task, its script and its launcher have exited, the same worker still holds the request (pid " + worker + ")");
            var elevated = H.ShellElevated; var admins = H.AdministratorsEnabled(worker);
            var rights = elevated ? "enabled, as in the user's elevated desktop shell (UAC is off on this PC)" : "deny-only";
            check(worker > 0 && admins == elevated, "The sign-in worker has the signed-in user's own rights: the Administrators group is " +
                rights + " (pid " + worker + ", enabled=" + (admins?.ToString() ?? "unknown") + ")");
            var owners = Directory.EnumerateFileSystemEntries(state).Select(OwnerOf).ToArray();
            check(owners.All(owner => owner == user || elevated && owner == "S-1-5-32-544"),
                "Everything the sign-in worker keeps in its own folder is owned by the signed-in user, " +
                "or by Administrators when their own token is elevated: " + string.Join(", ", owners.Distinct()));
            store.Write(store.Read(timer), ControlValues.From(false));
            check(!store.Read(timer).Value.GetBoolean(), "The app stops the sign-in worker through the administrators-only control folder");
            var gone = false;
            for (var index = 0; index < 50 && !gone; index++) { try { using var process = System.Diagnostics.Process.GetProcessById(worker); gone = process.HasExited; } catch (ArgumentException) { gone = true; } if (!gone) Thread.Sleep(100); }
            check(gone, "The sign-in worker has ended");
            store.Write(store.Read(startup), ControlValues.From(false)); enabled = false;
            check(H.Run("schtasks.exe", "/Query /TN \"" + task + "\"").Exit != 0 && !File.Exists(Path.Combine(control, "startup.ps1")), "Turning the sign-in timer off removes its task, script and receipt");
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null);
            var stray = WorkerId(state);
            if (stray > 0) { try { using var process = System.Diagnostics.Process.GetProcessById(stray); process.Kill(true); } catch (Exception error) when (error is ArgumentException or InvalidOperationException) { } }
            if (enabled) H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F");
            Thread.Sleep(300);
            H.Forget(root, operations); H.Delete(root, state); H.Sweep(id);
        }
    }

    private const string SignInJobRefusal = "The timer can't start at sign-in because Windows ran the sign-in task " +
        "inside a job that ends its processes. Turn the timer on in the app instead.";
    private const string AppJobRefusal = "The timer can't keep running after this app closes because Windows started the app " +
        "inside a job that ends its processes. Start the app from the Start menu or desktop shortcut and try again.";

    private static bool Alive(int id)
    {
        try { using var process = System.Diagnostics.Process.GetProcessById(id); return !process.HasExited; }
        catch (ArgumentException) { return false; }
    }

    private static bool TaskFinished(string name)
    {
        dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        scheduler.Connect();
        var clock = System.Diagnostics.Stopwatch.StartNew();
        while (clock.Elapsed < TimeSpan.FromSeconds(30))
        {
            dynamic task = scheduler.GetFolder(@"\").GetTask(name);
            if ((int)task.State != 4 && (int)task.LastTaskResult == 0) return true;
            Thread.Sleep(200);
        }
        return false;
    }

    private static void OldCarveOut(Action<bool, string> check)
    {
        var id = H.Name("carve");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        using var identity = WindowsIdentity.GetCurrent();
        try
        {
            OperationsFolder.Ensure(operations);
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.Delete(timer);
            var open = Directory.CreateDirectory(timer);
            var security = open.GetAccessControl();
            security.AddAccessRule(new FileSystemAccessRule(identity.User!, FileSystemRights.Modify, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            open.SetAccessControl(security);
            File.WriteAllText(Path.Combine(timer, "launch.json"), "{}");
            check(PolicyRootSecurity.WriterOf(timer) is not null && PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(operations)), "The recovery folder of an earlier test build holds a user-writable timer folder inside its protected folder");
            Exception? failure = null;
            try { OperationsFolder.Secure(operations); } catch (Exception error) { failure = error; }
            check(failure is null, "The recovery folder of an earlier test build still opens instead of asking the user to delete it: " + failure?.Message);
            check(PolicyRootSecurity.WriterOf(timer) is null && Directory.Exists(timer) && !File.Exists(Path.Combine(timer, "launch.json")), "Its timer folder is replaced by an administrators-only one");
            var aside = Directory.GetDirectories(H.Local, id + ".untrusted-timer-*");
            check(aside.Length == 1 && File.Exists(Path.Combine(aside[0], "launch.json")), "The old timer folder is kept aside with its file");
        }
        finally { H.Forget(root, operations); H.Delete(root); H.Sweep(id); }
    }
}
