using System.Text.Json;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

internal static class RecoverySlotChecks
{
    public static async Task Run(string action, string output, string repo, string recoveryDirectory)
    {
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", repo);
        var service = new LiveDataService(new BackendLocator(), recoveryDirectory);
        LiveDataResult<string>? result = null;
        if (action == "apply") result = await service.ApplyProcessProfileResultAsync();
        else if (action == "restore")
        {
            var recovery = service.ProcessProfileRecovery ?? throw new InvalidOperationException("No verified recovery is available.");
            result = await service.RestoreProcessProfileResultAsync(recovery);
        }
        else if (action != "inspect") throw new ArgumentException("Unknown recovery action.");
        var current = service.ProcessProfileRecovery;
        File.WriteAllText(output, JsonSerializer.Serialize(new { result, recovery = current, pending = service.ProcessProfileRestorePending }));
    }

    public static async Task Cut(string output, string repo, string recoveryDirectory, string pidsFile)
    {
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", repo);
        var watched = File.ReadAllLines(pidsFile).Where(line => line.Length > 0).Select(line => System.Diagnostics.Process.GetProcessById(int.Parse(line))).ToArray();
        var original = watched.Select(process => process.PriorityClass).ToArray();
        var clock = System.Diagnostics.Stopwatch.StartNew();
        double? cutAtMs = null;
        using var cut = new CancellationTokenSource();
        var watcher = Task.Run(async () =>
        {
            while (!cut.IsCancellationRequested)
            {
                for (var i = 0; i < watched.Length; i++)
                {
                    watched[i].Refresh();
                    if (watched[i].PriorityClass == original[i]) continue;
                    cutAtMs = clock.Elapsed.TotalMilliseconds;
                    cut.Cancel();
                    return;
                }
                await Task.Delay(2);
            }
        });
        var service = new LiveDataService(new BackendLocator(), recoveryDirectory);
        var result = await service.ApplyProcessProfileResultAsync(cut.Token);
        var elapsedMs = clock.Elapsed.TotalMilliseconds;
        cut.Cancel();
        await watcher;
        var changedAtReturn = watched.Where((process, i) => { process.Refresh(); return process.PriorityClass != original[i]; }).Select(process => process.Id).ToArray();
        File.WriteAllText(output, JsonSerializer.Serialize(new { result, recovery = service.ProcessProfileRecovery, pending = service.ProcessProfileRestorePending, cutAtMs, elapsedMs, changedAtReturn }));
    }

    public static void Settings(string output)
    {
#if ROO_INDUSTRIES_TEST_HOOKS
        var fixture = Directory.CreateTempSubdirectory("roo-industries-settings-").FullName;
        try
        {
            var path = SettingsFixture(fixture, "{}");
            var attributes = File.GetAttributes(path);
            var evidence = new List<object>();
            foreach (var broken in new[] { "", "{\"themeId\":\"partial" })
            {
                File.SetAttributes(path, attributes & ~FileAttributes.ReadOnly);
                File.WriteAllText(path, broken);
                var before = Directory.GetFiles(Path.GetDirectoryName(path)!, "settings.json.corrupt-*").ToHashSet();
                var store = TestStores.Settings();
                var archived = Directory.GetFiles(Path.GetDirectoryName(path)!, "settings.json.corrupt-*").Except(before).Single();
                if (File.ReadAllText(archived) != broken || File.Exists(path)) throw new InvalidOperationException("Corrupt settings bytes were not preserved before recovery.");
                var requested = new Dictionary<string, string> { ["themeId"] = "roo-industries-blue", ["simpleMode"] = "1", ["reducedEffects"] = "1" };
                foreach (var pair in requested) if (store.Set(pair.Key, pair.Value) is { } error) throw new InvalidOperationException(error);
                var reloaded = TestStores.Settings();
                if (requested.Any(pair => reloaded.Get(pair.Key) != pair.Value)) throw new InvalidOperationException("Recovered settings did not persist.");
                evidence.Add(new { broken, archived, requested, reloaded = requested.ToDictionary(pair => pair.Key, pair => reloaded.Get(pair.Key)) });
            }
            using (var held = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                var store = TestStores.Settings();
                if (store.Set("unknown", "refuse") is null) throw new InvalidOperationException("Locked settings were treated as corrupt.");
            }
            File.WriteAllText(output, JsonSerializer.Serialize(new { status = "passed", cases = evidence, lockedFileRefused = true }));
        }
        finally { RemoveSettingsFixture(fixture); }
#else
        throw new InvalidOperationException(SettingsHooks);
#endif
    }

    internal const string SettingsHooks = "Build these checks with -p:RooIndustriesTestHooks=true so settings stay in their own test data folder.";

    internal static string SettingsFixture(string fixture, string settings)
    {
        File.WriteAllText(Path.Combine(fixture, "roo-industries-fixture.marker"), "");
        var data = Directory.CreateDirectory(Path.Combine(fixture, "data")).FullName;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT", data);
        var path = Path.Combine(data, "settings.json");
        File.WriteAllText(path, settings);
        return path;
    }

    internal static void RemoveSettingsFixture(string fixture)
    {
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT", null);
        foreach (var file in Directory.EnumerateFiles(fixture, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
        Directory.Delete(fixture, true);
    }
}
