using System.Diagnostics;
using RooIndustries.OptimizationSuite.Services;

static class ExitOrderChecks
{
    public static async Task Run()
    {
        var path = Path.Combine(RooIndustries.Optimizer.BrandCompatibility.LocalDataRoot, "settings.json");
        var existed = File.Exists(path);
        var original = existed ? File.ReadAllBytes(path) : null;
        var failures = new List<string>();
        var runs = 0;
        try
        {
            if (!existed) File.WriteAllText(path, "{}");
            var store = new SettingsStore();
            foreach (var order in Orders(["theme", "effects", "exit", "release"]).Concat(Orders(["theme", "effects", "exit"])))
            {
                runs++;
                var name = string.Join(" > ", order) + (order.Contains("release") ? "" : " > held past the limit");
                var before = new List<(string Key, string Value)>();
                var held = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                Task<string?>? exit = null;
                var clock = new Stopwatch();
                foreach (var step in order)
                {
                    if (step == "exit")
                    {
                        clock.Start();
                        exit = store.SettleAsync().ContinueWith(settled => { clock.Stop(); return settled.Result; });
                    }
                    else if (step == "release") held.Dispose();
                    else
                    {
                        var key = step == "theme" ? "themeId" : "reducedEffects";
                        var value = step + "-" + runs;
                        _ = store.SetAsync(key, value);
                        if (exit is null) before.Add((key, value));
                    }
                    await Task.Delay(100);
                }
                var failed = await exit!;
                held.Dispose();
                var saved = File.ReadAllText(path);
                var lost = before.Where(change => !saved.Contains(change.Value, StringComparison.Ordinal)).ToArray();
                if (clock.Elapsed > TimeSpan.FromMilliseconds(2600)) failures.Add(name + ": the exit waited " + clock.ElapsedMilliseconds + " ms");
                if (lost.Length > 0 && failed is null) failures.Add(name + ": " + lost.Length + " setting(s) were lost without a message");
                if (order.Contains("release") && failed is not null) failures.Add(name + ": a hold released within the limit still failed: " + failed);
                if (!order.Contains("release") && before.Count > 0 && failed?.Contains("Another program kept " + path + " open", StringComparison.Ordinal) != true)
                    failures.Add(name + ": a hold past the limit did not report the real error");
                if (await store.SettleAsync() is { } again) failures.Add(name + ": a second settle reported the failure again: " + again);
                if (await store.SetAsync("exitOrderProbe", name) is { } next) failures.Add(name + ": the next save still failed: " + next);
            }
        }
        finally
        {
            if (existed) File.WriteAllBytes(path, original!);
            else File.Delete(path);
        }
        foreach (var failure in failures) Console.WriteLine("ORDER " + failure);
        var verdict = failures.Count == 0 ? "PASS " : "FAIL ";
        Console.WriteLine(verdict + $"Every order of two settings changes, an exit and a release settles within one limit and reports each loss ({runs} orders)");
        if (failures.Count > 0) Environment.ExitCode = 1;
    }

    private static IEnumerable<string[]> Orders(string[] steps) =>
        steps.Length <= 1 ? [steps] : steps.SelectMany((step, index) => Orders(steps.Where((_, other) => other != index).ToArray()).Select(rest => new[] { step }.Concat(rest).ToArray()));
}
