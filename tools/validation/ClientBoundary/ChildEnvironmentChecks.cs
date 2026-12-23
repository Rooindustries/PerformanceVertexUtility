using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

static class ChildEnvironmentChecks
{
    public static readonly string[] Scenarios = ["app-host", "app-script", "app-live-script", "app-live-script-failure", "app-script-constrained", "app-host-constrained"];

    static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
        Console.WriteLine("PASS " + message);
    }

    static string work = "";

    public static async Task Run(string scenario, string mode, string folder)
    {
        work = Path.GetFullPath(folder);
        switch (scenario)
        {
            case "app-host": await AppHost(mode, null); break;
            case "app-script": await Script(mode, "Invoke-ProcessCpuSets.ps1", "The app's script runner", async (backend, service) =>
            {
                var result = await service.ReadCpuSetsAsync(Environment.ProcessId);
                Check(result.Status == "success" && result.Errors.Count == 0, "The app accepted the script's JSON answer through OptimizerService.RunScriptAsync");
                var journal = Path.Combine(backend.RepoRoot!, "removal journal.json");
                await Arrives(backend, ["Scan", journal, Injection], () => service.ScanRemovedAppAsync(journal, Injection), "OptimizerService.RunScriptAsync");
                async Task<Exception?> Failure(CancellationToken cancel)
                {
                    try { await service.ReadCpuSetsAsync(Environment.ProcessId, cancel); return null; }
                    catch (Exception error) { return error; }
                }
                var started = StartedProcesses.Count();
                Check(await Failure(new CancellationToken(true)) is TimeoutException { Message: AppLog.TimedOut } && StartedProcesses.Count() == started, "A call cancelled before the start starts no process and reports the same timeout through OptimizerService.RunScriptAsync");
                Check(await Failure(default) is null && StartedProcesses.Count() > started, "The same call without the cancel starts a process through OptimizerService.RunScriptAsync");
                var away = backend.RepoRoot + ".away";
                Directory.Move(backend.RepoRoot!, away);
                try
                {
                    var missing = await Failure(default);
                    Check(mode == "release" ? missing is UnauthorizedAccessException : missing is Win32Exception, "Without its folder no script can start through OptimizerService.RunScriptAsync: " + missing?.GetType().Name);
                }
                finally { Directory.Move(away, backend.RepoRoot!); }
            }); break;
            case "app-live-script": await Script(mode, "Show-ChildEnvironment.ps1", "The app's live-data script runner", async (backend, service) =>
            {
                var result = await new LiveDataService(backend).RunBackendScriptResultAsync("Show-ChildEnvironment.ps1");
                Check(result.Error is null && result.Value?.Trim() == "child-environment-ok", "The app accepted the script's text answer through LiveDataService.RunScriptCoreAsync: " + result.Value + result.Error);
                await Arrives(backend, [Injection], async () => Check((await new LiveDataService(backend).GetLeftoverScanResultAsync(Injection)).Error is null, "The live-data runner finishes the leftover scan"), "LiveDataService.RunScriptCoreAsync");
                var started = new BackgroundPriority();
                ((AsyncLocal<BackgroundPriority?>)typeof(LiveDataService).GetField("Background", BindingFlags.Static | BindingFlags.NonPublic)!.GetValue(null)!).Value = started;
                var roots = (System.Collections.ICollection)typeof(BackgroundPriority).GetField("_roots", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(started)!;
                var cancelled = await new LiveDataService(backend).RunBackendScriptResultAsync("Show-ChildEnvironment.ps1", new CancellationToken(true));
                Check(cancelled.Error == AppLog.TimedOut && roots.Count == 0, "A call cancelled before the start starts no process and reports the same timeout through LiveDataService.RunScriptCoreAsync");
                var ran = await new LiveDataService(backend).RunBackendScriptResultAsync("Show-ChildEnvironment.ps1");
                Check(ran.Error is null && roots.Count == 1, "The same call without the cancel starts one process through LiveDataService.RunScriptCoreAsync");
            }); break;
            case "app-live-script-failure": await Script(mode, "Fail-WithIssue.ps1", "The app's live-data script runner on a failing script", async (backend, service) =>
            {
                var logged = new List<string>();
                AppLog.Observer = (source, detail) => { lock (logged) logged.Add(source + ": " + detail); };
                try
                {
                    var result = await new LiveDataService(backend).RunBackendScriptResultAsync("Fail-WithIssue.ps1");
                    lock (logged)
                        Check(result.Error is not null && logged.Contains("backend: Fail-WithIssue.ps1 reported: The fixture failed on purpose"),
                            "A script that fails with its own issue gets that cause into the app log: " + string.Join(" | ", logged));
                }
                finally { AppLog.Observer = null; }
            }); break;
            case "app-script-constrained": await Constrained(mode); break;
            case "app-host-constrained": await AppHost(mode, "FULL_LANGUAGE_REQUIRED: Windows locks down PowerShell on this PC (Constrained Language mode), so this action can't run. Nothing was changed."); break;
            default: throw new ArgumentException("Unknown child-environment scenario " + scenario);
        }
    }

    const string Apostrophes = "O\u2019Neil caf\u00e9";
    static readonly string Marker = Path.Combine(RooIndustries.Optimizer.RuntimeEnvironment.ChildEnvironment()["USERPROFILE"], "roo-industries-injected-" + Guid.NewGuid().ToString("N"));
    static readonly string Injection = "x\u2019; New-Item -ItemType File -Path $HOME -Name " + Path.GetFileName(Marker) + "; \u2019";
    const string Echo = "[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'values.txt'),(@({0}) -join [char]10),[Text.UTF8Encoding]::new($false))\n";

    static async Task Arrives(BackendLocator backend, string[] expected, Func<Task> call, string runner)
    {
        var values = Path.Combine(backend.ScriptsDirectory!, "values.txt");
        try
        {
            await call();
            Check(!File.Exists(Marker), "A value with a typographic apostrophe runs no command through " + runner);
            Check(File.ReadAllText(values) == string.Join('\n', expected), "Every value reaches the script byte for byte through " + runner + ", from a backend under " + Apostrophes);
        }
        finally { File.Delete(Marker); File.Delete(values); }
    }

    static string Temporary(string label) => Path.Combine(work, "roo-industries-child-env-" + label + "-" + Guid.NewGuid().ToString("N"));

    static List<string> Verify(ChildEnv env, ChildObservation seen, string image, IEnumerable<KeyValuePair<string, string?>>? product = null, params string[] tolerated)
    {
        var failures = env.Verify(seen, product ?? [], tolerated);
        if (ChildEnv.ImageFailure(seen, image) is { } wrong) failures.Add(wrong);
        if (seen.ProcessId == Environment.ProcessId) failures.Add("the report came from the test process itself");
        return failures;
    }

    static async Task Script(string mode, string name, string label, Func<BackendLocator, OptimizerService, Task> call)
    {
        var top = Temporary("script");
        var root = Path.Combine(top, Apostrophes);
        var scripts = Path.Combine(root, "backend", "scripts");
        Directory.CreateDirectory(Path.Combine(root, "backend", "samples"));
        Directory.CreateDirectory(scripts);
        try
        {
            var dump = "env-" + Path.GetFileNameWithoutExtension(name) + ".txt";
            var answer = name switch
            {
                "Invoke-ProcessCpuSets.ps1" => "param([string]$Action,[int]$TargetProcessId)\n{0}'{\"status\":\"success\",\"changed\":false,\"restoreAvailable\":false,\"data\":null,\"errors\":[]}'\n",
                "Show-ChildEnvironment.ps1" => "{0}'child-environment-ok'\n",
                "Fail-WithIssue.ps1" => "{0}'{\"errors\":[{\"code\":\"FIXTURE_FAILED\",\"message\":\"The fixture failed on purpose\"}]}'\nexit 1\n",
                _ => throw new ArgumentException("Unknown child-environment script " + name),
            };
            File.WriteAllText(Path.Combine(scripts, name), answer.Replace("{0}", ChildEnv.DumpScript("(Join-Path $PSScriptRoot '" + dump + "')")));
            File.WriteAllText(Path.Combine(scripts, "Invoke-RemovalLeftovers.ps1"), "param([string]$Action,[string]$QueueJournalPath,[string]$AppId)\n" + Echo.Replace("{0}", "$Action,$QueueJournalPath,$AppId") + "'{\"status\":\"success\",\"changed\":false,\"data\":null,\"errors\":[]}'\n");
            File.WriteAllText(Path.Combine(scripts, "Preview-LeftoverScan.ps1"), "param([string]$AppId)\n" + Echo.Replace("{0}", "$AppId") + "'{}'\n");
            var overrides = new Dictionary<string, string> { ["ROO_INDUSTRIES_BACKEND_ROOT"] = root };
            await ChildEnv.RunAsync(Check, mode, overrides, async env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                var backend = new BackendLocator();
                Check(backend.RepoRoot == root, "The app locates the fixture backend root");
                await call(backend, new OptimizerService(backend, Path.Combine(root, "operations")));
                var seen = ChildEnv.ReadDump(Path.Combine(scripts, dump), started, "the script's own report");
                ChildEnv.Report(Check, label + " child", env, seen, Verify(env, seen, ChildEnv.PowerShell, null, ChildEnv.PowerShellAdds));
            });
        }
        finally { Directory.Delete(top, true); }
        Check(!Directory.Exists(top), "The scenario leaves no files behind");
    }

    static async Task Constrained(string mode)
    {
        var root = Temporary("constrained");
        var scripts = Path.Combine(root, "backend", "scripts");
        var ran = Path.Combine(root, "ran.txt");
        Directory.CreateDirectory(Path.Combine(root, "backend", "samples"));
        Directory.CreateDirectory(scripts);
        try
        {
            File.WriteAllText(Path.Combine(scripts, "Invoke-ProcessCpuSets.ps1"), "param([string]$Action,[int]$TargetProcessId)\nSet-Content -LiteralPath " + RooIndustriesPowerShellText.Literal(ran) + " -Value ran\n'{\"status\":\"success\",\"errors\":[]}'\n");
            var overrides = new Dictionary<string, string> { ["ROO_INDUSTRIES_BACKEND_ROOT"] = root, ["ROO_INDUSTRIES_TEST_LANGUAGE_MODE"] = "ConstrainedLanguage" };
            await ChildEnv.RunAsync(Check, mode, overrides, async env =>
            {
                var failed = new List<string>();
                void Each(bool condition, string message)
                {
                    Console.WriteLine((condition ? "PASS " : "FAIL ") + message);
                    if (!condition) failed.Add(message);
                }
                string? shown = null;
                var operations = Path.Combine(root, "operations");
                var service = new OptimizerService(new BackendLocator(), operations);
                try { await service.ReadCpuSetsAsync(Environment.ProcessId); }
                catch (InvalidOperationException error) { shown = error.Message; }
                Each(shown == AppLog.FullLanguageRequired && !File.Exists(ran), "With its PowerShell locked down, OptimizerService.RunScriptAsync shows the readable refusal and the script never runs: " + shown);
                var pointer = Path.Combine(operations, "cpu-active.txt");
                Directory.CreateDirectory(operations);
                File.WriteAllText(pointer, "earlier journal");
                shown = null;
                try { await service.ApplyCpuSetsAsync(new CpuSetReview(new CpuSetPlan(), Path.Combine(root, "preview.json"), "", Path.Combine(operations, "cpu-next", "journal.json"))); }
                catch (Exception error) { shown = error.Message; }
                Each(shown == AppLog.FullLanguageRequired && File.ReadAllText(pointer) == "earlier journal" && !Directory.Exists(Path.Combine(operations, "cpu-next")), "With its PowerShell locked down, OptimizerService.ApplyCpuSetsAsync refuses before it saves a recovery pointer: " + shown);
                async Task<string?> Refused(Func<Task> call)
                {
                    try { await call(); return null; }
                    catch (Exception error) { return error.Message; }
                }
                shown = await Refused(() => service.RecoverWindowsTweaksAsync("", true));
                Each(shown == AppLog.FullLanguageUnfinished, "With its PowerShell locked down, OptimizerService.RecoverWindowsTweaksAsync says that the interrupted change may not be finished: " + shown);
                var point = new WindowsRestorePointReview(null!, Path.Combine(root, "point.json"), "", Path.Combine(root, "point-journal.json"));
                shown = await Refused(() => service.CreateRestorePointAsync(point));
                Each(shown == AppLog.FullLanguageRequired, "With its PowerShell locked down, OptimizerService.CreateRestorePointAsync refuses a new restore point: " + shown);
                File.WriteAllText(point.JournalPath, "{}");
                shown = await Refused(() => service.CreateRestorePointAsync(point));
                Each(shown == AppLog.MissingFiles, "A restore point already requested is still checked by the helper, which this fixture leaves out: " + shown);
                if (failed.Count > 0) throw new InvalidOperationException(string.Join("; ", failed));
            });
        }
        finally { Directory.Delete(root, true); }
        Check(!Directory.Exists(root), "The scenario leaves no files behind");
    }

    static async Task AppHost(string mode, string? refusal)
    {
        var root = Temporary("app-host");
        var hostDirectory = Path.Combine(root, "backend", "bin", "optimizer");
        Directory.CreateDirectory(Path.Combine(root, "backend", "samples"));
        Directory.CreateDirectory(hostDirectory);
        try
        {
            foreach (var file in Directory.GetFiles(AppContext.BaseDirectory, "*.dll").Where(file => Path.GetFileName(file) != "ClientBoundary.dll")) File.Copy(file, Path.Combine(hostDirectory, Path.GetFileName(file)));
            File.Copy(Path.Combine(AppContext.BaseDirectory, "ClientBoundary.dll"), Path.Combine(hostDirectory, "Optimizer.Host.dll"));
            File.Copy(Path.Combine(AppContext.BaseDirectory, "ClientBoundary.runtimeconfig.json"), Path.Combine(hostDirectory, "Optimizer.Host.runtimeconfig.json"));
            if (refusal is not null) File.WriteAllText(Path.Combine(hostDirectory, "refusal.txt"), refusal);
            var muxer = ChildEnv.DotNetMuxer();
            var overrides = new Dictionary<string, string> { ["ROO_INDUSTRIES_BACKEND_ROOT"] = root, ["ROO_INDUSTRIES_DOTNET_EXE"] = muxer };
            await ChildEnv.RunAsync(Check, mode, overrides, async env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                var backend = new BackendLocator();
                Check(backend.RepoRoot == root, "The app locates the fixture backend root");
                if (refusal is not null)
                {
                    string? shown = null;
                    try { await new OptimizerService(backend, Path.Combine(root, "operations")).ReadRulesAsync(); }
                    catch (InvalidOperationException error) { shown = error.Message; }
                    Check(shown == AppLog.FullLanguageRequired, "When the Host refuses in Constrained Language, OptimizerService.RunHostAsync shows the readable refusal: " + shown);
                    return;
                }
                var rules = await new OptimizerService(backend, Path.Combine(root, "operations")).ReadRulesAsync();
                Check(rules.Length == 0, "The app accepted the Host fixture's JSON answer through OptimizerService.RunHostAsync");
                var seen = ChildEnv.ReadDump(Path.Combine(hostDirectory, "host-env.txt"), started, "the Host fixture's own report");
                var failures = Verify(env, seen, muxer, [new("ROO_INDUSTRIES_UI_EXE", Environment.ProcessPath)]);
                if (seen.Meta.GetValueOrDefault("ARGS") != "rules-list|-") failures.Add("the Host was started with arguments '" + seen.Meta.GetValueOrDefault("ARGS") + "'");
                if (!string.Equals(seen.Meta.GetValueOrDefault("ENTRY"), Path.Combine(hostDirectory, "Optimizer.Host.dll"), StringComparison.OrdinalIgnoreCase)) failures.Add("the Host assembly started is '" + seen.Meta.GetValueOrDefault("ENTRY") + "'");
                ChildEnv.Report(Check, "App to Host child", env, seen, failures);
            });
        }
        finally { Directory.Delete(root, true); }
        Check(!Directory.Exists(root), "The scenario leaves no files behind");
    }
}

static class StartedProcesses
{
    static readonly IntPtr Job = Join();

    static IntPtr Join()
    {
        var job = CreateJobObject(IntPtr.Zero, null);
        using var current = Process.GetCurrentProcess();
        if (job == IntPtr.Zero || !AssignProcessToJobObject(job, current.Handle)) throw new Win32Exception();
        return job;
    }

    public static int Count()
    {
        var accounting = new int[12];
        if (!QueryInformationJobObject(Job, 1, accounting, accounting.Length * sizeof(int), IntPtr.Zero)) throw new Win32Exception();
        return accounting[9];
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr security, string? name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int kind, [Out] int[] info, int size, IntPtr returned);
}

static class HostFixture
{
    public static async Task Run(string[] args)
    {
        using var input = new MemoryStream();
        await Console.OpenStandardInput().CopyToAsync(input);
        var report = new List<string>
        {
            "#IMAGE=" + Environment.ProcessPath, "#PID=" + Environment.ProcessId, "#ARGS=" + string.Join("|", args),
            "#ENTRY=" + System.Reflection.Assembly.GetEntryAssembly()!.Location, "#REQUEST=" + Encoding.UTF8.GetString(input.ToArray()).Replace("\r", "").Replace("\n", " "),
        };
        foreach (System.Collections.DictionaryEntry entry in Environment.GetEnvironmentVariables()) report.Add(entry.Key + "=" + entry.Value);
        File.WriteAllLines(Path.Combine(AppContext.BaseDirectory, "host-env.txt"), report, new UTF8Encoding(false));
        var refusal = Path.Combine(AppContext.BaseDirectory, "refusal.txt");
        if (File.Exists(refusal))
        {
            Console.Out.WriteLine(JsonSerializer.Serialize(new { schemaVersion = 1, status = "failed", error = new { type = "RuntimeException", message = File.ReadAllText(refusal) } }));
            Environment.ExitCode = 1;
            return;
        }
        Console.Out.WriteLine("{\"schemaVersion\":1,\"status\":\"completed\",\"data\":[]}");
    }
}
