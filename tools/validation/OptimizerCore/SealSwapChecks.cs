#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class SealSwapChecks
{
    public static void Run(Action<bool, string> check)
    {
        var name = H.Name("seal-swap");
        var root = Path.Combine(H.Local, name);
        var canary = Path.Combine(H.Local, name + "-canary");
        Process? child = null;
        try
        {
            Directory.CreateDirectory(root);
            File.WriteAllText(Path.Combine(root, "A.txt"), "A");
            Directory.CreateDirectory(canary);
            File.WriteAllText(Path.Combine(canary, "keep.txt"), "canary");
            var security = new DirectorySecurity();
            security.SetAccessRuleProtection(true, false);
            foreach (var sid in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid })
                security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(sid, null), FileSystemRights.FullControl, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            new DirectoryInfo(canary).SetAccessControl(security);

            child = H.Start(["--child-secure-data", root], new() { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "20000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached" });
            var clock = Stopwatch.StartNew();
            string[] secure = [];
            while (clock.Elapsed < TimeSpan.FromSeconds(40) && !child.HasExited && (Directory.Exists(root) || (secure = Directory.GetDirectories(H.Local, name + ".secure-*")).Length != 1)) Thread.Sleep(50);
            check(!child.HasExited && secure.Length == 1, "The migration is paused after the data folder was moved aside");
            if (secure.Length == 1)
            {
                Directory.Move(secure[0], Path.Combine(H.Local, name + "-moved"));
                Directory.CreateDirectory(secure[0]);
                H.Junction(Path.Combine(secure[0], "stale"), canary);
            }
            check(child.WaitForExit(60000), "The paused migration finishes or refuses");
            check(File.Exists(Path.Combine(canary, "keep.txt")) && File.ReadAllText(Path.Combine(canary, "keep.txt")) == "canary",
                "Sealing a protected copy that was swapped for another folder never reaches the target of a link inside it");
            check(child.ExitCode != 0, "The swapped protected copy is refused instead of sealed");
        }
        finally
        {
            if (child is { HasExited: false }) { child.Kill(true); child.WaitForExit(); }
            child?.Dispose();
            H.Forget(root);
            H.Sweep(name);
        }
        check(!Directory.Exists(canary) && Directory.GetDirectories(H.Local, name + "*").Length == 0, "The seal swap fixture is removed");
    }
}
#endif
