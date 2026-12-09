using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static partial class DataFolderChecks
{
    private static string Legacy(string root, params (string Path, string Text)[] files)
    {
        Directory.CreateDirectory(root);
        foreach (var (path, text) in files)
        {
            var full = Path.Combine(root, path);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllText(full, text);
        }
        return root;
    }

    private static string WorkerState(string timerFolder, int processId, long created, string executable)
        => JsonSerializer.Serialize(new TimerWorkerState(new TimerLaunch(OperationOwner.Current(), "forged-session", timerFolder, "assembly.dll", "hash"), processId, created, executable, true, false, 0, null, 5000, null), OperationFiles.Json);

    private static void TimerState(Action<bool, string> check)
    {
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        probeJob.ReadLine(60000, "The ready probe");
        using var lookalike = H.Start(["--timer-worker-fake"]);
        using var fake = H.Start(["--timer-worker-fake", "--timer-worker"]);
        var csrss = Process.GetProcessesByName("csrss").FirstOrDefault()?.Id ?? 4;
        var cases = new List<(string Label, Func<string, string> Content, bool EndsWorker)>
        {
            ("a launch that is null", _ => "{\"launch\":null}", false),
            ("a huge file", _ => new string('x', 300_000), false),
            ("an empty object", _ => "{}", false),
            ("a duplicate property", _ => "{\"launch\":{},\"launch\":{}}", false),
            ("the process id of a protected system process", folder => WorkerState(folder, 4, 1, "System"), false),
            ("the process id of a protected service process", folder => WorkerState(folder, csrss, 1, @"C:\Windows\System32\csrss.exe"), false),
            ("the identity of an ordinary program that is not a timer worker", folder => WorkerState(folder, probe.Id, probe.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), false),
            ("the identity of a program whose command line only contains the text --timer-worker inside a longer argument", folder => WorkerState(folder, lookalike.Id, lookalike.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), false),
            ("the identity of a real timer worker", folder => WorkerState(folder, fake.Id, fake.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), true),
        };
        var state = Path.Combine(H.Local, H.Name("timerstate"));
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        try
        {
            foreach (var item in cases)
            {
                var id = H.Name("state");
                var root = Path.Combine(H.Local, id);
                var operations = Path.Combine(root, "operations");
                var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
                try
                {
                    Legacy(root, (@"operations\journal.json", "journal bytes"), (@"operations\windows-timer\session.json", item.Content(PolicyRootSecurity.Normalize(timer))));
                    Exception? failure = null; var migrated = false;
                    try { migrated = PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
                    check(failure is null && migrated && H.Read(Path.Combine(operations, "journal.json")) == "journal bytes", "The first migration completes when the old timer state holds " + item.Label + ": " + failure?.Message);
                    check(!probe.HasExited, "No program is ended because of " + item.Label);
                    if (item.EndsWorker) check(fake.WaitForExit(15000), "A timer worker identified by the old state, its executable and its command line is ended before its folder is moved");
                    else check(!fake.HasExited && !lookalike.HasExited, "The timer worker of another case keeps running");
                    check(!lookalike.HasExited, "A program whose command line only contains --timer-worker inside a longer argument is never ended");
                }
                finally { H.Forget(root, operations); H.Delete(root); H.Sweep(id); }
            }
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null); Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null);
            if (!probe.HasExited) probe.Kill(true);
            if (!fake.HasExited) fake.Kill(true);
            if (!lookalike.HasExited) lookalike.Kill(true);
            H.Delete(state);
        }
    }

    private static void Exits(Action<bool, string> check)
    {
        var id = H.Name("exits");
        var root = Path.Combine(H.Local, id);
        try
        {
            check(!PolicyRootSecurity.Secure(root, DataFolder.Kind), "A fresh data folder is created protected");
            File.WriteAllText(Path.Combine(root, "history.json"), "undo history");
            var renamed = root + ".secure-prank";
            var result = H.Standard("rename", root, renamed);
            check(result == "RENAMED" && !Directory.Exists(root) && Directory.Exists(renamed), "A standard user can rename the protected data folder while the app is stopped (" + result + ")");
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            check(File.Exists(Path.Combine(root, "history.json")) && H.Read(Path.Combine(root, "history.json")) == "undo history", "The next start takes the renamed folder back with its undo history instead of creating an empty one");
            var other = root + ".secure-other";
            PolicyRootSecurity.Secure(other, DataFolder.Kind);
            File.WriteAllText(Path.Combine(other, "other.json"), "other data");
            var planted = Legacy(root + ".secure-planted", ("keep.txt", "planted"));
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            check(File.Exists(Path.Combine(other, "other.json")) && File.Exists(Path.Combine(planted, "keep.txt")), "A protected folder or a planted folder that only matches a leftover name is never deleted because of its name");
        }
        finally { H.Forget(root, root + ".secure-other", root + ".secure-prank"); H.Delete(root); H.Sweep(id); }

        var hooks = typeof(DataFolder).GetMethod("ResumeInterrupted", [typeof(string)]) is not null;
        foreach (var at in hooks ? new[] { "detached", "sealed", "copied" } : new[] { "detached" })
        {
            var window = H.Name("window");
            var windowRoot = Path.Combine(H.Local, window);
            try
            {
                Legacy(windowRoot, ("A.txt", "A"), ("B.txt", "B"), (@"sub\C.txt", "C"), (@"tools\skipped.bin", "a program from before protection"));
                File.WriteAllBytes(Path.Combine(windowRoot, "big.bin"), new byte[3 << 20]);
                var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "20000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = at };
                using var child = H.Start(["--child-secure-data", windowRoot], env);
                var clock = Stopwatch.StartNew();
                string[] legacyFolders = [];
                while (clock.Elapsed < TimeSpan.FromSeconds(40))
                {
                    legacyFolders = Directory.GetDirectories(H.Local, window + ".legacy-*");
                    var secure = Directory.GetDirectories(H.Local, window + ".secure-*");
                    var ready = at switch { "copied" => secure.Length == 1 && Directory.Exists(windowRoot) && File.Exists(Path.Combine(secure[0], "big.bin")), "detached" => legacyFolders.Length == 1 && !Directory.Exists(windowRoot), _ => legacyFolders.Length == 1 && !Directory.Exists(windowRoot) && secure.Length == 1 && File.Exists(Path.Combine(secure[0], ".migrated")) };
                    if (ready) break;
                    Thread.Sleep(100);
                }
                check(!child.HasExited, "The migration is paused at " + at + " (" + string.Join(", ", legacyFolders.Select(Path.GetFileName)) + ")");
                if (at == "detached") File.WriteAllText(Path.Combine(legacyFolders[0], "A.txt"), "A changed in the window");
                if (at == "copied") File.WriteAllText(Path.Combine(windowRoot, "B.txt"), "B changed before the switch");
                child.Kill(true); child.WaitForExit();
                var again = H.Child(["--child-secure-data", windowRoot]);
                check(again.Exit == 0 && PolicyRootSecurity.Problem(windowRoot, DataFolder.Kind) is null, "The next start finishes after a kill at " + at + ": " + again.Output);
                var expectA = at == "detached" ? "A changed in the window" : "A";
                var expectB = at == "copied" ? "B changed before the switch" : "B";
                check(H.Read(Path.Combine(windowRoot, "A.txt")) == expectA && H.Read(Path.Combine(windowRoot, "B.txt")) == expectB && H.Read(Path.Combine(windowRoot, "sub", "C.txt")) == "C" && H.Length(Path.Combine(windowRoot, "big.bin")) == 3 << 20,
                    "After a kill at " + at + " the data folder holds the newest data of every file");
                check(Directory.GetDirectories(H.Local, window + ".secure-*").Length == 0, "No unfinished protected copy is left beside the data folder after a kill at " + at);
                var kept = H.Aside(windowRoot);
                check(kept.Length == 1 && File.Exists(Path.Combine(kept[0], "tools", "skipped.bin")) && !File.Exists(Path.Combine(kept[0], "A.txt")) && !File.Exists(Path.Combine(kept[0], "B.txt")) &&
                    !File.Exists(Path.Combine(kept[0], "sub", "C.txt")) && !File.Exists(Path.Combine(kept[0], "big.bin")),
                    "After a kill at " + at + " the folder kept aside holds only what was skipped, not a second copy of the data: " + string.Join(", ", kept.SelectMany(H.Names)));
            }
            finally { H.Forget(windowRoot); H.Delete(windowRoot); H.Sweep(window); }
        }

        var strays = H.Name("strays");
        var strayRoot = Path.Combine(H.Local, strays);
        try
        {
            Legacy(strayRoot, ("A.txt", "A"), ("B.txt", "B"));
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "5000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached", ["ROO_INDUSTRIES_TEST_MIGRATION_STRAY_PAUSE_MS"] = "250" };
            using var child = H.Job(["--child-secure-data", strayRoot], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(strayRoot) && clock.Elapsed < TimeSpan.FromSeconds(40)) Thread.Sleep(50);
            using var writer = H.Job(["--child-writer", strayRoot, "9000", "6"]);
            child.Finish(60000, "The data folder protection");
            writer.Finish(30000, "The folder writer");
            if (writer.ExitCode != 0) throw new InvalidOperationException("The folder writer failed: " + writer.Output + writer.Error);
            var childOutput = child.Output + child.Error;
            var writerOutput = writer.Output;
            check(child.ExitCode == 0 && childOutput.Contains("SECURED"), "A writer that recreates the data folder six times while it is being protected does not stop the migration: " + childOutput.Trim() + " / " + writerOutput.Trim());
            check(PolicyRootSecurity.Problem(strayRoot, DataFolder.Kind) is null && H.Read(Path.Combine(strayRoot, "A.txt")) == "A" && H.Read(Path.Combine(strayRoot, "B.txt")) == "B", "The protected data folder keeps the original data after the writer interfered");
            var count = int.Parse(System.Text.RegularExpressions.Regex.Match(writerOutput, @"recreated (\d+)").Groups[1].Value);
            check(count >= 4 && Enumerable.Range(0, count).All(index => File.Exists(Path.Combine(strayRoot, "writer-" + index + ".txt"))), "Everything the writer saved while the folder was missing is folded in (" + count + " files)");
        }
        finally { H.Forget(strayRoot); H.Delete(strayRoot); H.Sweep(strays); }
    }

    private static bool Identified(string root)
    {
        using var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey);
        return key?.GetValue(PolicyRootSecurity.MarkerName(root) + "|identity") is string;
    }

    private static void MarkerIdentity(Action<bool, string> check)
    {
        var id = H.Name("identity");
        var root = Path.Combine(H.Local, id);
        var away = root + "-away";
        var other = root + "-other";
        var upgraded = root + "-upgraded";
        var gone = root + "-gone";
        var damaged = root + "-damaged";
        var unplugged = Path.Combine(root + "-unplugged", "process-rules");
        var system = root + "-system";
        var hive = Path.Combine(H.Local, H.Name("identity-hive"));
        Directory.CreateDirectory(hive);
        using var isolated = new DataRootPrivateHive(Path.Combine(hive, "machine.hive"));
        try
        {
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            var marker = PolicyRootSecurity.MarkerName(root);
            string[] own;
            var identified = Identified(root);
            using (var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey)!)
            {
                own = key.GetValueNames().Where(name => name == marker || name.StartsWith(marker + "|", StringComparison.Ordinal)).ToArray();
                check(key.GetValueKind(marker) == RegistryValueKind.String && Equals(key.GetValue(marker), WindowsIdentity.GetCurrent().User!.Value) &&
                    key.GetValueKind(marker + PolicyRootSecurity.ProtectedAtSuffix) == RegistryValueKind.QWord, "Older versions still read the marker: its own value is the Windows user and its protection time keeps its form");
            }
            Thread.Sleep(100);
            var journal = Path.Combine(root, "journal.json");
            File.WriteAllText(journal, "{}");
            check(PolicyRootSecurity.WrittenAfterProtection(journal) && !PolicyRootSecurity.SavedBeforeProtection(journal), "A file in the real protected data folder is trusted");
            var moved = H.Standard("rename", root, away);
            var planted = H.Standard("plant", root, "journal.json|{}");
            check(moved == "RENAMED" && planted == "PLANTED", "The data folder is replaced while the app is stopped (" + moved + ", " + planted + ")");
            check(!PolicyRootSecurity.WrittenAfterProtection(journal) && PolicyRootSecurity.SavedBeforeProtection(journal), "A replaced data folder isn't trusted: its recent file needs the earlier-version confirmation");
            check(identified && own.All(name => name == marker || name.Contains('|')), "The folder identity sits in its own value, which older versions skip: " + string.Join(", ", own));
            PolicyRootSecurity.Secure(other, DataFolder.Kind);
            Thread.Sleep(100);
            File.WriteAllText(Path.Combine(other, "journal.json"), "{}");
            H.Delete(root);
            var swapped = H.Standard("rename", other, root);
            check(swapped == "RENAMED" && PolicyRootSecurity.Problem(root, DataFolder.Kind, deep: false) is null && !PolicyRootSecurity.WrittenAfterProtection(journal),
                "Another protected folder moved into the path isn't trusted either (" + swapped + ")");
            check(H.StandardLaunches.Count > 1 && H.StandardLaunches.Distinct().Count() == 1, "Every standard-token child runs the same fixed command, with its paths passed separately");
            Exception? taken = null;
            try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { taken = error; }
            check(taken is UnauthorizedAccessException && !DataFolder.Secured(root), "The app doesn't take that folder as its own: " + taken?.Message);
            var before = PolicyRootSecurity.ProtectedAt(root);
            PolicyRootSecurity.RepairMarkedDataRoot(root);
            var aside = H.Aside(root);
            check(aside.Length == 1 && File.Exists(Path.Combine(aside[0], "journal.json")) && !File.Exists(journal) && DataFolder.Secured(root) && PolicyRootSecurity.ProtectedAt(root) > before,
                "Its repair moves that folder aside and starts a fresh one with a new identity and protection time, so its contents get no trust");

            using (PrivilegeScope.FilePolicy())
            {
                var owned = new DirectorySecurity();
                owned.SetOwner(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null));
                owned.SetAccessRuleProtection(true, false);
                foreach (FileSystemAccessRule rule in new DirectoryInfo(root).GetAccessControl().GetAccessRules(true, false, typeof(SecurityIdentifier))) owned.AddAccessRule(rule);
                new DirectoryInfo(system).Create(owned);
            }
            var described = new DirectoryInfo(system).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.Owner | AccessControlSections.Access);
            var common = Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts", "BrandCompatibility.Common.ps1");
            var (_, scripted) = H.Run("powershell.exe", "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \". $env:ROO_INDUSTRIES_COMMON; Get-RooIndustriesFolderProblem $env:ROO_INDUSTRIES_FOLDER\"", env: new() { ["ROO_INDUSTRIES_COMMON"] = common, ["ROO_INDUSTRIES_FOLDER"] = system });
            check(PolicyRootSecurity.Problem(system, DataFolder.Kind, deep: false) == "the folder owner is not Administrators" && scripted.Trim() == "it is not owned by Administrators",
                "A protected folder owned by SYSTEM isn't trusted, by the app or by its scripts, for its owner alone: " + scripted.Trim() + " " + described);

            foreach (var folder in new[] { upgraded, gone, damaged }) PolicyRootSecurity.Secure(folder, DataFolder.Kind);
            using (var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!) key.SetValue(PolicyRootSecurity.MarkerName(unplugged), WindowsIdentity.GetCurrent().User!.Value, RegistryValueKind.String);
            using (var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!)
                foreach (var folder in new[] { upgraded, gone, damaged }) key.DeleteValue(PolicyRootSecurity.MarkerName(folder) + "|identity", false);
            var kept = PolicyRootSecurity.ProtectedAt(upgraded);
            H.Delete(gone);
            var broken = H.Standard("rename", damaged, damaged + "-old") + " " + H.Standard("plant", damaged, "journal.json|{}");
            check(broken == "RENAMED PLANTED", "A pre-identity marked folder is replaced by a standard user (" + broken + ")");
            var settles = H.Has(typeof(PolicyRootSecurity), "SettleMarkers");
            check(settles, "The app settles its markers when it starts");
            if (!settles) return;
            H.Api(typeof(PolicyRootSecurity), "SettleMarkers");
            check(Identified(upgraded) && PolicyRootSecurity.ProtectedAt(upgraded) == kept, "A pre-identity marker whose folder passes the check gets its identity and keeps its protection time");
            check(!PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(gone)) && PolicyRootSecurity.ProtectedAt(gone) is null, "A marker whose folder is gone is pruned at start");
            check(PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(unplugged)), "A marker whose drive or profile folder isn't there is kept, since its folder may come back");
            check(PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(damaged)) && !Identified(damaged) && !PolicyRootSecurity.WrittenAfterProtection(Path.Combine(damaged, "journal.json")),
                "A pre-identity marker whose folder fails the check stays and is never trusted");
            Exception? refused = null;
            try { PolicyRootSecurity.Secure(damaged, DataFolder.Kind); } catch (Exception error) { refused = error; }
            check(refused is UnauthorizedAccessException && refused.Message.Contains("changed without administrator rights"), "That folder still gets today's refusal: " + refused?.Message);
        }
        finally
        {
            H.Delete(root, away, other, upgraded, gone, damaged, damaged + "-old", system); H.Sweep(id);
            isolated.Dispose();
            H.Delete(hive);
        }
    }

    private static void Unreadable(Action<bool, string> check)
    {
        var id = H.Name("unreadable");
        var root = Path.Combine(H.Local, id);
        var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        try
        {
            Legacy(root, ("ok.txt", "plain data"), (@"settings\keep.json", "settings"), ("denied.txt", "secret"), ("offline.txt", "in the cloud"), ("sparse.dat", "sparse"), ("stream.txt", "main stream"), ("enc.txt", "encrypted"), ("ro.txt", "read only and hidden"));
            var denied = new FileInfo(Path.Combine(root, "denied.txt")); var rule = denied.GetAccessControl();
            rule.AddAccessRule(new FileSystemAccessRule(admins, FileSystemRights.ReadData, AccessControlType.Deny)); denied.SetAccessControl(rule);
            File.SetAttributes(Path.Combine(root, "offline.txt"), FileAttributes.Offline);
            H.Run("fsutil.exe", "sparse setflag \"" + Path.Combine(root, "sparse.dat") + "\"");
            File.WriteAllText(Path.Combine(root, "stream.txt") + ":extra", "hidden stream");
            var encrypted = true;
            try { File.Encrypt(Path.Combine(root, "enc.txt")); } catch (Exception error) when (error is IOException or PlatformNotSupportedException or UnauthorizedAccessException) { encrypted = false; }
            File.SetAttributes(Path.Combine(root, "ro.txt"), FileAttributes.ReadOnly | FileAttributes.Hidden);
            File.WriteAllText(@"\\?\" + Path.Combine(root, "NUL"), "device name");
            var deep = root; for (var level = 0; level < 3000; level++) deep = Path.Combine(deep, "d");
            Directory.CreateDirectory(H.Long(deep)); File.WriteAllText(H.Long(Path.Combine(deep, "deep.txt")), "deep data");

            var run = H.Child(["--child-secure-data", root]);
            check(run.Exit == 0 && run.Output.Contains("SECURED migrated=True"), "One unreadable entry does not fail the whole migration: " + run.Output);
            check(H.Read(Path.Combine(root, "ok.txt")) == "plain data" && H.Read(Path.Combine(root, "settings", "keep.json")) == "settings", "Readable entries are carried");
            check(H.Read(H.Long(Path.Combine(deep, "deep.txt"))) == "deep data", "A deeply nested folder with a very long path is carried");
            var attributes = File.GetAttributes(Path.Combine(root, "ro.txt"));
            check(H.Read(Path.Combine(root, "ro.txt")) == "read only and hidden" && attributes.HasFlag(FileAttributes.ReadOnly) && attributes.HasFlag(FileAttributes.Hidden), "Read-only and hidden flags are kept on carried files");
            var skipped = new List<string> { "denied.txt", "offline.txt", "sparse.dat", "stream.txt" };
            if (encrypted) skipped.Add("enc.txt");
            check(skipped.All(name => !Path.Exists(Path.Combine(root, name))), "Unreadable, cloud, sparse, encrypted and extra-stream entries are not carried as trusted: carried anyway = " + string.Join(", ", skipped.Where(name => Path.Exists(Path.Combine(root, name)))) + " (encrypted=" + encrypted + ")");
            var aside = H.Aside(root);
            check(aside.Length == 1 && skipped.All(name => Path.Exists(Path.Combine(aside[0], name))) && !File.Exists(Path.Combine(aside[0], "ok.txt")), "Those entries are kept aside and the carried ones are not duplicated there");
            check(PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "The protected folder still passes the deep check");
        }
        finally { H.Forget(root); H.Delete(root); H.Sweep(id); }
    }

    private static string ScenarioTaskXml(WindowsIdentity identity) => "<?xml version=\"1.0\" encoding=\"UTF-16\"?><Task version=\"1.2\" xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\"><RegistrationInfo><Description>data folder scenario</Description></RegistrationInfo><Triggers><TimeTrigger><StartBoundary>2030-12-31T00:00:00</StartBoundary><Enabled>true</Enabled></TimeTrigger></Triggers><Principals><Principal id=\"Author\"><UserId>" + identity.User!.Value + "</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals><Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><Enabled>true</Enabled></Settings><Actions Context=\"Author\"><Exec><Command>cmd.exe</Command><Arguments>/c exit 0</Arguments></Exec></Actions></Task>";

    private static void TimerRefused(Action<bool, string> check)
    {
        var id = H.Name("refused");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
        var prefix = "RooIndustriesDfScratch.Refused.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        var state = Path.Combine(H.Local, H.Name("refusedstate"));
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
        var debug = -1;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", prefix);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        try
        {
            var session = WorkerState(PolicyRootSecurity.Normalize(timer), worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"), (@"operations\windows-timer\session.json", session));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            RooIndustriesProcessFixture.Allow(worker.Handle, 0);
            debug = RooIndustriesProcessFixture.SetDebug(false);
            Exception? legacy = null;
            try { TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { legacy = error; }
            check(legacy is System.ComponentModel.Win32Exception { NativeErrorCode: 5 } && !worker.HasExited, "A timer worker that cannot be opened is reported with its Windows error and left running: " + legacy?.Message);
            Exception? failure = null;
            try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
            RooIndustriesProcessFixture.RestoreDebug(debug);
            debug = -1;
            check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 5 }, "A data folder move that cannot end the old timer worker stops with its Windows error: " + failure?.Message);
            check(Enabled(task), "The governor task that move disabled is turned back on");
            var load = typeof(DataFolder).GetMethod("Load", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)!;
            check(load.Invoke(null, [PolicyRootSecurity.MarkerName(root)]) is null, "That move leaves no suspension record behind");
        }
        finally
        {
            if (debug >= 0) RooIndustriesProcessFixture.RestoreDebug(debug);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", null);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null);
            if (!worker.HasExited) worker.Kill(true);
            H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F");
            File.Delete(xml); H.Forget(root); H.Delete(root); H.Delete(state); H.Sweep(id);
        }
    }

    private static void TimerLateExit(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var control = Path.Combine(H.Local, H.Name("lateexit"));
        Directory.CreateDirectory(control);
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker", "--exit-on-stop", control]);
        try
        {
            var roots = TimerControl.RootsOf(control);
            File.WriteAllText(Path.Combine(roots.State, "session.json"), WorkerState(roots.Control, worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            Exception? failure = null;
            try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [roots]); }
            catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
            var retired = File.Exists(Path.Combine(control, "retired.json")) && !File.Exists(Path.Combine(control, "stop.json"));
            check(failure is null && worker.HasExited && retired, "A timer worker that ends before it releases is retired like one already gone: " + failure?.Message);
        }
        finally { if (!worker.HasExited) worker.Kill(); H.Delete(control); }
        var refusedControl = Path.Combine(H.Local, H.Name("releasefail"));
        Directory.CreateDirectory(refusedControl);
        var refusedRoots = TimerControl.RootsOf(refusedControl);
        var refusedState = Path.Combine(refusedRoots.State, "session.json");
        using var refusing = H.Start(["--timer-worker-fake", "--timer-worker", "--exit-on-stop", refusedControl, refusedState]);
        try
        {
            File.WriteAllText(refusedState, WorkerState(refusedRoots.Control, refusing.Id, refusing.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            Exception? failure = null;
            try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [refusedRoots]); }
            catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
            check(failure is IOException && !File.Exists(Path.Combine(refusedControl, "retired.json")), "A timer worker that records a failed release is not retired: " + failure?.Message);
        }
        finally { if (!refusing.HasExited) refusing.Kill(); H.Delete(refusedControl); }
        var opened = typeof(TimerControl).GetProperty("StateReadForTest", flags);
        foreach (var fails in new[] { true, false })
        {
            var goneControl = Path.Combine(H.Local, H.Name("goneatopen"));
            Directory.CreateDirectory(goneControl);
            var goneRoots = TimerControl.RootsOf(goneControl);
            var goneState = Path.Combine(goneRoots.State, "session.json");
            using var ending = H.Start(["--timer-worker-fake", "--timer-worker"]);
            try
            {
                File.WriteAllText(goneState, WorkerState(goneRoots.Control, ending.Id, ending.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
                opened?.SetValue(null, (Action<int>)(id =>
                {
                    if (id != ending.Id) return;
                    if (fails)
                    {
                        var state = JsonSerializer.Deserialize<TimerWorkerState>(File.ReadAllText(goneState), OperationFiles.Json)!;
                        File.WriteAllText(goneState, JsonSerializer.Serialize(state with { ReleaseStatus = unchecked((int)0xC0000245), Error = "release refused by the fake worker" }, OperationFiles.Json));
                    }
                    ending.Kill();
                    ending.WaitForExit();
                }));
                Exception? failure = null;
                try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [goneRoots]); }
                catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
                finally { opened?.SetValue(null, null); }
                var retired = File.Exists(Path.Combine(goneControl, "retired.json"));
                if (fails) check(opened is not null && failure is IOException && !retired && File.Exists(goneState), "A timer worker that records a failed release and ends before it is opened keeps its state: " + failure?.Message);
                else check(opened is not null && failure is null && retired, "A timer worker that ends before it is opened with no failed release is retired: " + failure?.Message);
            }
            finally { if (!ending.HasExited) ending.Kill(); H.Delete(goneControl); }
        }
        var timeout = typeof(TimerControl).Assembly.GetType("RooIndustries.Optimization.ProcessOutput.ProcessStop")?.GetProperty("TimeoutForTest", flags);
        var exitOperations = Path.Combine(H.Local, H.Name("timeoutexit"));
        var exitTimer = Path.Combine(exitOperations, OperationsFolder.TimerFolder);
        Directory.CreateDirectory(exitTimer);
        using var exiting = H.Start(["--timer-worker-fake", "--timer-worker"]);
        try
        {
            File.WriteAllText(Path.Combine(exitTimer, "session.json"), WorkerState(PolicyRootSecurity.Normalize(exitTimer), exiting.Id, exiting.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            timeout?.SetValue(null, exiting.Id);
            Exception? failure = null;
            var ended = false;
            try { ended = TimerControl.EndLegacyWorker(exitOperations, null); } catch (Exception error) { failure = error; }
            finally { timeout?.SetValue(null, 0); }
            check(failure is null && ended && exiting.HasExited, "A legacy timer worker that exits after its stop wait times out still counts as ended: " + failure?.Message);
        }
        finally { if (!exiting.HasExited) exiting.Kill(); H.Delete(exitOperations); }
        var hook = typeof(TimerControl).GetProperty("CommandLineFailureForTest", flags);
        foreach (var live in new[] { true, false })
        {
            var operations = Path.Combine(H.Local, H.Name("cmdline"));
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.CreateDirectory(timer);
            using var legacy = H.Start(["--timer-worker-fake", "--timer-worker"]);
            try
            {
                var session = WorkerState(PolicyRootSecurity.Normalize(timer), legacy.Id, legacy.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
                File.WriteAllText(Path.Combine(timer, "session.json"), session);
                hook?.SetValue(null, (Func<int>)(() => { if (!live) { legacy.Kill(); legacy.WaitForExit(); } return 299; }));
                Exception? failure = null;
                var ended = false;
                try { ended = TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { failure = error; }
                finally { hook?.SetValue(null, null); }
                if (live) check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 299 } && !legacy.HasExited, "A timer worker whose command line cannot be read keeps that Windows error and keeps running: " + failure?.Message);
                else check(failure is null && !ended, "A timer worker that ends while its command line is read counts as gone: " + failure?.Message);
            }
            finally { if (!legacy.HasExited) legacy.Kill(); H.Delete(operations); }
        }
    }

    private static void StopIdentity(Action<bool, string> check)
    {
        var stop = typeof(TimerControl).Assembly.GetType("RooIndustries.Optimization.ProcessOutput.ProcessStop");
        var failure = stop?.GetProperty("IdentityFailureForTest", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static);
        var copy = Path.Combine(H.Local, H.Name("identity") + Path.GetExtension(Environment.ProcessPath));
        File.Copy(Environment.ProcessPath!, copy);
        using var live = H.Start(["--timer-worker-fake"]);
        var created = live.StartTime.ToUniversalTime().ToFileTimeUtc();
        string Open(string image)
        {
            if (stop is null) return "no shared stop";
            object?[] arguments = [live.Id, created, 1L, image, null, 0];
            var result = stop.GetMethod("Open")!.Invoke(null, arguments);
            (arguments[4] as IDisposable)?.Dispose();
            return result + " " + arguments[5];
        }
        try
        {
            var different = Open(copy);
            check(different == "Different 0" && !live.HasExited, "A live process whose image is a different file is reported as a different process: " + different);
            failure?.SetValue(null, 13);
            string failed;
            try { failed = Open(@"\\?\" + Environment.ProcessPath); }
            finally { failure?.SetValue(null, 0); }
            check(failure is not null && failed == "Error 13" && !live.HasExited, "A file identity read that fails with Windows error 13 stays that error: " + failed);
            var same = Open(@"\\?\" + Environment.ProcessPath);
            check(same == "Running 0", "The same file under another spelling is the same process: " + same);
        }
        finally { if (!live.HasExited) live.Kill(); File.Delete(copy); }
    }

    private static void TimerUnverified(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        static string Receipt(string folder, int processId, string start)
        {
            var node = System.Text.Json.Nodes.JsonNode.Parse(WorkerState(folder, processId, start == "zero" ? 0 : -1, Environment.ProcessPath!))!.AsObject();
            if (start == "omitted") foreach (var name in node.Select(pair => pair.Key).Where(key => key.Equals("CreationTime", StringComparison.OrdinalIgnoreCase)).ToArray()) node.Remove(name);
            return node.ToJsonString();
        }
        foreach (var start in new[] { "negative", "zero", "omitted" })
        {
            var control = Path.Combine(H.Local, H.Name("unverified"));
            Directory.CreateDirectory(control);
            var roots = TimerControl.RootsOf(control);
            var stateFile = Path.Combine(roots.State, "session.json");
            using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
            try
            {
                File.WriteAllText(stateFile, Receipt(roots.Control, worker.Id, start));
                Exception? failure = null;
                try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [roots]); }
                catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
                var retired = File.Exists(Path.Combine(control, "retired.json"));
                check(failure is not null && !retired && File.Exists(stateFile) && !worker.HasExited, "A timer worker recorded with a " + start + " start time is not treated as stopped: " + failure?.Message);
            }
            finally { if (!worker.HasExited) worker.Kill(); H.Delete(control); }
            var operations = Path.Combine(H.Local, H.Name("unverifiedlegacy"));
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.CreateDirectory(timer);
            using var legacy = H.Start(["--timer-worker-fake", "--timer-worker"]);
            try
            {
                File.WriteAllText(Path.Combine(timer, "session.json"), Receipt(PolicyRootSecurity.Normalize(timer), legacy.Id, start));
                Exception? failure = null;
                var ended = false;
                try { ended = TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { failure = error; }
                check(failure is not null && !ended && !legacy.HasExited, "A legacy timer worker recorded with a " + start + " start time stops the move and keeps running: " + failure?.Message);
            }
            finally { if (!legacy.HasExited) legacy.Kill(); H.Delete(operations); }
        }
    }

    private static void TimerUnwind(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var id = H.Name("unwind");
        var root = Path.Combine(H.Local, id);
        var timer = Path.Combine(root, "operations", OperationsFolder.TimerFolder);
        var prefix = "RooIndustriesDfScratch.Unwind.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        var state = Path.Combine(H.Local, H.Name("unwindstate"));
        var started = typeof(TimerControl).GetProperty("WorkerStartedForTest", flags);
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
        int? debug = null;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", prefix);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        try
        {
            var session = WorkerState(PolicyRootSecurity.Normalize(timer), worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"), (@"operations\windows-timer\session.json", session));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            RooIndustriesProcessFixture.Allow(worker.Handle, 0x101000);
            debug = RooIndustriesProcessFixture.SetDebug(false);
            started?.SetValue(null, (Func<Microsoft.Win32.SafeHandles.SafeProcessHandle, int, int>)((_, _) => throw new InvalidOperationException("The timer restart was attempted.")));
            Exception? failure = null;
            try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
            finally { RooIndustriesProcessFixture.RestoreDebug(debug.Value); debug = null; started?.SetValue(null, null); }
            check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 5 } && !worker.HasExited, "A data folder move whose timer worker cannot be ended stops with that error: " + failure?.Message);
            check(Enabled(task), "The governor task that move disabled is turned back on");
            var record = typeof(DataFolder).GetMethod("Load", flags)!.Invoke(null, [PolicyRootSecurity.MarkerName(root)]);
            check(record?.GetType().GetProperty("Timer")?.GetValue(record) is true, "That move keeps a record to start the timer again, because the worker it ended stops later");
        }
        finally
        {
            if (debug is { } attributes) RooIndustriesProcessFixture.RestoreDebug(attributes);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", null);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null);
            if (!worker.HasExited) worker.Kill(true);
            H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F");
            File.Delete(xml); H.Forget(root); H.Delete(root); H.Delete(state); H.Sweep(id);
        }
    }

    private static void SuspendResume(Action<bool, string> check)
    {
        var id = H.Name("suspend");
        var root = Path.Combine(H.Local, id);
        var prefix = "RooIndustriesDfScratch.Quiesce.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        try
        {
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix, ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached" };
            using var child = H.Start(["--child-secure-data", root], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(root) && clock.Elapsed < TimeSpan.FromSeconds(40)) Thread.Sleep(100);
            check(!Enabled(task), "The migration disables the task while it moves the folder");
            child.Kill(true); child.WaitForExit();
            check(!Enabled(task), "A killed migration leaves the task disabled until the next start");
            check(LastRunYear(task) < 2000, "The task has not run yet");
            var again = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(again.Exit == 0 && PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "The next start finishes the migration: " + again.Output);
            check(Enabled(task), "The next start enables the task that the killed migration had disabled");
            check(LastRunYear(task) >= 2026, "The next start also starts that task again instead of waiting for its next trigger (last run year " + LastRunYear(task) + ")");
            var second = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(second.Exit == 0 && Enabled(task), "Starting again does not change the task");
            H.Run("schtasks.exe", "/Change /TN \"" + task + "\" /DISABLE");
            var third = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(third.Exit == 0 && !Enabled(task), "A task the user disabled on their own is not enabled by a later start");
        }
        finally
        {
            H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F");
            File.Delete(xml); H.Forget(root); H.Delete(root); H.Sweep(id);
        }
    }

    private static int LastRunYear(string task)
    {
        var (_, output) = H.Run("powershell.exe", "-NoProfile -NonInteractive -Command \"(Get-ScheduledTaskInfo -TaskName '" + task + "').LastRunTime.Year\"");
        return int.TryParse(output.Trim(), out var year) ? year : -1;
    }

    private static bool Enabled(string task)
    {
        var (exit, output) = H.Run("schtasks.exe", "/Query /TN \"" + task + "\" /XML");
        return exit == 0 && !System.Text.RegularExpressions.Regex.IsMatch(output, "(?s)<Settings>.*?<Enabled>false</Enabled>.*?</Settings>");
    }

    private static void RootResolution(Action<bool, string> check)
    {
        var id = H.Name("resolve");
        var selection = Path.Combine(H.Local, id);
        var legacy = Path.Combine(selection, BrandCompatibility.LegacyDataFolder);
        var current = Path.Combine(selection, "RooIndustriesOptimizationSuite");
        try
        {
            Legacy(legacy, ("A.txt", "A"), ("settings.json", "{}"));
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "8000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached" };
            using var first = H.Start(["--child-secure-data", legacy], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(legacy) && clock.Elapsed < TimeSpan.FromSeconds(40)) Thread.Sleep(50);
            check(!Directory.Exists(legacy) && !first.HasExited, "The first launch is in the middle of moving the legacy data folder");
            var resolved = H.Child(["--child-resolve", selection]);
            check(resolved.Output == "ROOT " + legacy, "A second launch during the migration still resolves the legacy data folder: " + resolved.Output);
            var second = H.Child(["--child-secure-data", resolved.Output["ROOT ".Length..]]);
            first.WaitForExit(60000);
            check(second.Exit == 0 && second.Output.Contains("SECURED migrated=False") && !Directory.Exists(current), "A second launch waits for the first and does not create a second data folder: " + second.Output);
            var plantedSelection = Path.Combine(H.Local, id + "-planted");
            var plantedLegacy = Path.Combine(plantedSelection, BrandCompatibility.LegacyDataFolder);
            Directory.CreateDirectory(plantedSelection);
            var plant = H.Standard("plant", plantedSelection, BrandCompatibility.LegacyDataFolder + @".legacy-planted\x.txt|planted", BrandCompatibility.LegacyDataFolder + @".secure-planted\.migrating|{""id"":""x"",""source"":""" + plantedLegacy.Replace("\\", "\\\\") + @""",""started"":""2026-01-01T00:00:00Z""}");
            check(plant == "PLANTED", "A standard user plants folders named like migration leftovers: " + plant);
            check(BrandCompatibility.DataRoot(plantedSelection) == Path.Combine(plantedSelection, "RooIndustriesOptimizationSuite"), "Folders a standard user planted with leftover names do not move the data folder to the legacy name");
            H.Delete(plantedSelection);
            check(H.Read(Path.Combine(legacy, "A.txt")) == "A" && PolicyRootSecurity.Problem(legacy, DataFolder.Kind) is null, "The data folder keeps its data");
            check(PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(legacy)) && !PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(current)), "Only one data folder is marked");
        }
        finally { H.Forget(legacy, current); H.Delete(selection); }
    }
}
