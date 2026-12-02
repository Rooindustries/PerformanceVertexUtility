#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using RooIndustries.Optimizer;

static class TestStorageExitChecks
{
    public static void Run(Action<bool, string> check)
    {
        var fixture = Path.Combine(Path.GetTempPath(), "roo-industries-log-link-" + Guid.NewGuid().ToString("N"));
        var outside = fixture + "-outside";
        var policy = Path.Combine(fixture, "data", "process-rules");
        var rules = Path.Combine(policy, "rules");
        try
        {
            Directory.CreateDirectory(rules);
            Directory.CreateDirectory(outside);
            File.WriteAllText(Path.Combine(fixture, "roo-industries-fixture.marker"), "");
            File.WriteAllText(fixture + "-rule.json", "not a rule");
            Directory.CreateSymbolicLink(Path.Combine(policy, "logs"), outside);
            foreach (var linked in new[] { true, false })
            {
                var rule = Path.Combine(rules, "game.json");
                if (linked) File.CreateSymbolicLink(rule, fixture + "-rule.json");
                else File.WriteAllText(rule, "not a rule");
                var start = new ProcessStartInfo(Environment.ProcessPath!) { RedirectStandardOutput = true, UseShellExecute = false };
                start.ArgumentList.Add("--log-link-child");
                start.ArgumentList.Add(policy);
                start.Environment["ROO_INDUSTRIES_TEST_DATA_ROOT"] = Path.Combine(fixture, "data");
                using var child = Process.Start(start)!;
                var output = child.StandardOutput.ReadToEnd();
                child.WaitForExit();
                var stopped = child.ExitCode == 1 && !output.Contains("continued") && output.Contains("marked test fixture folder");
                var kind = linked ? "a linked rule file" : "a damaged rule file";
                check(stopped && !Directory.EnumerateFileSystemEntries(outside).Any(), "Reading rules with " + kind + " and a linked logs folder ends the process before it writes outside");
                File.Delete(rule);
            }
        }
        finally
        {
            if (Directory.Exists(Path.Combine(policy, "logs"))) Directory.Delete(Path.Combine(policy, "logs"));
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
}
#endif
