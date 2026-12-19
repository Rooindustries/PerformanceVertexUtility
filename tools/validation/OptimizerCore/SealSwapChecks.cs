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
        foreach (var at in new[] { "detached", "identified", "sealed", "adopting", "folding" }) Swap(check, at);
    }

    private static Process Start(string root, string name, Dictionary<string, string> env, out bool paused)
    {
        var ready = env["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_READY"] = name + "-" + env["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"];
        using var reached = new EventWaitHandle(false, EventResetMode.ManualReset, ready);
        var child = H.Start(["--child-secure-data", root], env);
        paused = RooIndustriesJobChild.Reached(reached, child);
        return child;
    }

    private static void Swap(Action<bool, string> check, string at)
    {
        var name = H.Name("seal-swap");
        var root = Path.Combine(H.Local, name);
        var canary = Path.Combine(H.Local, name + "-canary");
        Process? child = null;
        Exception? failure = null;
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

            var held = at is "detached" or "identified";
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = held ? "detached" : "sealed" };
            child = Start(root, name, env, out var paused);
            if (at != "detached" && at != "sealed")
            {
                if (!paused) { check(false, "The first migration pauses before the restart at " + at + " (" + RooIndustriesJobChild.Ended(child) + ")"); return; }
                child.Kill(true); if (!child.WaitForExit(10000)) throw new TimeoutException("The first migration did not exit 10 s after it was ended at " + at + " (" + RooIndustriesJobChild.Ended(child) + ")"); child.Dispose();
                if (at == "folding") { Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "B.txt"), "B"); }
                env["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = at;
                child = Start(root, name, env, out paused);
            }
            if (!paused) { check(false, "The migration pauses at " + at + " (" + RooIndustriesJobChild.Ended(child) + ")"); return; }
            var secure = Directory.GetDirectories(H.Local, name + ".secure-*");
            if (child.HasExited || secure.Length != 1) { check(false, "The migration pauses at " + at + " with " + secure.Length + " protected copies (" + RooIndustriesJobChild.Ended(child) + ")"); return; }
            var swapped = false;
            try { Directory.Move(secure[0], Path.Combine(H.Local, name + "-moved")); swapped = true; }
            catch (IOException) { swapped = false; }
            if (swapped)
            {
                Directory.CreateDirectory(secure[0]);
                H.Junction(Path.Combine(secure[0], at == "sealed" ? "logs" : "stale"), canary);
            }
            check(swapped == !held, at switch
            {
                "detached" => "The protected copy cannot be moved aside while the migration is using it",
                "identified" => "An interrupted protected copy cannot be moved aside once the next start has picked it, before it is checked",
                _ => "A completed protected copy can be moved aside before it is put in place (" + at + ")",
            });
            if (!child.WaitForExit(RooIndustriesJobChild.ChildDeadline)) { check(false, "The paused migration finishes or refuses (" + at + ", " + RooIndustriesJobChild.Ended(child) + ")"); return; }
            var output = child.StandardOutput.ReadToEnd();
            check(File.Exists(Path.Combine(canary, "keep.txt")) && FileLease.IdentityOf(Path.Combine(canary, "keep.txt")) == original && Directory.GetFiles(canary).Length == 1,
                "A protected copy swapped for another folder at " + at + " never has anything written or removed through a link inside it");
            check(swapped ? child.ExitCode != 0 && output.Contains("The folder was replaced before it could be moved.") && !Directory.Exists(root) : child.ExitCode == 0,
                "A swapped protected copy is refused by its identity check and nothing is put at the live path, and a held one is finished (" + at + "): " + output.Trim());
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            try
            {
                if (child is { HasExited: false }) { child.Kill(true); if (!child.WaitForExit(10000)) throw new TimeoutException("The migration at " + at + " did not exit, so the fixture is kept."); }
                child?.Dispose();
                H.Forget(root);
                H.Delete(root);
                H.Sweep(name);
            }
            catch (Exception error) when (failure is not null) { throw new AggregateException("The seal swap check failed and its cleanup was not complete.", failure, error); }
        }
        check(!Directory.Exists(canary) && Directory.GetDirectories(H.Local, name + "*").Length == 0, "The seal swap fixture is removed (" + at + ")");
    }
}
#endif
