#if GOVERNOR_TEST_HOOKS
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class TestStorageExitChecks
{
    public static void Run(Action<bool, string> check)
    {
        var fixture = Path.Combine(Path.GetTempPath(), "roo-industries-log-link-" + Guid.NewGuid().ToString("N"));
        var outside = fixture + "-outside";
        var data = Path.Combine(fixture, "data");
        var besideName = Path.GetFileName(fixture) + ".*";
        var beside = new EnumerationOptions { MatchType = MatchType.Simple };
        bool Beside() => Directory.EnumerateFileSystemEntries(Path.GetTempPath(), besideName, beside).Any();
        try
        {
            Directory.CreateDirectory(data);
            Directory.CreateDirectory(outside);
            File.WriteAllText(Path.Combine(fixture, "roo-industries-fixture.marker"), "");
            File.WriteAllText(fixture + "-rule.json", "not a rule");
            foreach (var place in new[] { "data", "other" })
                foreach (var linked in new[] { true, false })
                {
                    var policy = Path.Combine(fixture, place, "process-rules");
                    var rule = Path.Combine(policy, "rules", "game.json");
                    Directory.CreateDirectory(Path.GetDirectoryName(rule)!);
                    Directory.CreateSymbolicLink(Path.Combine(policy, "logs"), outside);
                    if (linked) File.CreateSymbolicLink(rule, fixture + "-rule.json");
                    else File.WriteAllText(rule, "not a rule");
                    var stopped = Stopped(data, policy);
                    var kind = linked ? "a linked rule file" : "a damaged rule file";
                    if (place == "other") kind += " beside the data folder";
                    var clean = !Directory.EnumerateFileSystemEntries(outside).Any();
                    var message = "Reading rules with " + kind + " and a linked logs folder";
                    message += " ends the process before it writes outside";
                    check(stopped && clean, message);
                    Directory.Delete(Path.Combine(policy, "logs"));
                    Directory.Delete(policy, true);
                }
            var hardPolicy = Damaged(Path.Combine(data, "process-rules"));
            var outsideLog = Path.Combine(outside, "governor.log");
            File.WriteAllText(outsideLog, "outside" + Environment.NewLine);
            var before = File.ReadAllBytes(outsideLog);
            Directory.CreateDirectory(Path.Combine(hardPolicy, "logs"));
            var linkedLog = CreateHardLink(Path.Combine(hardPolicy, "logs", "governor.log"), outsideLog, IntPtr.Zero);
            var hardRefused = Stopped(data, hardPolicy);
            var hardUntouched = File.ReadAllBytes(outsideLog).AsSpan().SequenceEqual(before);
            var hardName = "A governor log that is a hard link to an outside file ends the process before it writes";
            check(linkedLog && hardRefused && hardUntouched, hardName);
            Directory.Delete(hardPolicy, true);
            File.Delete(outsideLog);
            var elsewhere = Damaged(Path.Combine(outside, "process-rules"));
            var refused = Stopped(data, elsewhere);
            var untouched = Directory.EnumerateFileSystemEntries(outside, "*", SearchOption.AllDirectories).Count() == 3;
            check(refused && untouched, "Reading rules outside the test fixture ends the process before it writes there");
            Directory.Delete(elsewhere, true);
            var records = Damaged(Path.Combine(outside, "records"));
            check(Stopped(data, Path.Combine(records, "rules"), "--record-states-child"), "Listing record states outside the test fixture ends the process before it reads there");
            check(Stopped(data, Path.Combine(records, "rules", "game.json"), "--record-state-child"), "Classifying a record outside the test fixture ends the process before it reads there");
            Directory.Delete(records, true);
            var inner = Path.Combine(fixture, "roo-industries-inner");
            Directory.CreateDirectory(Path.Combine(inner, "data"));
            File.WriteAllText(Path.Combine(inner, "roo-industries-fixture.marker"), "");
            var outer = Damaged(Path.Combine(fixture, "outer", "process-rules"));
            var innerRefused = Stopped(Path.Combine(inner, "data"), outer);
            var outerUntouched = !Directory.Exists(Path.Combine(outer, "logs"));
            var innerName = "A run whose data is in an inner fixture cannot use the outer fixture's files";
            check(innerRefused && outerUntouched, innerName);
            var marked = Path.Combine(Path.GetTempPath(), "roo-industries-marker-link-" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(marked);
                File.CreateSymbolicLink(Path.Combine(marked, "roo-industries-fixture.marker"), fixture + "-rule.json");
                var markedPolicy = Damaged(Path.Combine(marked, "data", "process-rules"));
                var markRefused = Stopped(Path.Combine(marked, "data"), markedPolicy);
                var markUntouched = !Directory.Exists(Path.Combine(markedPolicy, "logs"));
                check(markRefused && markUntouched, "A folder whose marker is a link is not a test fixture");
                File.Delete(Path.Combine(marked, "roo-industries-fixture.marker"));
                File.WriteAllText(Path.Combine(marked, "roo-industries-fixture.marker"), "");
                var storeRefused = Stopped(data, Path.Combine(marked, "fixture.json"), "--fixture-store-child");
                var storeName = "Custom settings in another marked fixture are refused before they are read";
                check(storeRefused && !Directory.Exists(Path.Combine(marked, "settings")), storeName);
            }
            finally
            {
                if (Directory.Exists(marked)) Directory.Delete(marked, true);
            }
            var operations = Path.Combine(data, "operations");
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.CreateDirectory(operations);
            Directory.CreateSymbolicLink(timer, outside);
            var timerRefused = Stopped(data, operations, "--timer-child");
            var timerKept = new DirectoryInfo(timer).Attributes.HasFlag(FileAttributes.ReparsePoint);
            var timerName = "A linked timer folder in the test data is refused, not moved aside and replaced";
            check(timerRefused && timerKept && !Directory.EnumerateFileSystemEntries(outside).Any(), timerName);
            Directory.Delete(timer);
            var timerOutside = Writable(Path.Combine(fixture, "operations", OperationsFolder.TimerFolder));
            var asideRefused = Stopped(data, Path.GetDirectoryName(timerOutside)!, "--timer-child");
            var asideName = "A timer folder whose move aside would leave the test fixture is refused and stays in place";
            check(asideRefused && File.Exists(Path.Combine(timerOutside, "kept.txt")) && !Beside(), asideName);
            Writable(timer);
            var replaced = !Stopped(data, operations, "--timer-child") && !File.Exists(Path.Combine(timer, "kept.txt"));
            var asides = Directory.GetDirectories(fixture, "data.untrusted-timer-*");
            var movedInside = asides.Any(aside => File.Exists(Path.Combine(aside, "kept.txt")));
            var replacedName = "A timer folder moved aside inside the test fixture is still replaced";
            check(replaced && movedInside && Directory.Exists(timer), replacedName);
            var rules = Path.Combine(data, "linked-rules");
            Directory.CreateSymbolicLink(rules, outside);
            using (OwnedRegistryKey.Create(Registry.LocalMachine, Markers))
            {
                var rootRefused = Stopped(data, rules, "--secure-child");
                var rootKept = new DirectoryInfo(rules).Attributes.HasFlag(FileAttributes.ReparsePoint);
                var rootName = "A linked protected folder in the test data is refused, not moved aside and replaced";
                check(rootRefused && rootKept && !Directory.EnumerateFileSystemEntries(outside).Any(), rootName);
                Directory.Delete(rules);
                var plain = Directory.CreateDirectory(Path.Combine(data, "plain")).FullName;
                var secured = !Stopped(data, plain, "--secure-child");
                secured &= PolicyRootSecurity.Problem(plain, OperationsFolder.Kind) is null;
                var securedName = "A folder in the test data is still protected, its working copies inside the fixture";
                check(secured && !Beside(), securedName);
                var adopt = Path.Combine(data, "adopt");
                var candidate = adopt + ".secure-" + Guid.NewGuid().ToString("N");
                Directory.Move(plain, candidate);
                File.Delete(Path.Combine(candidate, ".migrated"));
                var legacy = Writable(Path.Combine(outside, "legacy"));
                var started = DateTime.UtcNow.ToString("o");
                var manifest = new { id = Guid.NewGuid().ToString("N"), source = adopt, legacy, started };
                var record = Path.Combine(candidate, ".migrating");
                File.WriteAllText(record, JsonSerializer.Serialize(manifest));
                var adoptRefused = Stopped(data, adopt, "--secure-child") && !Directory.Exists(adopt);
                var legacyKept = File.Exists(Path.Combine(legacy, "kept.txt")) && File.Exists(record);
                var adoptName = "A migration record naming a folder outside the test fixture is refused before use";
                check(adoptRefused && legacyKept, adoptName);
                var fixtureRefused = Stopped(data, fixture, "--secure-child");
                var fixtureKept = PolicyRootSecurity.Problem(fixture, OperationsFolder.Kind) is not null;
                var fixtureName = "Protecting the test fixture folder itself is refused before anything is made beside it";
                check(fixtureRefused && fixtureKept && !Beside(), fixtureName);
            }
        }
        finally
        {
            foreach (var place in new[] { "data", "other" })
            {
                var logs = Path.Combine(fixture, place, "process-rules", "logs");
                var linked = Directory.Exists(logs) && new DirectoryInfo(logs).Attributes.HasFlag(FileAttributes.ReparsePoint);
                if (linked) Directory.Delete(logs);
            }
            File.Delete(fixture + "-rule.json");
            foreach (var folder in Directory.GetDirectories(Path.GetTempPath(), besideName, beside))
                Directory.Delete(folder, true);
            foreach (var folder in new[] { fixture, outside })
                if (Directory.Exists(folder)) Directory.Delete(folder, true);
        }
    }

    public static readonly string[] Modes =
        ["--log-link-child", "--fixture-store-child", "--timer-child", "--secure-child", "--record-states-child", "--record-state-child"];
    private static readonly string Markers = "Software\\RooIndustriesStorageFixture-" + Guid.NewGuid().ToString("N");

    public static void Child(string mode, string path)
    {
        try
        {
            if (mode == "--fixture-store-child") CustomTweaks.UseCustomSettingsFixture(path);
            var empty = new TweakCatalog(1, "test", [], []);
            Console.WriteLine("continued " + (mode switch
            {
                "--fixture-store-child" => CustomTweaks.Merge(empty).Settings.Length.ToString(),
                "--timer-child" => OperationsFolder.EnsureTimerFolder(path),
                "--secure-child" => PolicyRootSecurity.Secure(path, OperationsFolder.Kind).ToString(),
                "--record-states-child" => OperationFiles.States(path, "*.json", OperationFiles.Complete).Length.ToString(),
                "--record-state-child" => OperationFiles.Classify(path, OperationFiles.Complete).State.ToString(),
                _ => new ProcessPolicyStore(path).ReadRules().Length.ToString(),
            }));
        }
        catch (Exception error) { Console.WriteLine("continued after " + error.GetType().Name); }
    }

    private static string Writable(string folder)
    {
        var open = Directory.CreateDirectory(folder);
        var security = open.GetAccessControl();
        var user = WindowsIdentity.GetCurrent().User!;
        const InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        var rule = new FileSystemAccessRule(user, FileSystemRights.Modify, inherit,
            PropagationFlags.None, AccessControlType.Allow);
        security.AddAccessRule(rule);
        open.SetAccessControl(security);
        File.WriteAllText(Path.Combine(folder, "kept.txt"), "kept");
        return open.FullName;
    }

    private static string Damaged(string policy)
    {
        Directory.CreateDirectory(Path.Combine(policy, "rules"));
        File.WriteAllText(Path.Combine(policy, "rules", "game.json"), "not a rule");
        return policy;
    }

    private static bool Stopped(string data, string policy, string mode = "--log-link-child")
    {
        var environment = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_DATA_ROOT"] = data };
        environment["ROO_INDUSTRIES_TEST_REGISTRY_ROOT"] = Markers;
        var (exit, output) = DataRootHarness.Child([mode, policy], environment);
        return exit == 1 && !output.Contains("continued") && output.Contains("marked test fixture folder");
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateHardLink(string link, string target, IntPtr security);
}
#endif
