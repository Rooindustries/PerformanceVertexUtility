using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;
using RuntimeEnvironment = RooIndustries.Optimizer.RuntimeEnvironment;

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

    public static void Native(Action<bool, string> check, string? evidence = null)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-file-controls-" + Guid.NewGuid().ToString("N"));
        var control = Path.Combine(root, "Data 100% O\u2019Neil caf\u00e9", "timer");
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
                { process.Kill(); if (!process.WaitForExit(10000)) throw new TimeoutException("The timer worker " + probe.ProcessId + " was still running 10 s after it was ended"); }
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
        int Named()
        {
            object tasks = scheduler.GetFolder(@"\").GetTasks(1);
            var named = 0;
            try { for (var index = 1; index <= (int)((dynamic)tasks).Count; index++) { object item = ((dynamic)tasks).Item(index); try { if ((string)((dynamic)item).Name == TaskName) named++; } finally { Marshal.FinalReleaseComObject(item); } } }
            finally { Marshal.FinalReleaseComObject(tasks); }
            return named;
        }
        var shippedBytes = File.ReadAllBytes(TimerStartupControl.ShippedScript(RuntimeEnvironment.InstallFolder()));
        Exception? failure = null;
        try
        {
            ControlExecution.Apply(plan, store, _ => { });
            TraceStartupScript(control);
            check(store.Read(startup).Value.GetBoolean(), "The native startup adapter creates and verifies its owned task");
            registered = scheduler.GetFolder(@"\").GetTask(TaskName);
            dynamic task = registered;
            dynamic definition = task.Definition;
            check((int)definition.Principal.RunLevel == 0 && (int)definition.Principal.LogonType == 3 && (int)definition.Triggers.Item(1).Type == 9, "Startup uses the current interactive user at sign-in without a highest-privilege principal");
            var shipped = TimerStartupControl.ShippedScript(RuntimeEnvironment.InstallFolder());
            check((int)definition.Actions.Count == 1 && (string)definition.Actions.Item(1).Path == Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "conhost.exe") &&
                (string)definition.Actions.Item(1).Arguments == TimerStartupControl.TaskArguments(shipped) + " " + TimerStartupControl.RootArgument(control) &&
                !File.Exists(Path.Combine(control, "startup.ps1")), "The task runs the shipped startup script through the shared PowerShell arguments, with the data folder as data, and nothing is generated");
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
            var receiptPath = Path.Combine(control, "startup.json");
            var receipt = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
            try
            {
                for (var index = 0; index < receipt.Verify!.Length; index++)
                {
                    var file = Path.GetFileName(receipt.Verify[index].Location);
                    var verify = receipt.Verify.ToArray(); verify[index] = verify[index] with { Hash = OperationFiles.Hash(System.Text.Encoding.UTF8.GetBytes("changed after registration")) };
                    OperationFiles.Write(receiptPath, receipt with { Verify = verify });
                    Run(task);
                    var completed = Finished(task, 20);
                    var processes = Residents(control);
                    scriptExit = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim();
                    OperationFiles.Write(Path.Combine(evidence, file + "-hash.json"), new { completed, lastTaskResult = (int)task.LastTaskResult, scriptExit, residents = processes });
                    check(completed && scriptExit == "1" && processes.Length == 0 && !store.Read(timer).Value.GetBoolean(),
                        "The pre-launch " + file + " hash check refuses changed bytes without starting a host");
                }
                var otherFile = Path.Combine(control, "verify-other.fixture");
                File.WriteAllText(otherFile, "reviewed bytes");
                var otherVerify = receipt.Verify.ToArray(); otherVerify[0] = new(otherFile, OperationFiles.HashFile(otherFile));
                var tampered = new[] { ("an empty verify list", receipt with { Verify = [] }), ("a verify list naming another file", receipt with { Verify = otherVerify }),
                    ("a command naming another program", receipt with { Command = [Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "whoami.exe")] }) };
                foreach (var (label, edited) in tampered)
                {
                    OperationFiles.Write(receiptPath, edited);
                    var kept = false;
                    try { store.Read(startup); }
                    catch (TweakResourceChangedException) { kept = true; }
                    Run(task);
                    var completed = Finished(task, 20);
                    var processes = Residents(control);
                    scriptExit = DiagnosticText(Path.Combine(control, "startup-exit.txt")).Trim();
                    OperationFiles.Write(Path.Combine(evidence, "tampered-" + label.Replace(' ', '-') + ".json"), new { kept, completed, lastTaskResult = (int)task.LastTaskResult, scriptExit, residents = processes });
                    check(kept && completed && int.TryParse(scriptExit, out var refusedExit) && refusedExit != 0 && processes.Length == 0 && !store.Read(timer).Value.GetBoolean(),
                        "A receipt with " + label + " is kept as changed and the sign-in task fails without acquiring the timer or leaving a process");
                }
                File.Delete(otherFile);
            }
            finally { OperationFiles.Write(receiptPath, receipt); }
            OperationFiles.Write(receiptPath, receipt with { Phase = "creating", DefinitionHash = "" });
            dynamic untriggered = task.Definition; untriggered.Triggers.Item(1).Enabled = false;
            Marshal.FinalReleaseComObject(scheduler.GetFolder(@"\").RegisterTaskDefinition(TaskName, untriggered, 6, OperationOwner.Current().UserSid, null, 3, null));
            var interrupted = store.Read(startup);
            check(!interrupted.Value.GetBoolean() && interrupted.LostLease, "A registration interrupted after Task Scheduler committed reads as unfinished, not as on");
            store.Write(interrupted, ControlValues.From(true));
            var retried = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
            object recreated = scheduler.GetFolder(@"\").GetTask(TaskName);
            bool signInTrigger;
            try { signInTrigger = (bool)((dynamic)recreated).Definition.Triggers.Item(1).Enabled; }
            finally { Marshal.FinalReleaseComObject(recreated); }
            check(store.Read(startup).Value.GetBoolean() && Named() == 1 && signInTrigger && retried is { Phase: "created", DefinitionHash.Length: 64 },
                "Turning the setting on again after that interruption puts back the planned task with its sign-in trigger and leaves one owned task with a complete receipt");
            OperationFiles.Write(receiptPath, retried with { Phase = "creating", DefinitionHash = "" });
            var stale = store.Read(startup);
            var on = new TweakProfile("timer-startup-on", "", [], [], [new ControlClaim("timer-startup", "on", stale, ControlValues.From(true))]);
            var reviewed = ControlPlanning.Plan(null, [on], on.Id, store.Read, out _);
            store.Write(stale, ControlValues.From(false));
            var (refused, attempted) = (false, 0);
            try { ControlExecution.Apply(reviewed, store, at => attempted = at); }
            catch (InvalidDataException) { refused = true; ControlExecution.Rollback(reviewed, attempted, store); }
            check(stale.LostLease && refused && Named() == 0 && !File.Exists(receiptPath),
                "A write reviewed while registration was unfinished is refused after off ended it, so the task stays removed");
            Marshal.FinalReleaseComObject(registered); registered = null;
            EarlierRegistrations(control, receipt, shipped, store, startup, (object)scheduler, check);
            ControlExecution.Rollback(plan, 1, store);
            check(!store.Read(startup).Value.GetBoolean() && !store.Read(startup).LostLease, "Startup restoration removes the exact owned registration and receipt");
            var scriptPath = Path.Combine(control, "startup.ps1");
            File.WriteAllText(scriptPath, "earlier generated script");
            var earlier = new TimerStartupReceipt(OperationOwner.Current(), TaskName, "created", retried.DefinitionHash, OperationFiles.HashFile(scriptPath));
            var replacement = retried with { Phase = "creating", DefinitionHash = "", Replaces = earlier };
            foreach (var pending in new[] { earlier with { Phase = "creating", DefinitionHash = "" }, replacement })
            {
                File.WriteAllText(scriptPath, "earlier generated script");
                File.WriteAllText(scriptPath + ":extra", "new");
                OperationFiles.Write(receiptPath, pending);
                TimerStartupControl.Refresh(startup);
                check(store.Read(startup).Value.GetBoolean() && Named() == 1 && !File.Exists(scriptPath),
                    "Refresh removes the matching earlier script with a stream " + (pending.Replaces is null ? "before" : "after") + " saving the new receipt");
                store.Write(store.Read(startup), ControlValues.From(false));
            }
            File.WriteAllText(scriptPath, "outside changes");
            OperationFiles.Write(receiptPath, replacement);
            store.Write(store.Read(startup), ControlValues.From(false));
            check(!store.Read(startup).LostLease && Named() == 0 && !File.Exists(receiptPath) && File.ReadAllText(scriptPath) == "outside changes",
                "Off clears the interrupted replacement and keeps a changed script");
            OperationFiles.Write(receiptPath, replacement);
            TimerStartupControl.Refresh(startup);
            var upgraded = store.Read(startup);
            store.Write(upgraded, ControlValues.From(false));
            check(upgraded.Value.GetBoolean() && Named() == 0 && !File.Exists(receiptPath) && File.ReadAllText(scriptPath) == "outside changes",
                "Refresh and turning off the upgraded task leave a changed script alone");
            File.WriteAllText(scriptPath, "earlier generated script");
            File.WriteAllText(scriptPath + ":extra", "new");
            OperationFiles.Write(receiptPath, replacement);
            var unfinished = store.Read(startup);
            var off = new TweakProfile("timer-startup-off", "", [], [], [new ControlClaim("timer-startup", "off", unfinished, ControlValues.From(false))]);
            ControlExecution.Apply(ControlPlanning.Plan(null, [off], off.Id, store.Read, out _), store, _ => { });
            TimerStartupControl.Refresh(startup);
            check(unfinished.LostLease && Named() == 0 && !File.Exists(receiptPath) && !File.Exists(scriptPath),
                "Choosing off after an interrupted replacement ends the unfinished on, so opening the app again registers nothing");
        }
        catch (Exception error)
        {
            failure = error;
            OperationFiles.Write(Path.Combine(evidence, "failure.json"), new { error = error.ToString(), diagnostics = registered is null ? null : StartupDiagnostics(registered, control) });
            var snapshot = Path.Combine(evidence, "failed-fixture");
            Directory.CreateDirectory(snapshot);
            foreach (var name in new[] { "startup.json", "launch.json", "session.json", "stop.json", "startup-exit.txt", "startup-launcher.log", "startup-worker-probe.json" })
                File.WriteAllText(Path.Combine(snapshot, name), DiagnosticText(Path.Combine(control, name)));
            Console.Error.WriteLine("Startup failure proof retained at " + evidence);
            throw;
        }
        finally
        {
            var leftovers = new List<Exception>();
            try { StopProbe(); } catch (Exception error) { leftovers.Add(error); }
            try { File.WriteAllBytes(TimerStartupControl.ShippedScript(RuntimeEnvironment.InstallFolder()), shippedBytes); } catch (Exception error) { leftovers.Add(error); }
            try { var runtime = store.Read(timer); if (runtime.Value.GetBoolean() || runtime.LostLease) store.Write(runtime, ControlValues.From(false)); } catch (Exception error) { leftovers.Add(error); }
            if (registered is not null)
            {
                try
                {
                    ((dynamic)registered).Stop(0);
                    if (!Finished(registered, 10, requireScriptExit: false)) leftovers.Add(new TimeoutException("The startup task was still running 10 s after it was stopped."));
                }
                catch (Exception error) { leftovers.Add(error); }
                finally { Marshal.FinalReleaseComObject(registered); }
            }
            try { var registration = store.Read(startup); if (registration.Value.GetBoolean() || registration.LostLease) store.Write(registration, ControlValues.From(false)); } catch (Exception error) { leftovers.Add(error); }
            Marshal.FinalReleaseComObject(scheduler);
            try
            {
                if (Directory.Exists(root))
                {
                    var residents = leftovers.Count == 0 ? Residents(control) : [];
                    if (leftovers.Count == 0 && residents.Length == 0) Directory.Delete(root, true);
                    else leftovers.Add(new IOException("Startup recovery files kept at " + root + " because cleanup was not complete" + (residents.Length == 0 ? "." : "; still running: " + string.Join(", ", residents.Select(resident => resident.Name + " " + resident.ProcessId)) + ".")));
                }
            }
            catch (Exception error) { leftovers.Add(error); }
            if (leftovers.Count != 0) throw new AggregateException("Startup validation" + (failure is null ? " cleanup was not complete." : " failed and its cleanup was not complete."), failure is null ? leftovers : leftovers.Prepend(failure));
        }
        check(!Directory.Exists(root) && Residents(control).Length == 0, "Startup validation leaves no task, helper, script or fixture directory");
        OperationFiles.Write(Path.Combine(evidence, "cleanup.json"), new { removed = true });
    }

    private static void EarlierRegistrations(string control, TimerStartupReceipt shippedReceipt, string shipped, WindowsControlStore store, ControlAddress startup, dynamic scheduler, Action<bool, string> check)
    {
        var bundled = shippedReceipt.Command!.Length == 1;
        var launcher = shippedReceipt.Command[0]; var assembly = shippedReceipt.Verify![0].Location;
        var fingerprint = typeof(TimerStartupControl).GetMethod("Fingerprint", BindingFlags.NonPublic | BindingFlags.Static)!;
        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var scriptPath = Path.Combine(control, "startup.ps1"); var receiptPath = Path.Combine(control, "startup.json");
        var sid = OperationOwner.Current().UserSid;
        foreach (var quoteOnly in new[] { true, false })
        foreach (var (change, compressed) in new[] { ("Off", true), ("Refresh", true), ("Refresh", false), ("On", false) })
        {
            var shape = (quoteOnly ? "quote-only" : "UTF-8/Base64") + " earlier registration" + (compressed ? " with a compressed script" : "");
            store.Write(store.Read(startup), ControlValues.From(false));
            File.WriteAllText(scriptPath, RooIndustriesEarlierTimerScript.Text(assembly, launcher, bundled, control, quoteOnly, file => "'" + OperationFiles.HashFile(file) + "'"), new System.Text.UTF8Encoding(false));
            dynamic definition = scheduler.NewTask(0);
            try
            {
                definition.RegistrationInfo.Description = "Roo Industries timer request at Windows sign-in";
                definition.Principal.UserId = sid; definition.Principal.LogonType = 3; definition.Principal.RunLevel = 0;
                definition.Settings.Enabled = true; definition.Settings.ExecutionTimeLimit = "PT0S"; definition.Settings.MultipleInstances = 2;
                definition.Settings.DisallowStartIfOnBatteries = false; definition.Settings.StopIfGoingOnBatteries = false; definition.Settings.StartWhenAvailable = true;
                dynamic trigger = definition.Triggers.Create(9); trigger.UserId = sid;
                dynamic action = definition.Actions.Create(0);
                action.Path = Path.Combine(system, "conhost.exe");
                action.Arguments = "--headless \"" + Path.Combine(system, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + scriptPath + "\"";
                object made = scheduler.GetFolder(@"\").RegisterTaskDefinition(TaskName, definition, 2, sid, null, 3, null);
                try { OperationFiles.Write(receiptPath, new TimerStartupReceipt(OperationOwner.Current(), TaskName, "created", (string)fingerprint.Invoke(null, [made])!, OperationFiles.HashFile(scriptPath))); }
                finally { Marshal.FinalReleaseComObject(made); }
            }
            finally { Marshal.FinalReleaseComObject(definition); }
            if (compressed)
            {
                ushort format = 1;
                using (var file = File.OpenHandle(scriptPath, FileMode.Open, FileAccess.ReadWrite))
                    if (!DeviceIoControl(file, 0x9C040, ref format, sizeof(ushort), IntPtr.Zero, 0, out _, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception();
                if (!File.GetAttributes(scriptPath).HasFlag(FileAttributes.Compressed)) throw new InvalidDataException("The earlier script was not compressed.");
            }
            var before = store.Read(startup);
            check(before.Value.GetBoolean(), "The " + shape + " reads as on before " + change);
            if (change == "Off")
            {
                store.Write(before, ControlValues.From(false));
                check(!store.Read(startup).Value.GetBoolean() && !File.Exists(receiptPath) && !File.Exists(scriptPath), "Off removes the task, receipt and script for the " + shape);
                continue;
            }
            if (change == "On") store.Write(before, ControlValues.From(true));
            else TimerStartupControl.Refresh(startup);
            object task = scheduler.GetFolder(@"\").GetTask(TaskName);
            string arguments;
            try { arguments = (string)((dynamic)task).Definition.Actions.Item(1).Arguments; }
            finally { Marshal.FinalReleaseComObject(task); }
            var replaced = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
            check(arguments == TimerStartupControl.TaskArguments(shipped) + " " + TimerStartupControl.RootArgument(control) && !File.Exists(scriptPath) &&
                replaced is { Phase: "created", Replaces: null } && replaced.Script == shipped && store.Read(startup).Value.GetBoolean(),
                change + " replaces the " + shape + " with the shipped action and no generated script");
        }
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
        Exception? reuseFailure = null;
        var workerStuck = false;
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
                    if (WaitForSingleObject(handle, 10000) != 0) { workerStuck = true; throw new TimeoutException("The disposable worker did not exit before PID substitution."); }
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
        catch (Exception error) { reuseFailure = error; throw; }
        finally
        {
            hook.SetValue(null, null);
            var leftovers = new List<Exception>();
            var probeEnded = false;
            try { if (!probe.WaitForExit(0)) { probe.Kill(); if (!probe.WaitForExit(10000)) throw new TimeoutException("The PID-reuse probe did not exit 10 s after it was ended (" + RooIndustriesJobChild.Ended(probe) + ")"); } probeEnded = true; } catch (Exception error) { leftovers.Add(error); }
            if (probeEnded && !workerStuck)
            {
                try { File.Delete(Path.Combine(control, "startup-worker-fixture.txt")); } catch (Exception error) { leftovers.Add(error); }
                try { File.Delete(Path.Combine(control, "startup-worker-probe.json")); } catch (Exception error) { leftovers.Add(error); }
                try { Directory.Delete(probeRoot, true); } catch (Exception error) { leftovers.Add(error); }
            }
            if (leftovers.Count != 0) throw new AggregateException("The PID-reuse check" + (reuseFailure is null ? " cleanup was not complete." : " failed and its cleanup was not complete."), reuseFailure is null ? leftovers : leftovers.Prepend(reuseFailure));
        }
    }

    private static void TraceStartupScript(string control)
    {
        var path = TimerStartupControl.ShippedScript(RuntimeEnvironment.InstallFolder());
        var parts = File.ReadAllText(path).Split('\n', 2);
        var body = parts[1].Replace("\nexit $LASTEXITCODE\n", "\n$script:timerExit=$LASTEXITCODE\n", StringComparison.Ordinal);
        var traced = parts[0] + "\n$script:timerExit=1\n$script:timerLog=" + RuntimeEnvironment.PowerShellLiteral(Path.Combine(control, "startup-launcher.log")) + "\n$script:timerExitPath=" + RuntimeEnvironment.PowerShellLiteral(Path.Combine(control, "startup-exit.txt")) +
            "\ntry { & {\n" + body + "} *> $script:timerLog\n} catch { $_ | Out-String | Add-Content -LiteralPath $script:timerLog\n} finally { [IO.File]::WriteAllText($script:timerExitPath,[string]$script:timerExit) }\nexit $script:timerExit\n";
        File.WriteAllText(path, traced, new System.Text.UTF8Encoding(true));
    }

    private static string DiagnosticText(string path)
    {
        if (!File.Exists(path)) return "<missing>";
        try
        {
            using var reader = new StreamReader(File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
            return reader.ReadToEnd();
        }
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

    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DeviceIoControl(SafeFileHandle file, uint code, ref ushort input, int size, IntPtr output, int length, out int returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle process, uint milliseconds);

    private static Resident[] Residents(string root)
    {
        var powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(powershell) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        start.Environment["ROO_INDUSTRIES_FIXTURE_ROOT"] = root;
        start.Environment["ROO_INDUSTRIES_FIXTURE_HEX"] = TimerStartupControl.RootArgument(root);
        var command = "$ErrorActionPreference='Stop'; $root=$env:ROO_INDUSTRIES_FIXTURE_ROOT; $hex=$env:ROO_INDUSTRIES_FIXTURE_HEX; $all=@(Get-CimInstance Win32_Process -ErrorAction Stop); " +
            "$owned=@($all | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and ($_.CommandLine.IndexOf($root,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_.CommandLine.IndexOf($hex,[StringComparison]::OrdinalIgnoreCase) -ge 0) }); " +
            "do { $ids=@($owned.ProcessId); $children=@($all | Where-Object { $_.ProcessId -ne $PID -and $_.ParentProcessId -in $ids -and $_.ProcessId -notin $ids }); $owned+= $children } while($children.Count); " +
            "@($owned | Select-Object ProcessId,ParentProcessId,Name,CommandLine) | ConvertTo-Json -Compress";
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-Command", command }) start.ArgumentList.Add(argument);
        using var reader = RooIndustriesJobChild.Start(start);
        reader.Finish(RooIndustriesJobChild.ChildDeadline, "The fixture process inventory");
        if (reader.ExitCode != 0) throw new IOException(reader.Error);
        var json = reader.Output.Trim();
        if (json.Length == 0) return [];
        return JsonSerializer.Deserialize<Resident[]>(json.StartsWith('[') ? json : "[" + json + "]", new JsonSerializerOptions { PropertyNameCaseInsensitive = true })!;
    }
}
