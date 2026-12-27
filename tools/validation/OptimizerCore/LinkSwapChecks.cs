#if GOVERNOR_TEST_HOOKS
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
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
        Unmapped(check);
        Unnamed(check);
    }

    static void Unnamed(Action<bool, string> check)
    {
        var root = Path.Combine(H.Local, H.Name("naming-failure"));
        var rules = Path.Combine(root, "rules");
        var state = Path.Combine(rules, "host.json");
        var log = Path.Combine(rules, "logs", "governor.log");
        Directory.CreateDirectory(Path.GetDirectoryName(log)!);
        File.WriteAllText(state, "{\"value\":0}");
        Publication.Naming = 1920;
        try
        {
            string logged, saved;
            try { GovernorLog.Write(rules, new GovernorAdoption(0, false)); logged = "returned"; }
            catch (Exception error) { logged = error.GetType().Name; }
            try { OperationFiles.Write(state, new Dictionary<string, int> { ["value"] = 1 }, within: rules); saved = "written"; }
            catch (Exception error) { saved = error.GetType().Name + " " + error.HResult.ToString("X8"); }
            var left = Directory.GetFiles(rules, "*", SearchOption.AllDirectories);
            File.WriteAllText(log, "kept\n");
            try { GovernorLog.Write(rules, new GovernorAdoption(0, false)); }
            catch (Exception error) { logged += " then " + error.GetType().Name; }
            var kept = File.ReadAllText(state) + "|" + File.ReadAllText(log);
            check(logged == "returned" && saved == "IOException 80070780" && left.Length == 1 && kept == "{\"value\":0}|kept\n",
                $"A Windows error naming a just-opened file leaves the governor's log call running, fails the state save as an IO error carrying the code, leaves no new file, empty or not, and keeps the existing state and log as they were: log {logged}; save {saved}; left {string.Join(",", left.Select(Path.GetFileName))}; kept {kept}");
        }
        finally
        {
            Publication.Naming = 0;
            Directory.Delete(root, true);
        }
    }

    static void Unmapped(Action<bool, string> check)
    {
        var root = Path.Combine(H.Local, H.Name("resolve-failure"));
        var rules = Path.Combine(root, "rules");
        Directory.CreateDirectory(rules);
        Publication.Failing = 1920;
        try
        {
            string logged, saved;
            try { GovernorLog.Write(rules, new GovernorAdoption(0, false)); logged = "returned"; }
            catch (Exception error) { logged = error.GetType().Name; }
            try { OperationFiles.Write(Path.Combine(rules, "host.json"), new Dictionary<string, int> { ["value"] = 1 }, within: rules); saved = "written"; }
            catch (Exception error) { saved = error.GetType().Name + " " + error.HResult.ToString("X8"); }
            var left = Directory.GetFileSystemEntries(rules, "*", SearchOption.AllDirectories);
            check(logged == "returned" && saved == "IOException 80070780" && left.Length == 0,
                $"An unmapped Windows error while resolving the rules folder leaves the governor's log call running and fails the state save as an IO error carrying the code, writing nothing: log {logged}; save {saved}; left {string.Join(",", left.Select(Path.GetFileName))}");
        }
        finally
        {
            Publication.Failing = 0;
            Directory.Delete(root, true);
        }
    }

    static void Link(string link, string target, string owner)
    {
        H.Junction(link, target);
        var (exit, _) = H.Run("icacls.exe", "\"" + link + "\" /setowner *" + owner + " /L");
        if (exit != 0) throw new InvalidOperationException("icacls could not set the owner of " + Path.GetFileName(link) + ": exit code " + exit);
        using var handle = CreateFileW(link, 0x20000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (handle.IsInvalid) throw new Win32Exception();
        var error = GetSecurityInfo(handle, 1, 1, out var sid, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out var security);
        if (error != 0) throw new Win32Exception(error);
        string read;
        try { read = new SecurityIdentifier(sid).Value; }
        finally { LocalFree(security); }
        if (read != owner) throw new InvalidOperationException("The link " + Path.GetFileName(link) + " itself is owned by " + read + ", not " + owner);
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, int share, IntPtr security, int mode, int flags, IntPtr template);
    [DllImport("advapi32.dll")]
    static extern int GetSecurityInfo(SafeHandle handle, int type, int information, out IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl, out IntPtr security);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr block);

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
            if (at == "resolved") Publication.Resolved = _ => { Publication.Resolved = null!; Retarget(); };
            string outcome;
            try { write(Path.Combine(link, "rules")); outcome = "written"; }
            catch (Exception error) { outcome = error.Message; }
            if (at == "after") Retarget();
            var landed = Directory.GetFiles(Path.Combine(real, "rules"), "*", SearchOption.AllDirectories);
            var leaked = Directory.GetFiles(Path.Combine(other, "rules"), "*", SearchOption.AllDirectories);
            var refusal = label == "governor log" ? "written"
                : at == "before" ? "The link " + link + " is owned by an account other than SYSTEM, Administrators or TrustedInstaller"
                : "resolves through a link to another place";
            check(leaked.Length == 0 && landed.Length == (at == "after" ? 1 : 0) && outcome.Contains(at == "after" ? "written" : refusal),
                $"A {label} through a link Administrators own that is swapped for a user's link to another folder {at} it resolves writes only where it resolved or nothing, and leaves no file, empty or not, in the other folder: {(outcome == "written" ? outcome : "refused")}; landed {string.Join(",", landed.Select(Path.GetFileName))}; other {string.Join(",", leaked.Select(Path.GetFileName))}");
        }
        finally
        {
            Publication.Resolved = null!;
            if (Directory.Exists(link)) Directory.Delete(link);
            Directory.Delete(root, true);
        }
    }
}
#endif
