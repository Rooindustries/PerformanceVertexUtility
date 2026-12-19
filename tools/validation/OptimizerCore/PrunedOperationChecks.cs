using System.ComponentModel;
using System.Diagnostics;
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
        Exception? runFailure = null;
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
            var cleared = Settling(root, clear: true);
            Console.WriteLine("Write-protected entry marked for deletion, then kept: " + cleared.Result);
            check(cleared.Result == "S-1-5-32-545 can change journal.json", "An entry marked for deletion during the check and then kept is still checked and reported");
            var stuck = Settling(root, clear: false);
            Console.WriteLine("Entry still marked for deletion after " + stuck.Seconds + " s: " + stuck.Result);
            check(stuck.Result == nameof(UnauthorizedAccessException) && stuck.Seconds >= 2, "An entry still marked for deletion when the check ends is reported, not passed");
            var vanished = Vanished(root);
            Console.WriteLine("Entry removed between the recheck and its read: " + vanished);
            check(vanished == "passed", "An entry removed between the recheck and its read is skipped as gone, not reported as a link");
            var junction = Junction(parent, root);
            Console.WriteLine("Junction inside the saved rules folder: " + junction);
            check(junction == "linked is a link", "A junction inside the saved rules folder is still refused as a link");
        }
        catch (Exception error)
        {
            runFailure = error;
            throw;
        }
        finally
        {
            var cleanupFailures = new List<Exception>();
            try { if (Directory.Exists(parent)) Directory.Delete(parent, true); }
            catch (Exception error) { cleanupFailures.Add(error); }
            try
            {
                using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
                markers?.DeleteValue(PolicyRootSecurity.MarkerName(root), false);
                markers?.DeleteValue(PolicyRootSecurity.MarkerName(root) + PolicyRootSecurity.ProtectedAtSuffix, false);
            }
            catch (Exception error) { cleanupFailures.Add(error); }
            if (cleanupFailures.Count != 0) throw new AggregateException("The pruned operation checks" + (runFailure is null ? " cleanup was not complete." : " failed and their cleanup was not complete."), runFailure is null ? cleanupFailures : cleanupFailures.Prepend(runFailure));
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
        var deferred = new List<(string Path, Exception Error)>();
        var step = 0;
        void Prune()
        {
            if (step == fileCut) File.Delete(journal);
            if (step == folderCut && held) holder = Pending(operation);
            else if (step == folderCut) Directory.Delete(operation);
            step++;
        }
        IEnumerable<FileSystemInfo> Hooked()
        {
            foreach (var entry in PolicyRootSecurity.Entries(new DirectoryInfo(root), ProtectedFolder.Rules, deep: true, deferred))
            {
                Prune();
                yield return entry;
                Prune();
            }
            holder?.Dispose();
        }
        string? problem;
        try { problem = PolicyRootSecurity.Check(Hooked(), deferred); }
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
        Exception? unlistedFailure = null;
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
        catch (Exception error)
        {
            unlistedFailure = error;
            throw;
        }
        finally
        {
            try
            {
                security = rules.GetAccessControl();
                foreach (var denial in denials) security.RemoveAccessRuleSpecific(denial);
                rules.SetAccessControl(security);
            }
            catch (Exception error) when (unlistedFailure is not null)
            {
                throw new AggregateException("The pruned operation checks failed and their cleanup was not complete.", unlistedFailure, error);
            }
        }
    }

    private static (string Result, double Seconds) Settling(string root, bool clear)
    {
        var operation = Path.Combine(root, "operations", Guid.NewGuid().ToString("N"));
        var journal = Path.Combine(operation, "journal.json");
        Directory.CreateDirectory(operation);
        File.WriteAllText(journal, "{}");
        var security = new FileInfo(journal).GetAccessControl();
        security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), FileSystemRights.Write, AccessControlType.Allow));
        new FileInfo(journal).SetAccessControl(security);
        var deferred = new List<(string Path, Exception Error)>();
        SafeFileHandle? holder = null;
        IEnumerable<FileSystemInfo> Hooked()
        {
            holder = Pending(journal);
            foreach (var entry in PolicyRootSecurity.Entries(new DirectoryInfo(root), ProtectedFolder.Rules, deep: true, deferred)) yield return entry;
            if (clear) Disposition(holder, 0);
        }
        var clock = Stopwatch.StartNew();
        string result;
        try { result = PolicyRootSecurity.Check(Hooked(), deferred) ?? "passed"; }
        catch (Exception error) { result = error.GetType().Name; }
        finally { holder?.Dispose(); }
        var seconds = Math.Round(clock.Elapsed.TotalSeconds, 2);
        if (Directory.Exists(operation)) Directory.Delete(operation, true);
        return (result, seconds);
    }

    private static string Vanished(string root)
    {
        var path = Path.Combine(root, "operations", Guid.NewGuid().ToString("N") + ".json");
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, "{}");
        var entry = new FileInfo(path);
        File.Delete(path);
        var deferred = new List<(string Path, Exception Error)>();
        return (PolicyRootSecurity.EntryProblem(entry, deferred) ?? "passed") + (deferred.Count > 0 ? " and deferred" : "");
    }

    private static string Junction(string parent, string root)
    {
        var target = Directory.CreateDirectory(Path.Combine(parent, "junction-target")).FullName;
        var link = Path.Combine(root, "linked");
        var start = new ProcessStartInfo("cmd.exe", "/c mklink /J \"" + link + "\" \"" + target + "\"") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
        using (var mklink = RooIndustriesJobChild.Start(start))
        {
            mklink.Finish(RooIndustriesJobChild.ChildDeadline, "mklink");

            if (mklink.ExitCode != 0) throw new InvalidOperationException("mklink /J failed: " + mklink.Output + mklink.Error);
        }
        try { return PolicyRootSecurity.Problem(root) ?? "passed"; }
        catch (Exception error) { return error.GetType().Name; }
        finally { if (Directory.Exists(link)) Directory.Delete(link); }
    }

    private static SafeFileHandle Pending(string path)
    {
        var handle = NativeFiles.OpenEntry(path, forDelete: true);
        Disposition(handle, 1);
        if (Directory.GetFileSystemEntries(Path.GetDirectoryName(path)!).Contains(path, StringComparer.OrdinalIgnoreCase)) _pendingSeen++;
        return handle;
    }

    private static void Disposition(SafeFileHandle handle, uint delete)
    {
        if (!SetFileInformationByHandle(handle, 4, ref delete, 4)) { handle.Dispose(); throw new Win32Exception(); }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, ref uint value, uint size);
}
