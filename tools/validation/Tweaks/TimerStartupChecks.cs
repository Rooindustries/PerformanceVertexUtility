using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class TimerStartupChecks
{
    private const string TaskName = "RooIndustriesTweakProbe_ec3d917cb672498785218eb3d0aa790f";
    private sealed record Probe(int ProcessId, long CreationTime);
    private sealed record Resident(int ProcessId, int ParentProcessId, string Name, string CommandLine);

    public static void Worker(string launchPath)
    {
        var launch = OperationFiles.Read<TimerLaunch>(launchPath);
        var mode = Path.Combine(launch.Root, "startup-worker-fixture.txt");
        using var process = Process.GetCurrentProcess();
        OperationFiles.Write(Path.Combine(launch.Root, "startup-worker-probe.json"), new Probe(process.Id, process.StartTime.ToUniversalTime().ToFileTimeUtc()));
        if (File.Exists(mode))
        {
            if (File.ReadAllText(mode) == "timeout") Thread.Sleep(Timeout.Infinite);
            return;
        }
        TimerControl.RunWorker(launchPath);
    }

    public static void InterruptedRefresh(string control, string step)
    {
        typeof(TimerStartupControl).GetProperty("PublishingForTest", BindingFlags.NonPublic | BindingFlags.Static)!.SetValue(null, (Action<string>)(name =>
        {
            if (name != step) return;
            Console.Out.WriteLine("at " + name); Console.Out.Flush();
            Thread.Sleep(Timeout.Infinite);
        }));
        TimerStartupControl.Refresh(new ControlAddress("timer-startup", "fixture:" + control, "enabled"));
    }

    private static string TaskScript()
    {
        dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!; scheduler.Connect();
        try
        {
            string arguments = scheduler.GetFolder(@"\").GetTask(TaskName).Definition.Actions.Item(1).Arguments;
            return arguments[(arguments.IndexOf("-File \"", StringComparison.Ordinal) + 7)..^1];
        }
        finally { Marshal.FinalReleaseComObject(scheduler); }
    }

    public static void Native(Action<bool, string> check, string? evidence = null)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-file-controls-" + Guid.NewGuid().ToString("N"));
        var control = Path.Combine(root, "O\u2019Neil caf\u00e9", "timer");
        evidence ??= Path.Combine(Path.GetTempPath(), "roo-industries-timer-startup-proof-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(evidence);
        Console.WriteLine("Startup evidence: " + evidence);
        var target = "fixture:" + control;
        var startup = new ControlAddress("timer-startup", target, "enabled"); var timer = new ControlAddress("timer", target, "half-millisecond");
        var store = new WindowsControlStore(); var before = store.Read(startup);
        if (before.Value.GetBoolean() || before.LostLease) throw new InvalidDataException("The temporary startup fixture must be absent.");
        var plan = new ControlPlan([before], [new(before, ControlValues.From(true))], []);
        dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!; scheduler.Connect();
        object? registered = null;
        void StopProbe()
        {
            var path = Path.Combine(control, "startup-worker-probe.json");
            if (!File.Exists(path)) return;
            var probe = OperationFiles.Read<Probe>(path);
            try
            {
                using var process = Process.GetProcessById(probe.ProcessId);
                _ = process.SafeHandle;
                if (!process.HasExited && process.StartTime.ToUniversalTime().ToFileTimeUtc() == probe.CreationTime)
                { process.Kill(); process.WaitForExit(5000); }
            }
            catch (ArgumentException) { }
        }
        bool Finished(dynamic task, int seconds, bool requireScriptExit = true)
        {
            var deadline = Stopwatch.StartNew();
            while (deadline.Elapsed < TimeSpan.FromSeconds(seconds))
            {
                object instances = task.GetInstances(0);
                try { if ((int)((dynamic)instances).Count == 0 && (!requireScriptExit || File.Exists(Path.Combine(control, "startup-exit.txt")))) return true; }
                finally { Marshal.FinalReleaseComObject(instances); }
                Thread.Sleep(100);
            }
            return false;
        }
        void Run(dynamic task)
        {
            foreach (var name in new[] { "startup-exit.txt", "startup-launcher.log" }) File.Delete(Path.Combine(control, name));
            if (!store.Read(timer).Value.GetBoolean()) File.Delete(Path.Combine(control, "startup-worker-probe.json"));
            object instance = task.Run(null);
            Marshal.FinalReleaseComObject(instance);
        }
        try
        {
            ControlExecution.Apply(plan, store, _ => { });
            TraceStartupScript(control);
            check(store.Read(startup).Value.GetBoolean(), "The native startup adapter creates and verifies its owned task");
            registered = scheduler.GetFolder(@"\").GetTask(TaskName);
            dynamic task = registered;
            dynamic definition = task.Definition;
            check((int)definition.Principal.RunLevel == 0 && (int)definition.Principal.LogonType == 3 && (int)definition.Triggers.Item(1).Type == 9, "Startup uses the current interactive user at sign-in without a highest-privilege principal");
            Run(task);
            var deadline = Stopwatch.StartNew();
            while (!store.Read(timer).Value.GetBoolean() && deadline.Elapsed < TimeSpan.FromSeconds(20)) Thread.Sleep(100);
            var active = store.Read(timer).Value.GetBoolean();
            var diagnostics = StartupDiagnostics(registered, control);
            File.WriteAllText(Path.Combine(evidence, "startup.json"), diagnostics);
            check(active, "Running the registered startup task acquires the real timer request" + (active ? "" : ": " + diagnostics));
            var acquired = OperationFiles.Read<TimerWorkerState>(Path.Combine(control, "session.json"));
            var finished = Finished(task, 10);
            var residents = Residents(control);
            var scriptExit = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim();
            OperationFiles.Write(Path.Combine(evidence, "acquired.json"), new { acquired, finished, lastTaskResult = (int)task.LastTaskResult, scriptExit, residents });
            bool exited = finished && (int)task.LastTaskResult == 0 && scriptExit == "0";
            check(exited, "The sign-in task and PowerShell script exit successfully while the timer remains acquired" + (exited ? "" : ": " + StartupDiagnostics(registered, control)));
            check(acquired.Acquired && !acquired.Released && acquired.Error is null && acquired.AcquireStatus >= 0 && acquired.ReturnedInterval <= 5000 &&
                residents is [{ ProcessId: var pid }] && pid == acquired.ProcessId && store.Read(timer).Value.GetBoolean(),
                "Only the timer host remains for this task: no PowerShell, console host or launcher");
            Run(task);
            check(Finished(task, 20) && (int)task.LastTaskResult == 0 && DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim() == "0" && OperationFiles.Read<TimerWorkerState>(Path.Combine(control, "session.json")).Launch.SessionId == acquired.Launch.SessionId,
                "A repeated sign-in task preserves the already acquired session without another resident helper");
            check(Residents(control) is [{ ProcessId: var repeated }] && repeated == acquired.ProcessId, "A repeated task leaves exactly the original timer host");
            store.Write(store.Read(timer), ControlValues.From(false));
            check(!store.Read(timer).Value.GetBoolean() && Residents(control).Length == 0, "Stopping the detached startup worker releases the timer and leaves no resident process");
            foreach (var mode in new[] { "timeout", "exit" })
            {
                File.WriteAllText(Path.Combine(control, "startup-worker-fixture.txt"), mode);
                var watch = Stopwatch.StartNew();
                Run(task);
                var completed = Finished(task, 25);
                var processes = Residents(control);
                var probePath = Path.Combine(control, "startup-worker-probe.json");
                var probe = File.Exists(probePath) ? OperationFiles.Read<Probe>(probePath) : null;
                scriptExit = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim();
                OperationFiles.Write(Path.Combine(evidence, mode + ".json"), new { completed, elapsedMs = watch.ElapsedMilliseconds, lastTaskResult = (int)task.LastTaskResult, scriptExit, probe, residents = processes, active = store.Read(timer).Value.GetBoolean(), diagnostics = StartupDiagnostics(registered, control) });
                check(completed && int.TryParse(scriptExit, out var exitCode) && exitCode != 0 && probe is not null && processes.Length == 0 && !store.Read(timer).Value.GetBoolean(),
                    "An unconfirmed worker (" + mode + ") fails the script and cleanup through its retained launch handle leaves no resident process");
                check(mode != "timeout" || watch.Elapsed >= TimeSpan.FromSeconds(15), "Unconfirmed acquisition uses the same 15-second timeout as Start");
                StopProbe();
                File.Delete(probePath); File.Delete(Path.Combine(control, "startup-worker-fixture.txt"));
            }
            ReusedWorkerId(control, store, timer, check, evidence);
            var scriptPath = TaskScript();
            var script = File.ReadAllBytes(scriptPath);
            var receiptPath = Path.Combine(control, "startup.json");
            var receipt = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
            try
            {
                foreach (var file in new[] { "assembly", "launcher" })
                {
                    var probeFile = Path.Combine(control, file + ".fixture");
                    File.WriteAllText(probeFile, "reviewed bytes");
                    var generate = typeof(TimerStartupControl).GetMethod("StartupScript", BindingFlags.NonPublic | BindingFlags.Static)!;
                    var generated = (string)generate.Invoke(null, [file == "assembly" ? probeFile : Assembly.GetEntryAssembly()!.Location,
                        file == "launcher" ? probeFile : Environment.ProcessPath!, true, control])!;
                    File.WriteAllText(scriptPath, generated, new System.Text.UTF8Encoding(false));
                    OperationFiles.Write(receiptPath, receipt with { ScriptHash = OperationFiles.HashFile(scriptPath) });
                    TraceStartupScript(control);
                    File.WriteAllText(probeFile, "changed after registration");
                    Run(task);
                    var completed = Finished(task, 20);
                    var processes = Residents(control);
                    scriptExit = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim();
                    OperationFiles.Write(Path.Combine(evidence, file + "-hash.json"), new { completed, lastTaskResult = (int)task.LastTaskResult, scriptExit, residents = processes });
                    check(completed && scriptExit == "1" && processes.Length == 0 && !store.Read(timer).Value.GetBoolean(),
                        "The pre-launch " + file + " hash check refuses changed bytes without starting a host");
                    File.Delete(probeFile);
                }
            }
            finally { File.WriteAllBytes(scriptPath, script); OperationFiles.Write(receiptPath, receipt); }
            Marshal.FinalReleaseComObject(registered); registered = null;
            ControlExecution.Rollback(plan, 1, store);
            check(!store.Read(startup).Value.GetBoolean() && !store.Read(startup).LostLease, "Startup restoration removes the exact owned registration and receipt");
            RefreshOrders(control, store, startup, check);
        }
        catch (Exception error)
        {
            OperationFiles.Write(Path.Combine(evidence, "failure.json"), new { error = error.ToString(), diagnostics = registered is null ? null : StartupDiagnostics(registered, control) });
            var snapshot = Path.Combine(evidence, "failed-fixture");
            Directory.CreateDirectory(snapshot);
            foreach (var name in Directory.GetFiles(control, "startup*.ps1").Select(Path.GetFileName).Concat(["startup.json", "launch.json", "session.json", "stop.json", "startup-exit.txt", "startup-launcher.log", "startup-worker-probe.json"]))
                File.WriteAllText(Path.Combine(snapshot, name!), DiagnosticText(Path.Combine(control, name!)));
            Console.Error.WriteLine("Startup failure proof retained at " + evidence);
            throw;
        }
        finally
        {
            StopProbe();
            var runtime = store.Read(timer); if (runtime.Value.GetBoolean() || runtime.LostLease) store.Write(runtime, ControlValues.From(false));
            if (registered is not null)
            {
                ((dynamic)registered).Stop(0);
                Finished(registered, 10, requireScriptExit: false);
                Marshal.FinalReleaseComObject(registered);
            }
            var registration = store.Read(startup); if (registration.Value.GetBoolean() || registration.LostLease) store.Write(registration, ControlValues.From(false));
            Marshal.FinalReleaseComObject(scheduler);
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root) && Residents(control).Length == 0, "Startup validation leaves no task, helper, script or fixture directory");
        OperationFiles.Write(Path.Combine(evidence, "cleanup.json"), new { removed = true });
    }

    private static void ReusedWorkerId(string control, WindowsControlStore store, ControlAddress timer, Action<bool, string> check, string evidence)
    {
        var hook = typeof(TimerControl).GetProperty("WorkerStartedForTest", BindingFlags.NonPublic | BindingFlags.Static)
            ?? throw new InvalidOperationException("Timer startup checks require GovernorTestHooks=true.");
        var probeRoot = Path.Combine(control, "pid-reuse-probe");
        Directory.CreateDirectory(probeRoot);
        File.WriteAllText(Path.Combine(probeRoot, "startup-worker-fixture.txt"), "timeout");
        var assembly = Assembly.GetEntryAssembly()!.Location;
        var probeLaunch = Path.Combine(probeRoot, "launch.json");
        OperationFiles.Write(probeLaunch, new TimerLaunch(OperationOwner.Current(), Guid.NewGuid().ToString("N"), probeRoot, assembly, OperationFiles.HashFile(assembly)));
        var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
        start.ArgumentList.Add("--timer-worker"); start.ArgumentList.Add(probeLaunch);
        using var probe = Process.Start(start)!;
        try
        {
            File.WriteAllText(Path.Combine(control, "startup-worker-fixture.txt"), "exit");
            foreach (var autostart in new[] { false, true })
            {
                SafeProcessHandle? launchedHandle = null;
                var launchedPid = 0;
                hook.SetValue(null, (Func<SafeProcessHandle, int, int>)((handle, pid) =>
                {
                    launchedHandle = handle; launchedPid = pid;
                    if (WaitForSingleObject(handle, 10000) != 0) throw new TimeoutException("The disposable worker did not exit before PID substitution.");
                    return probe.Id;
                }));
                Exception? failure = null;
                try
                {
                    if (autostart) TimerControl.RunAutostart(control);
                    else store.Write(store.Read(timer), ControlValues.From(true));
                }
                catch (Exception error) when (error is IOException or TimeoutException) { failure = error; }
                var probeAlive = !probe.WaitForExit(0);
                OperationFiles.Write(Path.Combine(evidence, "pid-reuse-" + (autostart ? "autostart" : "interactive") + ".json"),
                    new { launchedPid, substitutedPid = probe.Id, probeAlive, handleClosed = launchedHandle?.IsClosed, failure = failure?.ToString() });
                check(launchedPid != 0 && launchedPid != probe.Id && failure is IOException && failure.Message == "Timer worker exited before acquisition: 0" && launchedHandle is { IsClosed: true },
                    "An exited worker is detected through its launch handle and that handle closes after " + (autostart ? "autostart" : "interactive Start") + " fails");
                check(probeAlive, "Failure cleanup leaves a live probe with the substituted worker PID untouched");
            }
        }
        finally
        {
            hook.SetValue(null, null);
            if (!probe.WaitForExit(0)) { probe.Kill(); probe.WaitForExit(); }
            File.Delete(Path.Combine(control, "startup-worker-fixture.txt"));
            File.Delete(Path.Combine(control, "startup-worker-probe.json"));
            Directory.Delete(probeRoot, true);
        }
    }

    private static void RefreshOrders(string control, WindowsControlStore store, ControlAddress startup, Action<bool, string> check)
    {
        PropertyInfo Hook(string name) => typeof(TimerStartupControl).GetProperty(name, BindingFlags.NonPublic | BindingFlags.Static)
            ?? throw new InvalidOperationException("Timer startup checks require GovernorTestHooks=true.");
        var fingerprint = typeof(TimerStartupControl).GetMethod("Fingerprint", BindingFlags.NonPublic | BindingFlags.Static)!;
        var wait = typeof(TimerStartupControl).GetField("guardWait", BindingFlags.NonPublic | BindingFlags.Static)!;
        var bound = wait.GetValue(null);
        var receipt = Path.Combine(control, "startup.json");
        byte[] scriptBytes = [];
        var outcomes = new List<(bool Passed, string Name)>();
        string[] Scripts() => Directory.GetFiles(control, "startup*.ps1");
        void Fresh()
        {
            try { var now = store.Read(startup); if (now.Value.GetBoolean() || now.LostLease) store.Write(now, ControlValues.From(false)); }
            catch (Exception)
            {
                dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!; scheduler.Connect();
                try { scheduler.GetFolder(@"\").DeleteTask(TaskName, 0); } catch (COMException) { } catch (FileNotFoundException) { }
                finally { Marshal.FinalReleaseComObject(scheduler); }
                File.Delete(receipt);
            }
            foreach (var file in Scripts()) File.Delete(file);
            store.Write(store.Read(startup), ControlValues.From(true));
            scriptBytes = File.ReadAllBytes(TaskScript());
        }
        byte[] Stale()
        {
            var stale = scriptBytes.Concat("# earlier helper\n"u8.ToArray()).ToArray();
            var path = Path.Combine(control, "startup.ps1");
            File.WriteAllBytes(path, stale);
            var owned = OperationFiles.Read<TimerStartupReceipt>(receipt);
            dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!; scheduler.Connect();
            try
            {
                dynamic folder = scheduler.GetFolder(@"\"); dynamic definition = folder.GetTask(TaskName).Definition; dynamic action = definition.Actions.Item(1);
                string arguments = action.Arguments;
                action.Arguments = arguments[..(arguments.IndexOf("-File \"", StringComparison.Ordinal) + 7)] + path + "\"";
                object updated = folder.RegisterTaskDefinition(TaskName, definition, 6, owned.Owner.UserSid, null, 3, null);
                try { OperationFiles.Write(receipt, owned with { DefinitionHash = (string)fingerprint.Invoke(null, [updated])!, ScriptHash = OperationFiles.Hash(stale) }); }
                finally { Marshal.FinalReleaseComObject(updated); }
            }
            finally { Marshal.FinalReleaseComObject(scheduler); }
            if (TaskScript() != path || !On()) throw new InvalidOperationException("The stale startup fixture was not adopted.");
            return stale;
        }
        string Access()
        {
            dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!; scheduler.Connect();
            try { dynamic task = scheduler.GetFolder(@"\").GetTask(TaskName); dynamic principal = task.Definition.Principal; return "user=" + (string)principal.UserId + " logon=" + (int)principal.LogonType + " level=" + (int)principal.RunLevel + " sddl=" + (string)task.GetSecurityDescriptor(7); }
            finally { Marshal.FinalReleaseComObject(scheduler); }
        }
        void MeasureLoaderShare()
        {
            var probe = Path.Combine(control, "share-probe.ps1"); var running = probe + ".running";
            File.WriteAllText(probe, "[IO.File]::WriteAllText($args[0],'x');Start-Sleep -Seconds 60\n");
            var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe")) { UseShellExecute = false, CreateNoWindow = true };
            foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", probe, running }) start.ArgumentList.Add(argument);
            using var shell = Process.Start(start)!;
            try
            {
                for (var clock = Stopwatch.StartNew(); !File.Exists(running); Thread.Sleep(50))
                    if (shell.HasExited || clock.Elapsed > TimeSpan.FromSeconds(60)) throw new TimeoutException("Windows PowerShell never ran the share probe.");
                static string Try(Action action)
                {
                    try { action(); return "ok"; }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return "error " + (error.HResult & 0xFFFF); }
                }
                Console.WriteLine("MEASURE powershell-5.1 -File script while running: rename=" + Try(() => { File.Move(probe, probe + ".moved"); File.Move(probe + ".moved", probe); }) + " delete=" + Try(() => File.Delete(probe)));
            }
            finally { shell.Kill(true); shell.WaitForExit(); foreach (var file in new[] { probe, probe + ".moved", running }) File.Delete(file); }
        }
        bool On() => store.Read(startup).Value.GetBoolean();
        bool Off() => !On() && Scripts().Length == 0 && !File.Exists(receipt);
        bool Current() => On() && OperationFiles.Read<TimerStartupReceipt>(receipt) is { Phase: "created", Next: null } && File.ReadAllBytes(TaskScript()).AsSpan().SequenceEqual(scriptBytes);
        string Refresh(out Exception? thrown)
        {
            thrown = null;
            try { return TimerStartupControl.Refresh(startup); }
            catch (Exception error) { thrown = error; return ""; }
        }
        void Order(string name, Func<string> run)
        {
            string detail;
            try { detail = run(); }
            catch (Exception error) { detail = "unexpected " + error; }
            finally
            {
                foreach (var hook in new[] { "RefreshCheckingForTest", "GuardHeldForTest", "GuardWaitingForTest", "PublishingForTest" }) Hook(hook).SetValue(null, null);
                wait.SetValue(null, bound);
            }
            Console.WriteLine((detail == "" ? "ORDER PASS " : "ORDER FAIL ") + name + (detail == "" ? "" : ": " + detail));
            outcomes.Add((detail == "", name));
        }
        string Contended(bool enable, bool pastBound)
        {
            using var held = new ManualResetEventSlim(); using var release = new ManualResetEventSlim(); using var waiting = new ManualResetEventSlim();
            var hook = Hook("GuardHeldForTest");
            hook.SetValue(null, (Action)(() => { hook.SetValue(null, null); held.Set(); release.Wait(); }));
            Hook("GuardWaitingForTest").SetValue(null, (Action)(() => waiting.Set()));
            Exception? toggle = null;
            var change = new Thread(() =>
            {
                try { store.Write(store.Read(startup), ControlValues.From(enable)); }
                catch (Exception error) { toggle = error; }
            });
            change.Start();
            string answer = ""; Exception? failure = null;
            try
            {
                if (!held.Wait(TimeSpan.FromSeconds(60))) return "the change never took the startup guard";
                if (pastBound) wait.SetValue(null, TimeSpan.FromSeconds(1));
                var refresh = new Thread(() => answer = Refresh(out failure));
                refresh.Start();
                if (!pastBound && !waiting.Wait(TimeSpan.FromSeconds(60))) return "the refresh never waited on the startup guard";
                if (!pastBound) release.Set();
                refresh.Join();
            }
            finally { release.Set(); change.Join(); }
            if (pastBound) return failure is IOException { Message: "Another timer startup change is still running. Try again in a moment." } && waiting.IsSet && toggle is null && (enable ? Current() : Off())
                ? "" : "answer=" + answer + " refresh=" + failure?.Message + " waited=" + waiting.IsSet + " toggle=" + toggle?.Message;
            var expected = enable ? "timer startup is current" : "timer startup is not set up";
            return answer == expected && failure is null && toggle is null && (enable ? Current() : Off()) ? "" : "answer=" + answer + " refresh=" + failure?.Message + " toggle=" + toggle?.Message;
        }

        try { MeasureLoaderShare(); }
        catch (Exception error) { Console.WriteLine("MEASURE powershell-5.1 share probe failed: " + error.Message); }

        Order("A toggle that reaches the startup guard during the refresh check waits for it, then turns startup off", () =>
        {
            Fresh();
            using var waiting = new ManualResetEventSlim();
            Exception? toggle = null; Thread? off = null; var reached = false;
            Hook("GuardWaitingForTest").SetValue(null, (Action)(() => waiting.Set()));
            Hook("RefreshCheckingForTest").SetValue(null, (Action)(() =>
            {
                off = new Thread(() =>
                {
                    try { store.Write(store.Read(startup), ControlValues.From(false)); }
                    catch (Exception error) { toggle = error; }
                });
                off.Start(); reached = waiting.Wait(TimeSpan.FromSeconds(60));
            }));
            var answer = Refresh(out var failure);
            off?.Join();
            return reached && answer == "timer startup is current" && failure is null && toggle is null && Off() ? "" : "reached=" + reached + " answer=" + answer + " refresh=" + failure?.Message + " toggle=" + toggle?.Message;
        });

        Order("A refresh that reaches the startup guard during a change waits for it and answers from its result", () =>
        {
            Fresh();
            return Contended(enable: false, pastBound: false);
        });

        Order("A refresh during the first enable waits for it and answers for the finished state, not \"not set up\"", () =>
        {
            Fresh(); store.Write(store.Read(startup), ControlValues.From(false));
            return Contended(enable: true, pastBound: false);
        });

        Order("A refresh held past the bound by the first enable answers busy", () =>
        {
            Fresh(); store.Write(store.Read(startup), ControlValues.From(false));
            return Contended(enable: true, pastBound: true);
        });

        Order("A stale script is rewritten while a product read holds it open, the read keeps the complete earlier script, and the task keeps its identity and access rules", () =>
        {
            Fresh();
            var before = Access();
            var stale = Stale();
            var open = typeof(OperationFiles).GetMethod("OpenShared", BindingFlags.NonPublic | BindingFlags.Static)!;
            string answer; Exception? failure; byte[] read;
            using (var reader = (FileStream)open.Invoke(null, [Path.Combine(control, "startup.ps1"), null])!)
            {
                answer = Refresh(out failure);
                read = new byte[reader.Length]; reader.ReadExactly(read);
            }
            var after = Access();
            Console.WriteLine("MEASURE task access before update: " + before);
            Console.WriteLine("MEASURE task access after update: " + after);
            return answer.StartsWith("refreshed:", StringComparison.Ordinal) && failure is null && read.AsSpan().SequenceEqual(stale) && Current() && after == before
                ? "" : "answer=" + answer + " refresh=" + failure?.Message + " readerKeptEarlier=" + read.AsSpan().SequenceEqual(stale) + " accessKept=" + (after == before);
        });

        Order("The sign-in action's ownership check and script open pass at every step of a rewrite, with an earlier action holding its script", () =>
        {
            Fresh();
            Stale();
            var steps = new List<string>(); FileStream? earlier = null;
            void Launch(string step)
            {
                try
                {
                    TimerStartupControl.RequireOwned(control);
                    var action = new FileStream(TaskScript(), FileMode.Open, FileAccess.Read, FileShare.Read);
                    var bytes = new byte[action.Length]; action.ReadExactly(bytes);
                    if (earlier is null) earlier = action; else action.Dispose();
                    steps.Add(step + ":ok");
                }
                catch (Exception error) { steps.Add(step + ":" + error.Message); }
            }
            Hook("PublishingForTest").SetValue(null, (Action<string>)Launch);
            string answer; Exception? failure;
            try { answer = Refresh(out failure); Hook("PublishingForTest").SetValue(null, null); Launch("after"); }
            finally { earlier?.Dispose(); }
            var seen = string.Join(",", steps);
            return answer.StartsWith("refreshed:", StringComparison.Ordinal) && failure is null && seen == "script:ok,receipt:ok,task:ok,commit:ok,after:ok" && Current()
                ? "" : "answer=" + answer + " refresh=" + failure?.Message + " steps=" + seen;
        });

        foreach (var step in new[] { "script", "receipt", "task" })
        {
            Order("A rewrite that fails at the " + step + " step leaves an owned, readable task, and the next refresh finishes it", () =>
            {
                Fresh();
                Stale();
                Hook("PublishingForTest").SetValue(null, (Action<string>)(name => { if (name == step) throw new InvalidOperationException("failed at " + name); }));
                Refresh(out var failure);
                Hook("PublishingForTest").SetValue(null, null);
                var readable = On();
                var answer = Refresh(out var second);
                return failure is InvalidOperationException && readable && answer.StartsWith("refreshed:", StringComparison.Ordinal) && second is null && Current()
                    ? "" : "first=" + failure?.Message + " readable=" + readable + " answer=" + answer + " second=" + second?.Message;
            });

            Order("A rewrite whose process ends at the " + step + " step leaves an owned, readable task, and the next refresh finishes it", () =>
            {
                Fresh();
                Stale();
                var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
                foreach (var argument in new[] { "--timer-refresh-interrupt", control, step }) start.ArgumentList.Add(argument);
                string? reached;
                using (var child = Process.Start(start)!)
                {
                    try { reached = child.StandardOutput.ReadLine(); }
                    finally { child.Kill(true); child.WaitForExit(); }
                }
                var readable = On();
                var answer = Refresh(out var failure);
                return reached == "at " + step && readable && answer.StartsWith("refreshed:", StringComparison.Ordinal) && failure is null && Current()
                    ? "" : "reached=" + reached + " readable=" + readable + " answer=" + answer + " refresh=" + failure?.Message;
            });
        }

        Order("A receipt removed after the guarded read leaves the refresh answering from the receipt it validated", () =>
        {
            Fresh();
            var receiptBytes = File.ReadAllBytes(receipt);
            Hook("RefreshCheckingForTest").SetValue(null, (Action)(() => File.Delete(receipt)));
            var answer = Refresh(out var failure);
            File.WriteAllBytes(receipt, receiptBytes);
            return answer == "timer startup is current" && failure is null && Current() ? "" : "answer=" + answer + " refresh=" + failure?.Message;
        });

        Order("A receipt removed after the guarded read of a stale script leaves the rewrite on the receipt it validated", () =>
        {
            Fresh();
            Stale();
            Hook("RefreshCheckingForTest").SetValue(null, (Action)(() => File.Delete(receipt)));
            var answer = Refresh(out var failure);
            return answer.StartsWith("refreshed:", StringComparison.Ordinal) && failure is null && Current() ? "" : "answer=" + answer + " refresh=" + failure?.Message;
        });

        Order("Turning timer startup on while the app is being uninstalled is refused and leaves it off", () =>
        {
            Fresh(); store.Write(store.Read(startup), ControlValues.From(false));
            var marker = Path.Combine(Path.GetDirectoryName(Assembly.GetEntryAssembly()!.Location)!, "uninstalling");
            File.WriteAllBytes(marker, []);
            Exception? failure = null;
            try { store.Write(store.Read(startup), ControlValues.From(true)); }
            catch (Exception error) { failure = error; }
            finally { File.Delete(marker); }
            return failure is InvalidOperationException { Message: "The app is being uninstalled, so timer startup was not turned on." } && Off() ? "" : "toggle=" + failure?.Message + " on=" + On();
        });

        try
        {
            var last = store.Read(startup);
            if (last.Value.GetBoolean() || last.LostLease) store.Write(last, ControlValues.From(false));
        }
        finally { foreach (var outcome in outcomes) check(outcome.Passed, outcome.Name); }
    }

    private static void TraceStartupScript(string control)
    {
        static string Literal(string value) => "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(value)) + "')))";
        var path = TaskScript();
        var script = File.ReadAllText(path).Replace("\nexit $LASTEXITCODE\n", "\n$script:timerExit=$LASTEXITCODE\n", StringComparison.Ordinal);
        var traced = "$ErrorActionPreference='Stop'\n$script:timerExit=1\n$script:timerLog=" + Literal(Path.Combine(control, "startup-launcher.log")) + "\n$script:timerExitPath=" + Literal(Path.Combine(control, "startup-exit.txt")) +
            "\ntry { & {\n" + script + "} *> $script:timerLog\n} catch { $_ | Out-String | Add-Content -LiteralPath $script:timerLog\n} finally { [IO.File]::WriteAllText($script:timerExitPath,[string]$script:timerExit) }\nexit $script:timerExit\n";
        File.WriteAllText(path, traced, new System.Text.UTF8Encoding(false));
        var receiptPath = Path.Combine(control, "startup.json");
        var receipt = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
        OperationFiles.Write(receiptPath, receipt with { ScriptHash = OperationFiles.HashFile(path) });
    }

    private static string DiagnosticText(string path)
    {
        try { return File.Exists(path) ? File.ReadAllText(path) : "<missing>"; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return "<unreadable: " + error.Message + ">"; }
    }

    private static string StartupDiagnostics(object registered, string control)
    {
        dynamic task = registered;
        int? lastTaskResult = null; int? taskState = null; string? taskError = null;
        try { lastTaskResult = (int)task.LastTaskResult; taskState = (int)task.State; }
        catch (COMException error) { taskError = error.Message; }
        var session = DiagnosticText(Path.Combine(control, "session.json"));
        Probe? worker = null;
        int? workerPid = null; bool? workerPidAlive = null; bool? workerIdentityMatches = null; string? stateError = null;
        try
        {
            var state = OperationFiles.Deserialize<TimerWorkerState>(System.Text.Encoding.UTF8.GetBytes(session));
            worker = new(state.ProcessId, state.CreationTime);
        }
        catch (Exception error) when (error is JsonException or InvalidDataException) { stateError = error.Message; }
        if (worker is null && File.Exists(Path.Combine(control, "startup-worker-probe.json")))
        {
            try { worker = OperationFiles.Read<Probe>(Path.Combine(control, "startup-worker-probe.json")); }
            catch (Exception error) when (error is IOException or JsonException or InvalidDataException) { stateError += "; " + error.Message; }
        }
        if (worker is not null)
        {
            workerPid = worker.ProcessId; workerPidAlive = false;
            try
            {
                using var process = Process.GetProcessById(worker.ProcessId);
                _ = process.SafeHandle;
                workerPidAlive = !process.HasExited;
                workerIdentityMatches = workerPidAlive == true && process.StartTime.ToUniversalTime().ToFileTimeUtc() == worker.CreationTime;
            }
            catch (ArgumentException) { }
            catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { workerPidAlive = null; stateError += "; " + error.Message; }
        }
        return JsonSerializer.Serialize(new { lastTaskResult, taskState, taskError,
            scriptExitCode = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim(), session, workerPid, workerPidAlive, workerIdentityMatches, stateError,
            launcherOutput = DiagnosticText(Path.Combine(control, "startup-launcher.log")) }, OperationFiles.Json);
    }

    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle process, uint milliseconds);

    private static Resident[] Residents(string root)
    {
        var powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(powershell) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        start.Environment["ROO_INDUSTRIES_FIXTURE_ROOT"] = root;
        var command = "$ErrorActionPreference='Stop'; $root=$env:ROO_INDUSTRIES_FIXTURE_ROOT; $all=@(Get-CimInstance Win32_Process -ErrorAction Stop); " +
            "$owned=@($all | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine.IndexOf($root,[StringComparison]::OrdinalIgnoreCase) -ge 0 }); " +
            "do { $ids=@($owned.ProcessId); $children=@($all | Where-Object { $_.ProcessId -ne $PID -and $_.ParentProcessId -in $ids -and $_.ProcessId -notin $ids }); $owned+= $children } while($children.Count); " +
            "@($owned | Select-Object ProcessId,ParentProcessId,Name,CommandLine) | ConvertTo-Json -Compress";
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-Command", command }) start.ArgumentList.Add(argument);
        using var reader = RooIndustriesJobChild.Start(start);
        reader.Finish(15000, "The fixture process inventory");
        if (reader.ExitCode != 0) throw new IOException(reader.Error);
        var json = reader.Output.Trim();
        if (json.Length == 0) return [];
        return JsonSerializer.Deserialize<Resident[]>(json.StartsWith('[') ? json : "[" + json + "]", new JsonSerializerOptions { PropertyNameCaseInsensitive = true })!;
    }
}
