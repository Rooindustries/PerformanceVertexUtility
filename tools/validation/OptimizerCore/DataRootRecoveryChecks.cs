using System.ComponentModel;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;
using H = DataRootHarness;

sealed class DataRootPrivateHive : IDisposable
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] private static extern int RegLoadAppKeyW(string file, out IntPtr key, int access, int options, int reserved);
    [DllImport("advapi32.dll")] private static extern int RegOverridePredefKey(IntPtr key, IntPtr replacement);
    [DllImport("advapi32.dll")] private static extern int RegCloseKey(IntPtr key);
    private static readonly IntPtr Machine = new(unchecked((int)0x80000002));
    private static readonly IntPtr Users = new(unchecked((int)0x80000003));
    private readonly IntPtr _predefined;
    private IntPtr _key;
    private readonly string _probe = "RooIndustriesPrivateHive-" + Guid.NewGuid().ToString("N");
    public DataRootPrivateHive(string path, string? localAppData = null)
    {
        _predefined = localAppData is null ? Machine : Users;
        if (localAppData is null) _ = RooIndustries.Optimizer.RuntimeEnvironment.LocalAppData;
        var code = RegLoadAppKeyW(path, out _key, 0xF003F, 1, 0);
        if (code != 0) throw new Win32Exception(code);
        using (var hive = RegistryKey.FromHandle(new SafeRegistryHandle(_key, false))) hive.CreateSubKey(_probe).Dispose();
        if (localAppData is not null)
        {
            using var hive = RegistryKey.FromHandle(new SafeRegistryHandle(_key, false));
            using var folders = hive.CreateSubKey(WindowsIdentity.GetCurrent().User!.Value + @"\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders");
            folders.SetValue("Local AppData", localAppData, RegistryValueKind.String);
        }
        code = RegOverridePredefKey(_predefined, _key);
        if (code != 0) { RegCloseKey(_key); throw new Win32Exception(code); }
    }
    public bool Mapped
    {
        get
        {
            using var key = (_predefined == Machine ? Registry.LocalMachine : Registry.Users).OpenSubKey(_probe);
            return key is not null;
        }
    }
    public void Dispose()
    {
        if (_key == IntPtr.Zero) return;
        var code = RegOverridePredefKey(_predefined, IntPtr.Zero);
        RegCloseKey(_key); _key = IntPtr.Zero;
        if (code != 0) throw new Win32Exception(code);
    }
}

static partial class DataFolderChecks
{
    public static void MarkedRootChild(string parent, string hive, bool acknowledge)
    {
        using var isolated = new DataRootPrivateHive(hive);
        var method = typeof(BrandCompatibility).GetMethod("DefaultDataRoot", BindingFlags.Static | BindingFlags.NonPublic)!;
        string root;
        try { root = (string)method.Invoke(null, [parent])!; }
        catch (TargetInvocationException error) { throw error.InnerException!; }
        PolicyRootSecurity.Secure(root, DataFolder.Kind);
        var notice = Path.Combine(root, "data-root-recovery.json");
        var text = File.Exists(notice) ? File.ReadAllText(notice) : null;
        if (acknowledge && H.Has(typeof(DataFolder), "RecoveryNotice") && H.Has(typeof(DataFolder), "AcknowledgeRecoveryNotice"))
        {
            var message = H.Api(typeof(DataFolder), "RecoveryNotice", root) as string;
            if (message is not null) H.Api(typeof(DataFolder), "AcknowledgeRecoveryNotice", root, message);
        }
        using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey);
        Console.WriteLine(JsonSerializer.Serialize(new { root, problem = PolicyRootSecurity.Problem(root, DataFolder.Kind), marker = markers?.GetValue(PolicyRootSecurity.MarkerName(root)), notice = text, protectedAt = PolicyRootSecurity.ProtectedAt(root)?.ToFileTimeUtc() }, OperationFiles.Json));
    }

    public static void EnsureChild(string parent, string hive)
    {
        using var users = new DataRootPrivateHive(Path.Combine(parent, "users.hive"), parent);
        using var isolated = new DataRootPrivateHive(hive);
        var root = DataFolder.Ensure();
        var unplugged = PolicyRootSecurity.MarkerName(Path.Combine(parent, "unplugged", "process-rules"));
        var notice = Path.Combine(root, "data-root-recovery.json");
        Console.WriteLine(JsonSerializer.Serialize(new
        {
            root, secured = DataFolder.Secured(root), protectedAt = PolicyRootSecurity.ProtectedAt(root)?.ToFileTimeUtc(), unplugged = PolicyRootSecurity.Marked(unplugged),
            notice = File.Exists(notice) ? File.ReadAllText(notice) : null, files = H.Names(root),
        }, OperationFiles.Json));
    }

    private static void MarkedStartOrder(Action<bool, string> check, string change)
    {
        var id = H.Name("start-" + change);
        var parent = Path.Combine(H.Local, id);
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var other = Path.Combine(parent, "other");
        var hive = Path.Combine(parent, "machine.hive");
        Directory.CreateDirectory(parent);
        try
        {
            long before;
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                before = PolicyRootSecurity.ProtectedAt(root)!.Value.ToFileTimeUtc();
                using (var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!)
                    key.SetValue(PolicyRootSecurity.MarkerName(Path.Combine(parent, "unplugged", "process-rules")), WindowsIdentity.GetCurrent().User!.Value, RegistryValueKind.String);
                if (change == "moved-in")
                {
                    PolicyRootSecurity.Secure(other, DataFolder.Kind);
                    File.WriteAllText(Path.Combine(other, "moved-in.json"), "{}");
                }
            }
            Thread.Sleep(100);
            H.Delete(root);
            if (change == "moved-in") Directory.Move(other, root);
            var start = H.Child(["--marked-root-ensure", parent, hive], new() { ["ROO_INDUSTRIES_TEST_DATA_ROOT"] = "" });
            Console.WriteLine("MEASURE start " + start.Output);
            check(start.Exit == 0, "The app starts with its data folder " + change + ": " + start.Output);
            if (start.Exit != 0) return;
            using var result = JsonDocument.Parse(start.Output);
            var data = result.RootElement;
            check(data.GetProperty("root").GetString()!.Equals(root, StringComparison.OrdinalIgnoreCase) && data.GetProperty("secured").GetBoolean() &&
                data.GetProperty("protectedAt").GetInt64() > before && !data.GetProperty("files").EnumerateArray().Any(name => name.GetString() == "moved-in.json"),
                "At start the " + change + " data folder is replaced by a fresh protected one with a new identity and protection time, and nothing from before is trusted");
            check(data.GetProperty("notice").ValueKind == JsonValueKind.String, "The app tells the user it started fresh");
            check(data.GetProperty("unplugged").GetBoolean(), "A marker whose drive or profile folder isn't there is kept at start");
            if (change == "moved-in") check(H.Aside(root) is [var kept] && File.Exists(Path.Combine(kept, "moved-in.json")), "The folder that was moved in is kept aside for review");
        }
        finally { H.Delete(parent); }
    }

    private static string? RecordedIdentity(string root)
    {
        using var key = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey);
        return key?.GetValue(PolicyRootSecurity.MarkerName(root) + PolicyRootSecurity.IdentitySuffix) as string;
    }

    private static bool Signalled(RooIndustriesJobChild child, string signal)
    {
        var clock = System.Diagnostics.Stopwatch.StartNew();
        while (!File.Exists(signal + ".held") && !child.HasExited && clock.Elapsed < TimeSpan.FromSeconds(60)) Thread.Sleep(20);
        return File.Exists(signal + ".held") && !child.HasExited;
    }

    private static void MarkSwap(Action<bool, string> check)
    {
        var parent = Path.Combine(H.Local, H.Name("mark-swap"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var other = Path.Combine(parent, "other");
        var hive = Path.Combine(parent, "machine.hive");
        var signal = Path.Combine(parent, "marking");
        Directory.CreateDirectory(parent);
        try
        {
            string? checkedIdentity;
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                PolicyRootSecurity.Secure(other, DataFolder.Kind);
                checkedIdentity = RecordedIdentity(root);
            }
            using var child = H.Job(["--marked-root-start", parent, hive], new() { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "marking", ["ROO_INDUSTRIES_TEST_HOLD_SIGNAL"] = signal });
            try
            {
                var paused = Signalled(child, signal);
                var moved = false;
                if (paused)
                {
                    try { Directory.Move(root, Path.Combine(parent, "aside")); moved = true; }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Console.WriteLine("MEASURE markRename " + error.Message); }
                    if (moved) Directory.Move(other, root);
                }
                File.WriteAllText(signal + ".release", "");
                check(paused && !moved, "The checked data folder stays in place until its identity is recorded" + (paused ? "" : ": " + child.Output + child.Error));
                var finished = child.WaitForExit(60000);
                if (finished) child.Finish(30000, "The paused start");
                string? recorded;
                using (var isolated = new DataRootPrivateHive(hive)) recorded = RecordedIdentity(root);
                check(finished && child.ExitCode == 0 && checkedIdentity is not null && recorded == checkedIdentity, "The app records the identity of the folder it checked, never one moved in after the check");
            }
            finally { child.Kill(); }
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The swap fixture and its private registry hive are removed");
    }

    private static void HoldMigrated(Action<bool, string> check)
    {
        var parent = Path.Combine(H.Local, H.Name("hold-migrated"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var journal = Path.Combine(root, "journal.json");
        var signal = Path.Combine(parent, "hold");
        var key = @"Software\RooIndustriesMarkerFixture-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(parent);
        using var owned = OwnedRegistryKey.Create(Registry.LocalMachine, key);
        var saved = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", key);
        try
        {
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            var earlier = PolicyRootSecurity.ProtectedAt(root)!.Value;
            Thread.Sleep(100);
            File.WriteAllText(journal, "{}");
            using var child = H.Job(["--child-written-after", journal], new() { ["ROO_INDUSTRIES_TEST_REGISTRY_ROOT"] = key, ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "hold", ["ROO_INDUSTRIES_TEST_HOLD_SIGNAL"] = signal });
            try
            {
                var paused = Signalled(child, signal);
                if (paused)
                {
                    Directory.Move(root, Path.Combine(parent, "earlier"));
                    PolicyRootSecurity.Secure(root, DataFolder.Kind);
                    File.WriteAllText(journal, "{}");
                    File.SetCreationTimeUtc(journal, earlier.AddMilliseconds(50));
                }
                File.WriteAllText(signal + ".release", "");
                var finished = child.WaitForExit(60000);
                if (finished) child.Finish(30000, "The paused hold");
                check(paused && finished && PolicyRootSecurity.ProtectedAt(root) > File.GetCreationTimeUtc(journal), "A folder protected again while a check waits is in place before that check reads it" + (paused ? "" : ": " + child.Output + child.Error));
                check(finished && child.Output.Trim() == "BEFORE", "The check pairs the new folder with its own protection time, so a file carried in from before still needs confirmation: " + child.Output + child.Error);
            }
            finally { child.Kill(); }
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", saved);
            H.Delete(parent);
        }
        check(!Directory.Exists(parent), "The hold fixture is removed");
    }

    private static void IdentityMoveFails(Action<bool, string> check)
    {
        var parent = Path.Combine(H.Local, H.Name("identity-move"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var rules = Path.Combine(root, "process-rules");
        var hive = Path.Combine(parent, "machine.hive");
        Directory.CreateDirectory(parent);
        try
        {
            using var isolated = new DataRootPrivateHive(hive);
            void Held(string step)
            {
                GC.Collect();
                GC.WaitForPendingFinalizers();
                check(isolated.Mapped, "The scenario's private registry stays in place " + step + ", even after a garbage collection");
            }
            Legacy(root, ("A.txt", "A"));
            PolicyRootSecurity.Secure(rules, ProtectedFolder.Rules);
            Held("once the rules folder is protected");
            var original = RecordedIdentity(rules);
            Exception? failed = null;
            using (new FileStream(Path.Combine(root, "open.lock"), FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite))
            {
                try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failed = error; }
            }
            Held("after the move fails");
            check(failed is IOException or UnauthorizedAccessException, "The data folder can't be moved into its protected copy while a file in it is open: " + failed?.Message);
            var kept = RecordedIdentity(rules);
            check(original is not null && kept == original && PolicyRootSecurity.IdentityMatches(rules), "After that failed move the rules folder inside it still matches its recorded identity: recorded " + original + ", now " + kept + ", folder matches " + PolicyRootSecurity.IdentityMatches(rules));
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            Held("after the move succeeds");
            check(PolicyRootSecurity.IdentityMatches(rules) && RecordedIdentity(rules) != original, "Once the protected copy is in place, the rules folder's recorded identity follows it: was " + original + ", now " + RecordedIdentity(rules));
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The failed move fixture and its private registry hive are removed");
    }

    private static void MarkedRootRecovery(Action<bool, string> check, string damage)
    {
        var id = H.Name("marked-" + damage);
        var parent = Path.Combine(H.Local, id);
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var hive = Path.Combine(parent, "machine.hive");
        Directory.CreateDirectory(parent);
        try
        {
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                File.WriteAllText(Path.Combine(root, "old-history.json"), "untrusted history kept exactly");
            }
            if (damage == "missing") H.Delete(root);
            else if (damage == "reparse")
            {
                var target = Path.Combine(parent, "kept-target");
                Directory.Move(root, target);
                H.Junction(root, target);
            }
            else
            {
                var security = new DirectoryInfo(root).GetAccessControl();
                security.SetOwner(WindowsIdentity.GetCurrent().User!);
                security.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.Modify, AccessControlType.Allow));
                new DirectoryInfo(root).SetAccessControl(security);
            }
            var first = H.Child(["--marked-root-start", parent, hive]);
            Console.WriteLine("MEASURE firstStart " + first.Output);
            check(first.Exit == 0, "A fresh start repairs the " + damage + " marked data root instead of refusing forever");
            if (first.Exit != 0) return;
            using var result = JsonDocument.Parse(first.Output);
            var data = result.RootElement;
            check(data.GetProperty("root").GetString()!.Equals(root, StringComparison.OrdinalIgnoreCase) && data.GetProperty("problem").ValueKind == JsonValueKind.Null && data.GetProperty("marker").GetString() == WindowsIdentity.GetCurrent().User!.Value,
                "The same marked path is protected again and its SID marker is kept");
            check(data.GetProperty("notice").ValueKind == JsonValueKind.String && !File.Exists(Path.Combine(root, "old-history.json")), "The new root records a notice without trusting the earlier history");
            var aside = H.Aside(root);
            check(damage == "missing" ? aside.Length == 0 : aside.Length == 1 && H.Read(Path.Combine(aside[0], "old-history.json")) == "untrusted history kept exactly" && data.GetProperty("notice").GetString()!.Contains(aside[0].Replace("\\", "\\\\"), StringComparison.OrdinalIgnoreCase),
                "A missing folder starts fresh; a damaged folder stays on disk and its kept path is recorded");
            var acknowledge = H.Child(["--marked-root-start", parent, hive, "acknowledge"]);
            var again = H.Child(["--marked-root-start", parent, hive]);
            check(acknowledge.Exit == 0 && again.Exit == 0 && !File.Exists(Path.Combine(root, "data-root-recovery.json")), "Acknowledging the repair notice prevents it appearing at later starts");
            var changed = Directory.CreateDirectory(Path.Combine(parent, "changed-setting")).FullName;
            var refused = H.Child(["--marked-root-start", changed, hive]);
            check(refused.Exit != 0 && refused.Output.Contains("AppData folder setting changed", StringComparison.Ordinal), "A changed AppData parent still refuses and keeps the protected folder");
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The isolated registry hive and repaired-root fixtures are removed");
    }

    private static void RefusedMarkedRoot(Action<bool, string> check, string scenario)
    {
        var parent = Path.Combine(H.Local, H.Name("marked-refused"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var hive = Path.Combine(parent, "machine.hive");
        Directory.CreateDirectory(parent);
        try
        {
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                File.WriteAllText(Path.Combine(root, "history.json"), "keep these exact bytes");
                using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!;
                if (scenario == "other-sid") markers.SetValue(PolicyRootSecurity.MarkerName(root), "S-1-5-18", RegistryValueKind.String);
                else if (scenario == "other-parent")
                {
                    var second = Path.Combine(parent, "another", "RooIndustriesOptimizationSuite");
                    PolicyRootSecurity.Secure(second, DataFolder.Kind);
                    var acl = new DirectoryInfo(root).GetAccessControl();
                    acl.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.Modify, AccessControlType.Allow));
                    new DirectoryInfo(root).SetAccessControl(acl);
                }
                else markers.SetValue(PolicyRootSecurity.MarkerName(root) + "|repair", scenario == "malformed" ? "{" : JsonSerializer.Serialize(new { owner = "S-1-5-18", root, keptAt = root + ".untrusted-" + Guid.NewGuid().ToString("N"), phase = "prepared" }, OperationFiles.Json), RegistryValueKind.String);
            }
            var before = new DirectoryInfo(root).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All);
            var refused = H.Child(["--marked-root-start", parent, hive]);
            check(refused.Exit != 0, "A " + scenario + " repair or competing marker refuses before changing data");
            check(File.ReadAllText(Path.Combine(root, "history.json")) == "keep these exact bytes" && new DirectoryInfo(root).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All) == before && H.Aside(root).Length == 0, "The " + scenario + " refusal leaves the exact data and security intact");
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The " + scenario + " marker fixture and private hive are removed");
    }

    private static void InterruptedMarkedRoot(Action<bool, string> check, string phase)
    {
        var parent = Path.Combine(H.Local, H.Name("marked-interrupted"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var hive = Path.Combine(parent, "machine.hive");
        var kept = root + ".untrusted-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(parent);
        try
        {
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                File.WriteAllText(Path.Combine(root, "old-history.json"), "untrusted history kept exactly");
                using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true)!;
                markers.SetValue(PolicyRootSecurity.MarkerName(root) + "|repair", JsonSerializer.Serialize(new { owner = WindowsIdentity.GetCurrent().User!.Value, root, keptAt = kept, phase = "moved" }, OperationFiles.Json), RegistryValueKind.String);
                Directory.Move(root, kept);
                if (phase == "created") PolicyRootSecurity.Secure(root, DataFolder.Kind);
            }
            var restarted = H.Child(["--marked-root-start", parent, hive]);
            Console.WriteLine("MEASURE interrupted " + phase + " " + restarted.Output);
            check(restarted.Exit == 0 && File.Exists(Path.Combine(root, "data-root-recovery.json")) && File.ReadAllText(Path.Combine(root, "data-root-recovery.json")).Contains(kept.Replace("\\", "\\\\"), StringComparison.OrdinalIgnoreCase), "Restart after repair " + phase + " retains the exact kept path in its notice");
            check(H.Read(Path.Combine(kept, "old-history.json")) == "untrusted history kept exactly" && !File.Exists(Path.Combine(root, "old-history.json")), "Interrupted repair never adopts the kept history");
            using (var isolated = new DataRootPrivateHive(hive))
            using (var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey))
                check(markers?.GetValue(PolicyRootSecurity.MarkerName(root) + "|repair") is null, "The completed repair clears only its pending receipt");
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The interrupted repair fixture and private registry hive are removed");
    }

    private static void RepairPathSwap(Action<bool, string> check)
    {
        var parent = Path.Combine(H.Local, H.Name("repair-path-swap"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var hive = Path.Combine(parent, "machine.hive");
        var swapped = Path.Combine(parent, "swapped-root");
        var victim = Path.Combine(parent, "unrelated-target");
        Directory.CreateDirectory(parent); Directory.CreateDirectory(victim);
        File.WriteAllText(Path.Combine(victim, "keep.txt"), "unrelated target bytes");
        var security = new DirectoryInfo(victim).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All);
        try
        {
            using (var isolated = new DataRootPrivateHive(hive)) PolicyRootSecurity.Secure(root, DataFolder.Kind);
            H.Delete(root);
            using var child = H.Job(["--marked-root-start", parent, hive], new() { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "repair-created", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "3000" });
            try
            {
                var clock = System.Diagnostics.Stopwatch.StartNew();
                while (!Directory.Exists(root) && !child.HasExited && clock.Elapsed < TimeSpan.FromSeconds(10)) Thread.Sleep(10);
                var paused = Directory.Exists(root) && !child.HasExited;
                var moved = false;
                if (paused)
                {
                    Thread.Sleep(100);
                    try { Directory.Move(root, swapped); moved = true; }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Console.WriteLine("MEASURE repairRename " + error.GetType().Name + " hresult=" + error.HResult.ToString("X8") + " " + error.Message); }
                    if (moved) H.Junction(root, victim);
                }
                Console.WriteLine("MEASURE repairRace " + JsonSerializer.Serialize(new { paused, moved, root, swapped, victim }, OperationFiles.Json));
                check(paused && !moved, "The created repair root is held against a concurrent namespace swap before its notice write" + (paused ? "" : ": " + child.Output + child.Error));
                var finished = child.WaitForExit(10000);
                if (finished) child.Finish(30000, "The held repair");
                if (finished) Console.WriteLine("MEASURE repairChild exit=" + child.ExitCode + " " + child.Output + child.Error);
                check(finished && child.ExitCode == 0 && File.Exists(Path.Combine(root, "data-root-recovery.json")), "The held repair completes its own notice at the same protected root" + (finished ? "" : ": " + child.Output + child.Error));
                check(!File.Exists(Path.Combine(victim, "data-root-recovery.json")) && File.ReadAllText(Path.Combine(victim, "keep.txt")) == "unrelated target bytes" && new DirectoryInfo(victim).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All) == security,
                    "A repair namespace race writes no privileged notice into the unrelated target and preserves its data and security");
            }
            finally { child.Kill(); }
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The repair namespace fixture and private registry hive are removed");
    }

    private static void CrashedMarkedRoot(Action<bool, string> check, string phase)
    {
        var parent = Path.Combine(H.Local, H.Name("marked-crash"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var hive = Path.Combine(parent, "machine.hive");
        Directory.CreateDirectory(parent);
        try
        {
            long before;
            using (var isolated = new DataRootPrivateHive(hive))
            {
                PolicyRootSecurity.Secure(root, DataFolder.Kind);
                before = PolicyRootSecurity.ProtectedAt(root)!.Value.ToFileTimeUtc();
                File.WriteAllText(Path.Combine(root, "history.json"), "the exact earlier history");
                var acl = new DirectoryInfo(root).GetAccessControl();
                acl.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.Modify, AccessControlType.Allow));
                new DirectoryInfo(root).SetAccessControl(acl);
            }
            using var child = H.Start(["--marked-root-start", parent, hive], new() { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "repair-" + phase, ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000" });
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var paused = false;
            while (clock.Elapsed < TimeSpan.FromSeconds(20) && !child.HasExited)
            {
                paused = H.Aside(root).Length == 1 && (phase == "moved" ? !Directory.Exists(root) : Directory.Exists(root) && !File.Exists(Path.Combine(root, "data-root-recovery.json")));
                if (paused)
                {
                    Thread.Sleep(300);
                    paused = !child.HasExited && H.Aside(root).Length == 1 && (phase == "moved" ? !Directory.Exists(root) : Directory.Exists(root) && !File.Exists(Path.Combine(root, "data-root-recovery.json")));
                    if (paused) break;
                }
                Thread.Sleep(25);
            }
            check(paused && !child.HasExited, "The actual repair pauses after " + phase + " with its pending receipt durable");
            if (!child.HasExited) { child.Kill(true); child.WaitForExit(10000); }
            var kept = H.Aside(root).Single();
            var restarted = H.Child(["--marked-root-start", parent, hive]);
            check(restarted.Exit == 0 && File.ReadAllText(Path.Combine(root, "data-root-recovery.json")).Contains(kept.Replace("\\", "\\\\"), StringComparison.OrdinalIgnoreCase), "After killing the actual repair at " + phase + ", restart reports the exact kept path");
            check(File.ReadAllText(Path.Combine(kept, "history.json")) == "the exact earlier history" && !File.Exists(Path.Combine(root, "history.json")), "Crash recovery at " + phase + " preserves the earlier data without adopting it");
            if (restarted.Exit != 0) return;
            using var result = JsonDocument.Parse(restarted.Output);
            check(result.RootElement.GetProperty("protectedAt").GetInt64() > before, "Crash recovery at " + phase + " gives the new folder its own protection time");
        }
        finally { H.Delete(parent); }
        check(!Directory.Exists(parent), "The killed repair fixture and private hive are removed");
    }
}
