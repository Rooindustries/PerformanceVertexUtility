#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Runtime.InteropServices;
using RooIndustries.Optimizer;

static class TestStorageExitChecks
{
    public static void Run(Action<bool, string> check)
    {
        var fixture = Path.Combine(Path.GetTempPath(), "roo-industries-log-link-" + Guid.NewGuid().ToString("N"));
        var outside = fixture + "-outside";
        var data = Path.Combine(fixture, "data");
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
            }
            finally
            {
                if (Directory.Exists(marked)) Directory.Delete(marked, true);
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
            foreach (var folder in new[] { fixture, outside })
                if (Directory.Exists(folder)) Directory.Delete(folder, true);
        }
    }

    public static void Child(string policy)
    {
        try { Console.WriteLine("continued " + new ProcessPolicyStore(policy).ReadRules().Length); }
        catch (Exception error) { Console.WriteLine("continued after " + error.GetType().Name); }
    }

    private static string Damaged(string policy)
    {
        Directory.CreateDirectory(Path.Combine(policy, "rules"));
        File.WriteAllText(Path.Combine(policy, "rules", "game.json"), "not a rule");
        return policy;
    }

    private static bool Stopped(string data, string policy)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath!);
        start.RedirectStandardOutput = true;
        start.ArgumentList.Add("--log-link-child");
        start.ArgumentList.Add(policy);
        start.Environment["ROO_INDUSTRIES_TEST_DATA_ROOT"] = data;
        using var child = Process.Start(start)!;
        var output = child.StandardOutput.ReadToEnd();
        child.WaitForExit();
        return child.ExitCode == 1 && !output.Contains("continued") && output.Contains("marked test fixture folder");
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateHardLink(string link, string target, IntPtr security);
}
#endif
