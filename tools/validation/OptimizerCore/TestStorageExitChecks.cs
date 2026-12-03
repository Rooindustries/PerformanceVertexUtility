#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using RooIndustries.Optimizer;

static class TestStorageExitChecks
{
    public static void Run(Action<bool, string> check)
    {
        var fixture = Path.Combine(Path.GetTempPath(), "roo-industries-log-link-" + Guid.NewGuid().ToString("N"));
        var outside = fixture + "-outside";
        try
        {
            Directory.CreateDirectory(Path.Combine(fixture, "data"));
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
                    var stopped = Stopped(fixture, policy);
                    var kind = linked ? "a linked rule file" : "a damaged rule file";
                    if (place == "other") kind += " beside the data folder";
                    var clean = !Directory.EnumerateFileSystemEntries(outside).Any();
                    var message = "Reading rules with " + kind + " and a linked logs folder";
                    message += " ends the process before it writes outside";
                    check(stopped && clean, message);
                    Directory.Delete(Path.Combine(policy, "logs"));
                    Directory.Delete(policy, true);
                }
            var elsewhere = Path.Combine(outside, "process-rules");
            Directory.CreateDirectory(Path.Combine(elsewhere, "rules"));
            File.WriteAllText(Path.Combine(elsewhere, "rules", "game.json"), "not a rule");
            var refused = Stopped(fixture, elsewhere);
            var untouched = Directory.EnumerateFileSystemEntries(outside, "*", SearchOption.AllDirectories).Count() == 3;
            check(refused && untouched, "Reading rules outside the test fixture ends the process before it writes there");
        }
        finally
        {
            foreach (var place in new[] { "data", "other" })
            {
                var logs = Path.Combine(fixture, place, "process-rules", "logs");
                if (Directory.Exists(logs)) Directory.Delete(logs);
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

    private static bool Stopped(string fixture, string policy)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath!);
        start.RedirectStandardOutput = true;
        start.ArgumentList.Add("--log-link-child");
        start.ArgumentList.Add(policy);
        start.Environment["ROO_INDUSTRIES_TEST_DATA_ROOT"] = Path.Combine(fixture, "data");
        using var child = Process.Start(start)!;
        var output = child.StandardOutput.ReadToEnd();
        child.WaitForExit();
        return child.ExitCode == 1 && !output.Contains("continued") && output.Contains("marked test fixture folder");
    }
}
#endif
