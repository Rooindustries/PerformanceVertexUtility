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
        foreach (var at in new[] { "detached", "identified", "sealed" }) Swap(check, at);
    }

    private static bool Paused(Process child, string name, string root, string at)
    {
        var clock = Stopwatch.StartNew();
        while (clock.Elapsed < TimeSpan.FromSeconds(40) && !child.HasExited)
        {
            var secure = Directory.GetDirectories(H.Local, name + ".secure-*");
            var legacy = Directory.GetDirectories(H.Local, name + ".legacy-*");
            if (!Directory.Exists(root) && secure.Length == 1 && (at == "detached" || legacy.Length == 1 && File.Exists(Path.Combine(secure[0], ".migrated")))) return true;
            Thread.Sleep(50);
        }
        return false;
    }

    private static void Swap(Action<bool, string> check, string at)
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
            var original = FileLease.IdentityOf(Path.Combine(canary, "keep.txt"));
            new DirectoryInfo(canary).SetAccessControl(security);

            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = at == "sealed" ? "sealed" : "detached" };
            child = H.Start(["--child-secure-data", root], env);
            var paused = Paused(child, name, root, at == "sealed" ? "sealed" : "detached");
            if (at == "identified")
            {
                child.Kill(true); child.WaitForExit(); child.Dispose();
                env["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "identified";
                child = H.Start(["--child-secure-data", root], env);
                Thread.Sleep(8000);
            }
            var secure = Directory.GetDirectories(H.Local, name + ".secure-*");
            check(paused && !child.HasExited && secure.Length == 1, "The migration is paused at " + at);
            var swapped = false;
            if (secure.Length == 1)
            {
                try { Directory.Move(secure[0], Path.Combine(H.Local, name + "-moved")); swapped = true; }
                catch (IOException) { }
                if (swapped)
                {
                    Directory.CreateDirectory(secure[0]);
                    H.Junction(Path.Combine(secure[0], at == "sealed" ? "logs" : "stale"), canary);
                }
            }
            if (at != "sealed") check(!swapped, at == "detached" ? "The protected copy cannot be moved aside while the migration is using it" : "An interrupted protected copy cannot be moved aside once the next start has picked it, before it is checked");
            check(child.WaitForExit(60000), "The paused migration finishes or refuses (" + at + ")");
            check(File.Exists(Path.Combine(canary, "keep.txt")) && FileLease.IdentityOf(Path.Combine(canary, "keep.txt")) == original && Directory.GetFiles(canary).Length == 1,
                "A protected copy swapped for another folder at " + at + " never has anything written or removed through a link inside it");
            check(swapped ? child.ExitCode != 0 : child.ExitCode == 0, "A swapped protected copy is refused instead of used, and a held one is finished (" + at + ")");
        }
        finally
        {
            if (child is { HasExited: false }) { child.Kill(true); child.WaitForExit(); }
            child?.Dispose();
            H.Forget(root);
            H.Delete(root);
            H.Sweep(name);
        }
        check(!Directory.Exists(canary) && Directory.GetDirectories(H.Local, name + "*").Length == 0, "The seal swap fixture is removed (" + at + ")");
    }
}
#endif
