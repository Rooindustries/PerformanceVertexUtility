#if GOVERNOR_TEST_HOOKS
using System.Security.Principal;
using RooIndustries.Optimizer;
using RooIndustries.Storage;
using H = DataRootHarness;

static class LinkSwapChecks
{
    const string Administrators = "S-1-5-32-544";

    public static void Run(Action<bool, string> check)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User!.Value;
        foreach (var at in new[] { "before", "resolved", "after" })
        {
            Swap(check, at, user, "state save", rules => OperationFiles.Write(Path.Combine(rules, "host.json"), new Dictionary<string, int> { ["value"] = 1 }, within: rules));
            Swap(check, at, user, "governor log", rules => GovernorLog.Write(rules, new GovernorAdoption(0, false)));
        }
    }

    static void Link(string link, string target, string owner)
    {
        H.Junction(link, target);
        var (exit, output) = H.Run("icacls.exe", "\"" + link + "\" /setowner *" + owner + " /L");
        if (exit != 0) throw new InvalidOperationException("icacls could not set the owner of " + link + ": " + output);
    }

    static void Swap(Action<bool, string> check, string at, string user, string label, Action<string> write)
    {
        var root = Path.Combine(H.Local, H.Name("link-swap"));
        var real = Path.Combine(root, "real");
        var other = Path.Combine(root, "other");
        var link = Path.Combine(root, "link");
        Directory.CreateDirectory(Path.Combine(real, "rules", "logs"));
        Directory.CreateDirectory(Path.Combine(other, "rules", "logs"));
        try
        {
            Link(link, real, Administrators);
            void Retarget() { Directory.Delete(link); Link(link, other, user); }
            if (at == "before") Retarget();
            if (at == "resolved") Publication.Resolved = _ => { Publication.Resolved = null; Retarget(); };
            string outcome;
            try { write(Path.Combine(link, "rules")); outcome = "written"; }
            catch (Exception error) { outcome = error.Message; }
            finally { Publication.Resolved = null; }
            if (at == "after") Retarget();
            var landed = Directory.GetFiles(Path.Combine(real, "rules"), "*", SearchOption.AllDirectories);
            var leaked = Directory.GetFiles(Path.Combine(other, "rules"), "*", SearchOption.AllDirectories);
            var refusal = label == "governor log" ? "written"
                : at == "before" ? "The link " + link + " is owned by an account other than SYSTEM, Administrators or TrustedInstaller"
                : "resolves through a link to another place";
            check(leaked.Length == 0 && landed.Length == (at == "after" ? 1 : 0) && outcome.Contains(at == "after" ? "written" : refusal),
                $"A {label} through a link Administrators own that is swapped for a user's link to another folder {at} it resolves writes only where it resolved or nothing, and leaves no file, empty or not, in the other folder: {outcome}; landed {string.Join(",", landed.Select(Path.GetFileName))}; other {string.Join(",", leaked.Select(Path.GetFileName))}");
        }
        finally
        {
            Publication.Resolved = null;
            if (Directory.Exists(link)) Directory.Delete(link);
            Directory.Delete(root, true);
        }
    }
}
#endif
