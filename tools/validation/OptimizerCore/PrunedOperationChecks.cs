using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class PrunedOperationChecks
{
    private static int _pendingSeen;

    public static void Run(Action<bool, string> check)
    {
        var parent = Path.Combine(Path.GetTempPath(), "roo-industries-pruned-" + Guid.NewGuid().ToString("N"));
        var root = Path.Combine(parent, "process-rules");
        var failures = new List<string>();
        var orders = 0;
        try
        {
            new ProcessPolicyStore(root).Secure();
            var steps = Walk(root, false, int.MaxValue, int.MaxValue, failures);
            foreach (var held in new[] { false, true })
                for (var fileCut = 0; fileCut < steps; fileCut++)
                    for (var folderCut = fileCut; folderCut < steps; folderCut++)
                    {
                        Walk(root, held, fileCut, folderCut, failures);
                        orders++;
                    }
            Unlisted(check, root);
        }
        finally
        {
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
            using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            markers?.DeleteValue(PolicyRootSecurity.MarkerName(root), false);
            markers?.DeleteValue(PolicyRootSecurity.MarkerName(root) + PolicyRootSecurity.ProtectedAtSuffix, false);
        }
        foreach (var failure in failures) Console.WriteLine(failure);
        Console.WriteLine("Pruned operation orders: " + orders);
        check(_pendingSeen > 0, "A folder marked for deletion while another handle holds it stays listed in its parent (positive control)");
        check(orders > 0 && failures.Count == 0, "Checking the saved rules folder succeeds at every step the governor can prune an operation folder");
        check(!Directory.Exists(parent), "The pruned operation check removes its folder");
    }

    private static int Walk(string root, bool held, int fileCut, int folderCut, List<string> failures)
    {
        var operation = Path.Combine(root, "operations", Guid.NewGuid().ToString("N"));
        var journal = Path.Combine(operation, "journal.json");
        Directory.CreateDirectory(operation);
        File.WriteAllText(journal, "{}");
        SafeFileHandle? holder = null;
        var step = 0;
        void Prune()
        {
            if (step == fileCut) File.Delete(journal);
            if (step == folderCut && held) holder = Pending(operation);
            else if (step == folderCut) Directory.Delete(operation);
            step++;
        }
        string? problem = null;
        try
        {
            foreach (var entry in PolicyRootSecurity.Entries(new DirectoryInfo(root), ProtectedFolder.Rules, deep: true))
            {
                Prune();
                problem ??= PolicyRootSecurity.EntryProblem(entry);
                Prune();
            }
        }
        catch (Exception error) { problem = error.GetType().Name + ": " + error.Message; }
        finally { holder?.Dispose(); }
        if (problem is not null) failures.Add((held ? "held" : "free") + " file " + fileCut + " folder " + folderCut + ": " + problem);
        if (Directory.Exists(operation)) Directory.Delete(operation, true);
        return step;
    }

    private static void Unlisted(Action<bool, string> check, string root)
    {
        var rules = new DirectoryInfo(Path.Combine(root, "rules"));
        rules.Create();
        File.WriteAllText(Path.Combine(rules.FullName, "unlisted.json"), "{}");
        using var identity = WindowsIdentity.GetCurrent();
        var denials = new[] { identity.User!, new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null) }
            .Select(sid => new FileSystemAccessRule(sid, FileSystemRights.ListDirectory, AccessControlType.Deny)).ToArray();
        var security = rules.GetAccessControl();
        foreach (var denial in denials) security.AddAccessRule(denial);
        rules.SetAccessControl(security);
        try
        {
            foreach (var deep in new[] { false, true })
            {
                string result;
                try { result = PolicyRootSecurity.Problem(root, deep) ?? "passed"; }
                catch (Exception error) { result = error.GetType().Name; }
                Console.WriteLine("Unlisted rules folder, " + (deep ? "deep" : "shallow") + ": " + result);
                check(result == nameof(UnauthorizedAccessException), "A rules folder the " + (deep ? "deep" : "shallow") + " check cannot list is reported, not passed");
            }
        }
        finally
        {
            security = rules.GetAccessControl();
            foreach (var denial in denials) security.RemoveAccessRuleSpecific(denial);
            rules.SetAccessControl(security);
        }
    }

    private static SafeFileHandle Pending(string folder)
    {
        var handle = NativeFiles.OpenEntry(folder, forDelete: true);
        var delete = 1u;
        if (!SetFileInformationByHandle(handle, 4, ref delete, 4)) { handle.Dispose(); throw new Win32Exception(); }
        if (Directory.GetDirectories(Path.GetDirectoryName(folder)!).Contains(folder, StringComparer.OrdinalIgnoreCase)) _pendingSeen++;
        return handle;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, ref uint value, uint size);
}
