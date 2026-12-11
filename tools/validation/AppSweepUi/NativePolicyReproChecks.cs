using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimization.ProcessOutput;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class NativePolicyReproChecks
{
    public static void RunProbe()
    {
        var dc = GetDC(IntPtr.Zero);
        if (dc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, dc);
        _ = D3DKMTGetProcessSchedulingPriorityClass(GetCurrentProcess(), out _);
        Console.WriteLine("ready");
        Console.Out.Flush();
        Thread.Sleep(TimeSpan.FromMinutes(3));
    }

    public static void RunNoPrivChild(string[] args)
    {
        RemovePrivilege("SeIncreaseBasePriorityPrivilege");
        Log("NOPRIV-CHILD", $"Elevated={PolicyRootSecurity.Elevated()} SeIncreaseBasePriorityPrivilege={QueryPrivilegeState("SeIncreaseBasePriorityPrivilege")}");
        if (args is ["stop-governor", var policyRoot, var exePath])
        {
            var store = new ProcessPolicyStore(policyRoot);
            store.SetPaused(true);
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exePath));
            var stopped = host.Run(CancellationToken.None, TimeSpan.Zero);
            Log("NOPRIV-CHILD", $"stop-governor state.Status={stopped.Status} instances={string.Join(",", stopped.Instances.Select(i => i.Process.ProcessId + ":" + i.Field + "=" + i.Status + "(" + i.Error + ")"))}");
            return;
        }
        if (args is ["apply-once", var pidText, var outDir, var field, var valueJson])
        {
            var pid = int.Parse(pidText, CultureInfo.InvariantCulture);
            Directory.CreateDirectory(outDir);
            var desired = new Dictionary<string, JsonElement>(StringComparer.Ordinal) { [field] = JsonDocument.Parse(valueJson).RootElement.Clone() };
            var engine = new ProcessControlEngine(id => id.ProcessId != pid);
            var previewPath = Path.Combine(outDir, "preview.json");
            var journalPath = Path.Combine(outDir, "journal.json");
            var preview = engine.Preview(pid, desired);
            OperationFiles.Write(previewPath, preview);
            var applied = engine.Apply(previewPath, OperationFiles.HashFile(previewPath), journalPath);
            var c = applied.Changes.Single();
            Log("NOPRIV-CHILD", $"apply-once field={field} desired={valueJson} journalStatus={applied.Status} changeStatus={c.Status} orig={c.Original.GetRawText()} obs={c.Observed?.GetRawText()} err={c.Error}");
            return;
        }
        throw new ArgumentException("Unknown --repro-nopriv mode.");
    }

    public static void RunProtectedHost(string previewPath, string reviewHash, string sessionRoot)
    {
        new ProtectedSessions(_ => false).Run(previewPath, reviewHash, sessionRoot, (sRoot, opId) =>
        {
            Process.Start(new ProcessStartInfo(Environment.ProcessPath!, $"--protected-watch \"{sRoot}\" {opId}") { UseShellExecute = false, CreateNoWindow = true });
        }, CancellationToken.None);
    }

    public static void RunWatcher(string sessionRoot, string operationId)
    {
        new ProtectedSessions(_ => false).Watch(sessionRoot, operationId);
    }

    public static void RunLauncher(string launcherDir)
    {
        var readyPath = Path.Combine(launcherDir, "launcher-ready.json");
        var launchPath = Path.Combine(launcherDir, "launch.json");
        var stopPath = Path.Combine(launcherDir, "stop.signal");
        File.WriteAllText(readyPath, JsonSerializer.Serialize(new { pid = Environment.ProcessId }));
        var children = new List<(int Pid, long Created)>();
        try
        {
            while (!File.Exists(stopPath))
            {
                if (File.Exists(launchPath))
                {
                    var text = File.ReadAllText(launchPath);
                    File.Delete(launchPath);
                    using var doc = JsonDocument.Parse(text);
                    var exe = doc.RootElement.GetProperty("exe").GetString()!;
                    var args = doc.RootElement.GetProperty("args").GetString()!;
                    var outFile = doc.RootElement.GetProperty("out").GetString()!;
                    using var child = Process.Start(new ProcessStartInfo(exe, args) { UseShellExecute = false, CreateNoWindow = true })!;
                    var created = child.StartTime.ToUniversalTime().ToFileTimeUtc();
                    children.Add((child.Id, created));
                    File.WriteAllText(outFile, JsonSerializer.Serialize(new { pid = child.Id }));
                }
                Thread.Sleep(50);
            }
        }
        finally
        {
            foreach (var (pid, created) in children)
            {
                try
                {
                    using var child = Process.GetProcessById(pid);
                    if (!child.HasExited && child.StartTime.ToUniversalTime().ToFileTimeUtc() == created)
                    {
                        child.Kill();
                        child.WaitForExit(5000);
                    }
                }
                catch (Exception error) when (error is ArgumentException or InvalidOperationException or Win32Exception) { Console.WriteLine("[CLEANUP] child: " + error.Message); }
            }
        }
    }

    public static async Task RunAsync(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-native-repro-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var markersToClean = new List<string>();
        var savedLiveGame = App.Live.GameStatusModel;
        var savedLiveGov = App.Live.GovernorStatusModel;
        var savedGov = App.Operations.Governor;
        var savedGovRead = App.Operations.GovernorRead;
        var savedRetry = App.Operations.RetryRestore;
        var savedSnapshot = App.Operations.ProcessSnapshot;
        var savedReads = App.Operations.ProcessReads;
        var savedReview = App.Operations.Review;
        var savedApplies = App.Operations.Applies;
        var savedRestores = App.Operations.Restores;
        var savedPointer = App.Operations.ProcessPointer;
        var initialPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        App.Live.GameStatusModel = new GameTuneSessionStatus { Status = "notFound", Restorable = false };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus { Status = "notFound", Restorable = false };
        try
        {
            Log("ENV", $"OS={Environment.OSVersion} Elevated={PolicyRootSecurity.Elevated()} SeIncreaseBasePriorityPrivilege={initialPriv}");
            var sectionFailures = new List<string>();
            async Task RunSection(string name, Func<Task> body)
            {
                try { await body(); }
                catch (Exception error)
                {
                    sectionFailures.Add(name + ": " + error.GetType().Name + ": " + error.Message);
                    Log(name + "-EXCEPTION", error.ToString());
                }
            }
            await RunSection("ROW1A", () => RunRow1AAsync(root, markersToClean));
            await RunSection("ROW1B", () => RunRow1BAsync(root, markersToClean));
            await RunSection("ROW1C", () => RunRow1CAsync(root));
            await RunSection("ROW1D", () => RunRow1DAsync(root, markersToClean));
            await RunSection("ROW2", () => RunRow2Async(root, markersToClean));
            await RunSection("ROW3A", () => RunRow3AAsync(root, markersToClean));
            await RunSection("ROW3B", () => RunRow3BAsync(root));
            await RunSection("ROW3C", () => RunRow3CAsync(root, markersToClean));
            await RunSection("ROW3D", () => RunRow3DAsync(root, markersToClean));
            await RunSection("ROW3E", () => RunRow3EAsync(root, markersToClean));
            await RunSection("ROW3F", () => RunRow3NoPrivAsync(root));
            Log("SUMMARY", sectionFailures.Count == 0 ? "All sections ran without unhandled exceptions." : "Section exceptions: " + string.Join(" | ", sectionFailures));
            check(sectionFailures.Count == 0, "Native policy repro matrix completed" + (sectionFailures.Count == 0 ? "" : " | " + string.Join(" ; ", sectionFailures)));
        }
        finally
        {
            if (initialPriv == "Enabled" || initialPriv == "Disabled")
                try { SetPrivilege("SeIncreaseBasePriorityPrivilege", initialPriv == "Enabled"); }
                catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
            App.Live.GameStatusModel = savedLiveGame;
            App.Live.GovernorStatusModel = savedLiveGov;
            App.Operations.Governor = savedGov;
            App.Operations.GovernorRead = savedGovRead;
            App.Operations.RetryRestore = savedRetry;
            App.Operations.ProcessSnapshot = savedSnapshot;
            App.Operations.ProcessReads = savedReads;
            App.Operations.Review = savedReview;
            App.Operations.Applies = savedApplies;
            App.Operations.Restores = savedRestores;
            App.Operations.ProcessPointer = savedPointer;
            foreach (var markerRoot in markersToClean) ClearMarkers(markerRoot);
            DeleteDirectoryWithRetry(root);
        }
    }

    private static async Task RunRow1AAsync(string root, List<string> markers)
    {
        Log("ROW1A", "Governor partial stop with Access Denied on 1 of 2 disposable fixtures");
        var caseRoot = Path.Combine(root, "row1a");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-1a.exe");
        markers.Add(policyRoot);
        Process? procA = null, procB = null;
        DaclGuard? daclA = null;
        try
        {
            procA = StartProbe(exe);
            procB = StartProbe(exe);
            SetControls(procA, ProcessPriorityClass.AboveNormal, 1, 1);
            SetControls(procB, ProcessPriorityClass.AboveNormal, 1, 1);
            Log("ROW1A", $"Initial procA({procA.Id})={ReadControls(procA)} procB({procB.Id})={ReadControls(procB)}");

            var store = new ProcessPolicyStore(policyRoot);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Row1A rule", Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                Controls = new() { ["cpuPriority"] = V("BelowNormal"), ["ioPriority"] = V(0), ["gpuPriority"] = V(0) },
                CpuSelection = null,
            };
            store.Save(rule);
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe));
            var applied = host.Tick();
            Log("ROW1A", $"After Tick: procA={ReadControls(procA)} procB={ReadControls(procB)} activeInstances={applied.Instances.Count(i => i.Status == "active")}");

            daclA = DaclGuard.DenySetInformation(procA.Handle);
            string openCheck;
            try { using var t = new ProcessTarget(procA.Id, ["cpuPriority"]); openCheck = "unexpectedly opened"; }
            catch (Exception error) { openCheck = error.GetType().Name + ": " + error.Message; }
            Log("ROW1A", "Direct ProcessTarget write-open on blocked procA: " + openCheck);

            store.SetPaused(true);
            var stopped = host.Stop();
            var instA = stopped.Instances.Where(i => i.Process.ProcessId == procA.Id).ToArray();
            var instB = stopped.Instances.Where(i => i.Process.ProcessId == procB.Id).ToArray();
            var ownedA = store.OwnedControls(instA[0].Process);
            Log("ROW1A", $"After Stop: state.Status={stopped.Status} procA={ReadControls(procA)} procB={ReadControls(procB)} ownedA=[{string.Join(",", ownedA)}]");
            foreach (var item in instA) Log("ROW1A", $"  procA instance field={item.Field} status={item.Status} errorKind={item.ErrorKind} error={item.Error}");
            foreach (var item in instB) Log("ROW1A", $"  procB instance field={item.Field} status={item.Status} errorKind={item.ErrorKind} error={item.Error}");

            App.Operations.GovernorRead = () => Task.FromResult(GovernorProbe.Read(policyRoot));
            App.Operations.RetryRestore = () => Task.Run(() => new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe)).Run(CancellationToken.None, TimeSpan.Zero));
            var vm = new ProcessControlsViewModel();
            await vm.RefreshRulesCommand.ExecuteAsync(null);
            var undo = new RestoreLogsViewModel();
            await undo.InitializeAsync();
            var undoRow = undo.RestoreRows.Single(r => r.Label == "Automatic app rules");
            Log("ROW1A", $"UI after partial stop: State={vm.GovernorState} Headline={vm.GovernorHeadline} Detail={vm.GovernorDetail} RetryAvailable={vm.RetryAvailable} CanRetryRestore={vm.CanRetryRestore} CanPause={vm.CanPauseGovernor}");
            Log("ROW1A", $"UI Undo row: {undoRow.Value} ({undoRow.State}) | RulesRows={string.Join(" || ", vm.GovernorRules.Select(r => r.Observed.Replace("\n", " | ")))}");

            daclA.Dispose();
            daclA = null;
            Log("ROW1A", "Lifted DACL block on procA");

            var repoRoot = Environment.GetEnvironmentVariable("ROO_REPRO_REPO_ROOT");
            var hostDir = Environment.GetEnvironmentVariable("ROO_REPRO_HOST_DIR");
            if (!string.IsNullOrEmpty(repoRoot) && !string.IsNullOrEmpty(hostDir))
            {
                var psOut = RunPowerShell(Path.Combine(repoRoot, "backend", "scripts", "Invoke-ProcessPolicyWorker.ps1"),
                    "-Action", "Pause", "-PolicyRoot", policyRoot, "-HostDirectory", hostDir, "-ConfirmApply");
                Log("ROW1A", $"Second Pause via Invoke-ProcessPolicyWorker.ps1 exit={psOut.Exit}: procA={ReadControls(procA)} stateStatus={OperationFiles.Read<PolicyHostState>(store.StatePath).Status}");
                var psRemove = RunPowerShell(Path.Combine(repoRoot, "backend", "scripts", "Invoke-ProcessPolicyWorker.ps1"),
                    "-Action", "Remove", "-PolicyRoot", policyRoot, "-HostDirectory", hostDir, "-ConfirmApply");
                Log("ROW1A", $"Remove via Invoke-ProcessPolicyWorker.ps1 exit={psRemove.Exit}: procA={ReadControls(procA)} stateStatus={OperationFiles.Read<PolicyHostState>(store.StatePath).Status}");
            }

            await vm.RetryRestoreCommand.ExecuteAsync(null);
            var afterRetry = OperationFiles.Read<PolicyHostState>(store.StatePath);
            Log("ROW1A", $"After UI Put settings back (RetryRestoreCommand): vm.Status={vm.Status} vm.Detail={vm.Detail} vm.RetryAvailable={vm.RetryAvailable} state.Status={afterRetry.Status} procA={ReadControls(procA)}");
            foreach (var item in afterRetry.Instances.Where(i => i.Process.ProcessId == procA.Id))
                Log("ROW1A", $"  procA post-retry field={item.Field} status={item.Status} errorKind={item.ErrorKind} error={item.Error}");

            store.SetPaused(false);
            var host2 = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe));
            host2.Tick();
            daclA = DaclGuard.DenySetInformation(procA.Handle);
            host2.Stop();
            daclA.Dispose();
            daclA = null;
            store.Save(rule with { Enabled = false });
            var nextStart = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe)).Tick();
            Log("ROW1A", $"Restore at next start (rule disabled, fresh host Tick): procA={ReadControls(procA)} openInstances={nextStart.Instances.Count(i => i.Status is not ("restored" or "expired"))}");
        }
        finally
        {
            daclA?.Dispose();
            StopProc(procA);
            StopProc(procB);
        }
    }

    private static async Task RunRow1BAsync(string root, List<string> markers)
    {
        Log("ROW1B", "Governor partial stop with Realtime CPU original clamped on restore when SeIncreaseBasePriorityPrivilege is removed from worker token, then elevated retry");
        var caseRoot = Path.Combine(root, "row1b");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var exe = CopyPing(caseRoot, "roo-repro-1b.exe");
        markers.Add(policyRoot);
        Process? procC = null, procD = null;
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        try
        {
            procC = StartPing(exe);
            procD = StartPing(exe);
            SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
            procC.PriorityClass = ProcessPriorityClass.RealTime;
            procD.PriorityClass = ProcessPriorityClass.Normal;
            procC.Refresh();
            procD.Refresh();
            Log("ROW1B", $"Initial procC({procC.Id})={procC.PriorityClass} procD({procD.Id})={procD.PriorityClass}");

            var store = new ProcessPolicyStore(policyRoot);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Row1B rule", Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                Controls = new() { ["cpuPriority"] = V("BelowNormal") },
                CpuSelection = null,
            };
            store.Save(rule);
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe));
            var applied = host.Tick();
            procC.Refresh();
            procD.Refresh();
            Log("ROW1B", $"After Tick: procC={procC.PriorityClass} procD={procD.PriorityClass} active={applied.Instances.Count(i => i.Status == "active")}");

            var childStop = RunChild("--repro-nopriv", "stop-governor", policyRoot, exe);
            Log("ROW1B", $"No-priv Stop child exit={childStop.Exit}: {childStop.Output.Trim().Replace("\r", "").Replace("\n", " | ")}");
            procC.Refresh();
            procD.Refresh();
            var stopped = OperationFiles.Read<PolicyHostState>(store.StatePath);
            var instC = stopped.Instances.Single(i => i.Process.ProcessId == procC.Id);
            var instD = stopped.Instances.Single(i => i.Process.ProcessId == procD.Id);
            var journalC1 = OperationFiles.Read<ProcessControlJournal>(instC.JournalPath);
            Log("ROW1B", $"After first Stop (no-priv child): state.Status={stopped.Status} procC={procC.PriorityClass} procD={procD.PriorityClass}");
            Log("ROW1B", $"  procC inst status={instC.Status} errorKind={instC.ErrorKind} error={instC.Error} | journal status={journalC1.Status} changeStatus={journalC1.Changes[0].Status} original={journalC1.Changes[0].Original.GetRawText()} observed={journalC1.Changes[0].Observed?.GetRawText()} changeError={journalC1.Changes[0].Error}");
            Log("ROW1B", $"  procD inst status={instD.Status} errorKind={instD.ErrorKind} error={instD.Error}");

            SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
            App.Operations.GovernorRead = () => Task.FromResult(GovernorProbe.Read(policyRoot));
            App.Operations.RetryRestore = () => Task.Run(() => new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe)).Run(CancellationToken.None, TimeSpan.Zero));
            var vm = new ProcessControlsViewModel();
            await vm.RefreshRulesCommand.ExecuteAsync(null);
            Log("ROW1B", $"UI before retry: State={vm.GovernorState} Detail={vm.GovernorDetail} RetryAvailable={vm.RetryAvailable}");
            await vm.RetryRestoreCommand.ExecuteAsync(null);
            procC.Refresh();
            var afterRetry = OperationFiles.Read<PolicyHostState>(store.StatePath);
            var instC2 = afterRetry.Instances.Single(i => i.Process.ProcessId == procC.Id);
            var journalC2 = OperationFiles.Read<ProcessControlJournal>(instC2.JournalPath);
            Log("ROW1B", $"After elevated UI retry (priv ENABLED): procC={procC.PriorityClass} (expected RealTime) state.Status={afterRetry.Status} vm.Status={vm.Status} vm.Detail={vm.Detail} vm.RetryAvailable={vm.RetryAvailable}");
            Log("ROW1B", $"  procC inst status={instC2.Status} errorKind={instC2.ErrorKind} error={instC2.Error} | journal status={journalC2.Status} changeStatus={journalC2.Changes[0].Status} original={journalC2.Changes[0].Original.GetRawText()} observed={journalC2.Changes[0].Observed?.GetRawText()} changeError={journalC2.Changes[0].Error}");
        }
        finally
        {
            if (prevPriv == "Enabled" || prevPriv == "Disabled")
                try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
                catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
            StopProc(procC);
            StopProc(procD);
        }
    }

    private static async Task RunRow1CAsync(string root)
    {
        Log("ROW1C", "Apply-once partial restore via ProcessControlsViewModel (Access Denied + Realtime clamp)");
        var caseRoot = Path.Combine(root, "row1c");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-1c.exe");
        Process? procE = null, procF = null;
        DaclGuard? daclE = null;
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        try
        {
            procE = StartProbe(exe);
            SetControls(procE, ProcessPriorityClass.AboveNormal, 1, 1);
            var engineE = new ProcessControlEngine(id => id.ProcessId != procE.Id);
            WireApplyOnceUi(Path.Combine(caseRoot, "e"), procE, engineE);
            var pageE = new ProcessControlsViewModel();
            pageE.SelectedProcess = new CpuProcessChoice(procE.Id, "Fixture E");
            await WaitReadTaskAsync(pageE);
            SelectOption(pageE, "cpuPriority", "BelowNormal");
            SelectOption(pageE, "ioPriority", 0);
            SelectOption(pageE, "gpuPriority", 0);
            await pageE.PreviewCommand.ExecuteAsync(null);
            await pageE.ApplyCommand.ExecuteAsync(null);
            Log("ROW1C", $"Apply-once E applied: procE={ReadControls(procE)} CanRestore={pageE.CanRestore} Status={pageE.Status}");

            daclE = DaclGuard.DenySetInformation(procE.Handle);
            await pageE.RestoreCommand.ExecuteAsync(null);
            Log("ROW1C", $"Apply-once E blocked Undo: procE={ReadControls(procE)} CanRestore={pageE.CanRestore} PointerSet={App.Operations.ProcessPointer is not null} Status={pageE.Status} Detail={pageE.Detail}");

            daclE.Dispose();
            daclE = null;
            await pageE.RestoreCommand.ExecuteAsync(null);
            Log("ROW1C", $"Apply-once E retry Undo: procE={ReadControls(procE)} CanRestore={pageE.CanRestore} PointerSet={App.Operations.ProcessPointer is not null} Status={pageE.Status} Detail={pageE.Detail}");

            procF = StartProbe(exe);
            SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
            procF.PriorityClass = ProcessPriorityClass.RealTime;
            Oracle.SetMemory(procF.Handle, 5);
            procF.Refresh();
            var engineF = new ProcessControlEngine(id => id.ProcessId != procF.Id);
            WireApplyOnceUi(Path.Combine(caseRoot, "f"), procF, engineF);
            var pageF = new ProcessControlsViewModel();
            pageF.SelectedProcess = new CpuProcessChoice(procF.Id, "Fixture F");
            await WaitReadTaskAsync(pageF);
            SelectOption(pageF, "cpuPriority", "BelowNormal");
            SelectOption(pageF, "memoryPriority", 3);
            await pageF.PreviewCommand.ExecuteAsync(null);
            await pageF.ApplyCommand.ExecuteAsync(null);
            procF.Refresh();
            Log("ROW1C", $"Apply-once F applied: cpu={procF.PriorityClass} mem={Oracle.Memory(procF.Handle)} CanRestore={pageF.CanRestore}");

            SetPrivilege("SeIncreaseBasePriorityPrivilege", false);
            await pageF.RestoreCommand.ExecuteAsync(null);
            procF.Refresh();
            var jF1 = App.Operations.ProcessPointer is not null ? OperationFiles.Read<ProcessControlJournal>(App.Operations.ProcessPointer) : null;
            Log("ROW1C", $"Apply-once F first Undo (priv disabled): cpu={procF.PriorityClass} mem={Oracle.Memory(procF.Handle)} CanRestore={pageF.CanRestore} Status={pageF.Status} Detail={pageF.Detail.Replace("\n", " | ")} journalStatus={jF1?.Status}");

            SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
            await pageF.RestoreCommand.ExecuteAsync(null);
            procF.Refresh();
            var jF2 = App.Operations.ProcessPointer is not null ? OperationFiles.Read<ProcessControlJournal>(App.Operations.ProcessPointer) : null;
            Log("ROW1C", $"Apply-once F retry Undo (priv RE-ENABLED): cpu={procF.PriorityClass} mem={Oracle.Memory(procF.Handle)} CanRestore={pageF.CanRestore} Status={pageF.Status} Detail={pageF.Detail.Replace("\n", " | ")} journalStatus={jF2?.Status}");
        }
        finally
        {
            if (prevPriv == "Enabled" || prevPriv == "Disabled")
                try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
                catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
            daclE?.Dispose();
            StopProc(procE);
            StopProc(procF);
        }
    }

    private static Task RunRow1DAsync(string root, List<string> markers)
    {
        Log("ROW1D", "ProtectedSessions partial stop (Release + Recover) with Access Denied on 1 of 2 game fixtures");
        var caseRoot = Path.Combine(root, "row1d");
        var opsRoot = Path.Combine(caseRoot, "operations");
        var launcherDir = Path.Combine(caseRoot, "launcher");
        var gameExe = CopyPing(caseRoot, "roo-repro-1d-game.exe");
        Directory.CreateDirectory(launcherDir);
        markers.Add(opsRoot);
        Process? launcher = null, game1 = null, game2 = null, worker = null;
        DaclGuard? dacl1 = null;
        try
        {
            OperationsFolder.Secure(opsRoot);
            var sessionDir = Path.Combine(opsRoot, "game-session-" + Guid.NewGuid().ToString("N"), "session");
            Directory.CreateDirectory(sessionDir);
            launcher = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, $"--repro-launcher \"{launcherDir}\"") { UseShellExecute = false, CreateNoWindow = true })!;
            WaitUntil(() => File.Exists(Path.Combine(launcherDir, "launcher-ready.json")), 10000, "launcher ready");

            var sessions = new ProtectedSessions(_ => false);
            var desired = new Dictionary<string, JsonElement> { ["priorityBoost"] = V(false) };
            var preview = sessions.Preview(launcher.Id, gameExe, desired, true);
            var previewPath = Path.Combine(caseRoot, "preview.json");
            OperationFiles.Write(previewPath, preview);
            var hash = OperationFiles.HashFile(previewPath);

            worker = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, $"--protected-run \"{previewPath}\" {hash} \"{sessionDir}\"") { UseShellExecute = false, CreateNoWindow = true })!;
            WaitUntil(() => File.Exists(Path.Combine(sessionDir, "session.json")) && sessions.Status(sessionDir).State?.Status == "armed", 15000, "session armed");

            game1 = LaunchUnder(launcherDir, gameExe, "-n 400 127.0.0.1", Path.Combine(launcherDir, "g1.json"));
            game2 = LaunchUnder(launcherDir, gameExe, "-n 400 127.0.0.1", Path.Combine(launcherDir, "g2.json"));
            WaitUntil(() =>
            {
                var st = sessions.Status(sessionDir).State;
                return st is not null && st.Games.Count == 2 && st.Status == "active";
            }, 15000, "both games active");
            Log("ROW1D", $"Both games active: game1({game1.Id}) boost={Oracle.Boost(game1.Handle)} game2({game2.Id}) boost={Oracle.Boost(game2.Handle)}");

            dacl1 = DaclGuard.DenySetInformation(game1.Handle);
            sessions.Command(sessionDir, "stop");
            WaitUntil(() => worker.HasExited && File.Exists(Path.Combine(sessionDir, "recovery-result.json")), 20000, "worker and watcher exit after partial stop");
            var afterStop = sessions.Status(sessionDir);
            Log("ROW1D", $"After partial Stop: status={afterStop.State?.Status} hostRunning={afterStop.HostRunning} restored={afterStop.Restored} game1Boost={Oracle.Boost(game1.Handle)} game2Boost={Oracle.Boost(game2.Handle)} errors={string.Join(" ; ", afterStop.State?.Errors ?? [])}");
            foreach (var g in afterStop.State?.Games ?? [])
                foreach (var f in g.Fields)
                    Log("ROW1D", $"  game({g.Identity.ProcessId}) field={f.Name} status={f.Status} error={f.Error}");

            dacl1.Dispose();
            dacl1 = null;
            var recovered = sessions.Recover(sessionDir, preview.OperationId);
            var afterRecover = sessions.Status(sessionDir);
            Log("ROW1D", $"After Recover (block lifted): status={recovered.Status} restored={afterRecover.Restored} game1Boost={Oracle.Boost(game1.Handle)} game2Boost={Oracle.Boost(game2.Handle)}");
            foreach (var g in recovered.Games)
                foreach (var f in g.Fields)
                    Log("ROW1D", $"  post-recover game({g.Identity.ProcessId}) field={f.Name} status={f.Status} error={f.Error}");
        }
        finally
        {
            dacl1?.Dispose();
            try { File.WriteAllText(Path.Combine(launcherDir, "stop.signal"), ""); }
            catch (IOException error) { Log("CLEANUP", "stop signal: " + error.Message); }
            StopProc(game1);
            StopProc(game2);
            StopProc(launcher);
            StopProc(worker);
        }
        return Task.CompletedTask;
    }

    private static Task RunRow2Async(string root, List<string> markers)
    {
        Log("ROW2", "Reused PID tests across Governor, Apply-once, ProtectedSessions, GovernorClaims, and ProcessStop");
        var caseRoot = Path.Combine(root, "row2");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var opsRoot = Path.Combine(caseRoot, "operations");
        var origExe = CopyPing(caseRoot, "roo-repro-pid-same.exe");
        var otherExe = CopyPing(caseRoot, "roo-repro-pid-other.exe");
        markers.Add(policyRoot);
        markers.Add(opsRoot);

        int totalReuseTrials = 0, totalReuseHits = 0, totalSpawnAttempts = 0;

        Process? ReuseAnyPid(string exeToSpawn, HashSet<int> targetPids, out int attempts)
        {
            totalReuseTrials++;
            attempts = 0;
            const int maxAttempts = 1500;
            const int waveSize = 48;
            while (attempts < maxAttempts)
            {
                var wave = new List<Process>(waveSize);
                try
                {
                    for (var i = 0; i < waveSize && attempts < maxAttempts; i++)
                    {
                        attempts++;
                        totalSpawnAttempts++;
                        var candidate = StartPing(exeToSpawn);
                        if (targetPids.Contains(candidate.Id))
                        {
                            totalReuseHits++;
                            return candidate;
                        }
                        wave.Add(candidate);
                    }
                }
                finally
                {
                    foreach (var p in wave) StopProc(p);
                }
            }
            return null;
        }

        Process? ReusePid(string exeToSpawn, int targetPid, out int attempts)
            => ReuseAnyPid(exeToSpawn, [targetPid], out attempts);

        Process? pOrig = null, pNew = null;
        DaclGuard? daclNew = null;
        try
        {
            pOrig = StartPing(origExe);
            SetCpuIo(pOrig, ProcessPriorityClass.Normal, 2);
            var store = new ProcessPolicyStore(policyRoot);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Row2 rule", Enabled = true, MatchMode = "path", ExecutablePath = origExe, ExecutableHash = null,
                Controls = new() { ["cpuPriority"] = V("BelowNormal"), ["ioPriority"] = V(1), ["memoryPriority"] = V(3) },
                CpuSelection = null,
            };
            store.Save(rule);
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, origExe));
            var st1 = host.Tick();
            var origPid = pOrig.Id;
            var origCreated = st1.Instances.First(i => i.Process.ProcessId == origPid).Process.CreationTimeFileTimeUtc;
            Log("ROW2-A", $"Applied to orig({origPid}, created={origCreated}): {ReadCpuIoMem(pOrig)}");

            StopProc(pOrig);
            pOrig = null;
            pNew = ReusePid(otherExe, origPid, out var attemptsA);
            Log("ROW2-A", $"Different-exe PID reuse for {origPid}: hit={pNew is not null} attempts={attemptsA}");
            if (pNew is not null)
            {
                SetCpuIo(pNew, ProcessPriorityClass.AboveNormal, 0);
                Oracle.SetMemory(pNew.Handle, 5);
                var stoppedA = host.Stop();
                var statusesA = stoppedA.Instances.Where(i => i.Process.ProcessId == origPid).Select(i => i.Field + "=" + i.Status).ToArray();
                Log("ROW2-A", $"After Stop on different-exe reused PID: pNew({pNew.Id})={ReadCpuIoMem(pNew)} alive={!pNew.HasExited} origInstances={string.Join(",", statusesA)}");
                StopProc(pNew);
                pNew = null;
            }

            pOrig = StartPing(origExe);
            SetCpuIo(pOrig, ProcessPriorityClass.Normal, 2);
            Oracle.SetMemory(pOrig.Handle, 5);
            var hostB = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, origExe));
            var stB = hostB.Tick();
            var origPidB = pOrig.Id;
            var origCreatedB = stB.Instances.First(i => i.Process.ProcessId == origPidB && i.Status == "active").Process.CreationTimeFileTimeUtc;

            var onceRoot = Path.Combine(caseRoot, "once");
            var engineOnce = new ProcessControlEngine(id => id.ProcessId != origPidB);
            var previewOnce = engineOnce.Preview(origPidB, new() { ["priorityBoost"] = V(false) });
            var oncePreviewPath = Path.Combine(onceRoot, "preview.json");
            var onceJournalPath = Path.Combine(onceRoot, "journal.json");
            OperationFiles.Write(oncePreviewPath, previewOnce);
            engineOnce.Apply(oncePreviewPath, OperationFiles.HashFile(oncePreviewPath), onceJournalPath);
            Log("ROW2-B", $"Applied governor + Apply-once to same-exe orig({origPidB}, created={origCreatedB}): {ReadCpuIoMem(pOrig)} boost={Oracle.Boost(pOrig.Handle)}");

            StopProc(pOrig);
            pOrig = null;
            pNew = ReusePid(origExe, origPidB, out var attemptsB);
            Log("ROW2-B", $"Same-exe same-path PID reuse for {origPidB}: hit={pNew is not null} attempts={attemptsB}");
            if (pNew is not null)
            {
                SetCpuIo(pNew, ProcessPriorityClass.AboveNormal, 0);
                Oracle.SetMemory(pNew.Handle, 2);
                Oracle.SetBoost(pNew.Handle, false);
                var newCreatedB = new ProcessTarget(pNew.Id).Identity().CreationTimeFileTimeUtc;
                Log("ROW2-B", $"New same-exe proc({pNew.Id}, created={newCreatedB}): {ReadCpuIoMem(pNew)} boost={Oracle.Boost(pNew.Handle)}");

                var stopCheck = ProcessStop.Open(origPidB, long.Parse(origCreatedB, CultureInfo.InvariantCulture), 1, origExe, out var stopHandle, out var stopErr);
                stopHandle?.Dispose();
                Log("ROW2-B", $"ProcessStop.Open(old identity on reused PID): result={stopCheck} err={stopErr} alive={!pNew.HasExited}");

                var stoppedB = hostB.Stop();
                var origInstB = stoppedB.Instances.Where(i => i.Process.ProcessId == origPidB && i.Process.CreationTimeFileTimeUtc == origCreatedB).Select(i => i.Field + "=" + i.Status).ToArray();
                Log("ROW2-B", $"After Governor Stop on same-exe reused PID: pNew={ReadCpuIoMem(pNew)} origInstances={string.Join(",", origInstB)}");

                var onceRestore = engineOnce.RestoreApplyOnce(onceJournalPath, caseRoot, null);
                Log("ROW2-B", $"After Apply-once RestoreApplyOnce on same-exe reused PID: status={onceRestore.Status} pNewBoost={Oracle.Boost(pNew.Handle)} pNew={ReadCpuIoMem(pNew)}");

                var hostEnforce = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, origExe));
                var stEnforce = hostEnforce.Tick();
                var newInsts = stEnforce.Instances.Where(i => i.Process.ProcessId == origPidB && i.Process.CreationTimeFileTimeUtc == newCreatedB).ToArray();
                Log("ROW2-B", $"After Governor Tick (rule enabled) on same-exe reused PID: pNew={ReadCpuIoMem(pNew)} newInstances={newInsts.Length}");
                var stopEnforce = hostEnforce.Stop();
                Log("ROW2-B", $"After Governor Stop of new same-exe instance: pNew={ReadCpuIoMem(pNew)} (expected AboveNormal/0/2, NOT orig's Normal/2/5)");

                var claimRoot = Path.Combine(caseRoot, "claims-check");
                var claimPolicyRoot = Path.Combine(claimRoot, "process-rules");
                markers.Add(claimPolicyRoot);
                var claimStore = new ProcessPolicyStore(claimPolicyRoot);
                var backupWithStart = Path.Combine(claimRoot, "settings", "backup-with-start.json");
                var pointerPath = Path.Combine(claimRoot, "settings", "process-profile-recovery.json");
                var bid1 = Guid.NewGuid().ToString("N");
                OperationFiles.Write(backupWithStart, new
                {
                    actionId = "performance.applyProfile", backupId = bid1, dryRun = false,
                    snapshots = new[]
                    {
                        new
                        {
                            processId = origPidB, processName = Path.GetFileNameWithoutExtension(origExe), executablePath = origExe,
                            processStartTimeUtc = DateTime.FromFileTimeUtc(long.Parse(origCreatedB, CultureInfo.InvariantCulture)).ToString("o"),
                            originalPriorityClass = "Normal", originalIoPriority = "Normal",
                        },
                    },
                });
                OperationFiles.Write(pointerPath, new { path = backupWithStart, id = bid1 });
                var claimRule = new SavedProcessRule
                {
                    SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                    Name = "Claim check rule", Enabled = true, MatchMode = "path", ExecutablePath = origExe, ExecutableHash = null,
                    Controls = new() { ["cpuPriority"] = V("BelowNormal"), ["ioPriority"] = V(1) }, CpuSelection = null,
                };
                string withStartRes;
                try { claimStore.Save(claimRule); claimStore.Delete(claimRule.RuleId); withStartRes = "ALLOWED (ignored old process)"; }
                catch (Exception error) { withStartRes = "REFUSED: " + error.Message; }
                Log("ROW2-CLAIMS", $"GovernorClaims with processStartTimeUtc on reused PID: {withStartRes}");

                var backupNoStart = Path.Combine(claimRoot, "settings", "backup-no-start.json");
                var bid2 = Guid.NewGuid().ToString("N");
                OperationFiles.Write(backupNoStart, new
                {
                    actionId = "performance.applyProfile", backupId = bid2, dryRun = false,
                    snapshots = new[]
                    {
                        new
                        {
                            processId = origPidB, processName = Path.GetFileNameWithoutExtension(origExe), executablePath = origExe,
                            startTimeUtc = DateTime.FromFileTimeUtc(long.Parse(origCreatedB, CultureInfo.InvariantCulture)).ToString("o"),
                            originalPriorityClass = "Normal", proposedPriorityClass = "BelowNormal", originalIoPriority = "Normal",
                        },
                    },
                });
                OperationFiles.Write(pointerPath, new { path = backupNoStart, id = bid2 });
                string noStartRes;
                try { claimStore.Save(claimRule); claimStore.Delete(claimRule.RuleId); noStartRes = "ALLOWED"; }
                catch (Exception error) { noStartRes = "REFUSED (treated reused PID as original): " + error.Message; }
                Log("ROW2-CLAIMS", $"GovernorClaims without processStartTimeUtc (only startTimeUtc) on reused PID: {noStartRes}");

                var ownChangeRoot = Path.Combine(claimRoot, "own-change");
                var engineOwn = new ProcessControlEngine(id => id.ProcessId != pNew.Id);
                pNew.PriorityClass = ProcessPriorityClass.AboveNormal;
                var ocPreview = Path.Combine(ownChangeRoot, "preview.json");
                var ocJournal = Path.Combine(ownChangeRoot, "journal.json");
                OperationFiles.Write(ocPreview, engineOwn.Preview(pNew.Id, new() { ["cpuPriority"] = V("High") }));
                engineOwn.Apply(ocPreview, OperationFiles.HashFile(ocPreview), ocJournal);
                pNew.PriorityClass = ProcessPriorityClass.BelowNormal;
                var ocRestored = engineOwn.RestoreApplyOnce(ocJournal, claimRoot, null);
                pNew.Refresh();
                Log("ROW2-CLAIMS", $"RestoreApplyOnce OwnChange with legacy snapshot missing processStartTimeUtc on reused PID: pNewAfter={pNew.PriorityClass} changeStatus={ocRestored.Changes[0].Status} (expected BelowNormal/leftAsSet, overwritten to AboveNormal if SameInstance matched reused PID)");

                var onceDeniedRoot = Path.Combine(caseRoot, "once-denied");
                var deniedJournals = new Dictionary<int, string>();
                var deniedPool = new List<Process>();
                try
                {
                    for (var i = 0; i < 16; i++)
                    {
                        var p = StartPing(origExe);
                        deniedPool.Add(p);
                        p.PriorityClass = ProcessPriorityClass.AboveNormal;
                        p.Refresh();
                        var dir = Path.Combine(onceDeniedRoot, "p" + i);
                        var prevPath = Path.Combine(dir, "preview.json");
                        var jPath = Path.Combine(dir, "journal.json");
                        var eng = new ProcessControlEngine(id => id.ProcessId != p.Id);
                        OperationFiles.Write(prevPath, eng.Preview(p.Id, new() { ["cpuPriority"] = V("BelowNormal") }));
                        var appliedDenied = eng.Apply(prevPath, OperationFiles.HashFile(prevPath), jPath);
                        if (appliedDenied.Status != "applied" || appliedDenied.Changes[0].Status != "applied")
                            throw new InvalidOperationException("Unexpected denied-pool journal state: " + appliedDenied.Status + "/" + appliedDenied.Changes[0].Status);
                        deniedJournals[p.Id] = jPath;
                    }
                }
                finally
                {
                    foreach (var p in deniedPool) StopProc(p);
                }
                var pNewDenied = ReuseAnyPid(otherExe, deniedJournals.Keys.ToHashSet(), out var attemptsDenied);
                Log("ROW2-DENIED", $"PID reuse for denied Apply-once check (pool=16): hit={pNewDenied is not null} pid={pNewDenied?.Id} attempts={attemptsDenied}");
                if (pNewDenied is not null)
                {
                    try
                    {
                        daclNew = DaclGuard.DenySetInformation(pNewDenied.Handle);
                        string directOpen;
                        try { using var t = new ProcessTarget(pNewDenied.Id, ["cpuPriority"]); directOpen = "unexpectedly opened"; }
                        catch (Exception error) { directOpen = error.GetType().Name + ": " + error.Message; }
                        Log("ROW2-DENIED", $"Direct ProcessTarget write-open on denied reused PID {pNewDenied.Id} (alive={!pNewDenied.HasExited}): {directOpen}");
                        var engineDenied = new ProcessControlEngine(id => id.ProcessId != pNewDenied.Id);
                        string deniedRestoreRes;
                        try
                        {
                            var res = engineDenied.RestoreApplyOnce(deniedJournals[pNewDenied.Id], caseRoot, null);
                            deniedRestoreRes = "status=" + res.Status;
                        }
                        catch (Exception error) { deniedRestoreRes = "THREW " + error.GetType().Name + ": " + error.Message; }
                        Log("ROW2-DENIED", $"RestoreApplyOnce when reused PID denies PROCESS_SET_INFORMATION: {deniedRestoreRes}");
                    }
                    finally
                    {
                        daclNew?.Dispose();
                        daclNew = null;
                        StopProc(pNewDenied);
                    }
                }

                StopProc(pNew);
                pNew = null;
            }

            RunRow2ProtectedSession(caseRoot, opsRoot, origExe, otherExe, ReuseAnyPid, false);
            RunRow2ProtectedSession(caseRoot, opsRoot, origExe, otherExe, ReuseAnyPid, true);
            Log("ROW2-SUMMARY", $"PID reuse summary: hits={totalReuseHits}/{totalReuseTrials} totalSpawns={totalSpawnAttempts}");
        }
        finally
        {
            daclNew?.Dispose();
            StopProc(pOrig);
            StopProc(pNew);
        }
        return Task.CompletedTask;
    }

    private delegate Process? ReusePoolDelegate(string exe, HashSet<int> targetPids, out int attempts);

    private static void RunRow2ProtectedSession(string caseRoot, string opsRoot, string gameExe, string otherExe, ReusePoolDelegate reuseAny, bool denyReused)
    {
        var tag = denyReused ? "ROW2-PS-DENIED" : "ROW2-PS";
        var subDir = Path.Combine(caseRoot, denyReused ? "ps-denied" : "ps-normal");
        var launcherDir = Path.Combine(subDir, "launcher");
        Directory.CreateDirectory(launcherDir);
        Process? launcher = null, worker = null, reused = null;
        var games = new List<Process>();
        DaclGuard? daclReused = null;
        try
        {
            OperationsFolder.Secure(opsRoot);
            var sessionDir = Path.Combine(opsRoot, "game-session-" + Guid.NewGuid().ToString("N"), "session");
            Directory.CreateDirectory(sessionDir);
            launcher = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, $"--repro-launcher \"{launcherDir}\"") { UseShellExecute = false, CreateNoWindow = true })!;
            WaitUntil(() => File.Exists(Path.Combine(launcherDir, "launcher-ready.json")), 10000, "ps launcher ready");

            var sessions = new ProtectedSessions(_ => false);
            var preview = sessions.Preview(launcher.Id, gameExe, new() { ["priorityBoost"] = V(false) }, true);
            var previewPath = Path.Combine(subDir, "ps-preview.json");
            OperationFiles.Write(previewPath, preview);
            var hash = OperationFiles.HashFile(previewPath);
            worker = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, $"--protected-run \"{previewPath}\" {hash} \"{sessionDir}\"") { UseShellExecute = false, CreateNoWindow = true })!;
            WaitUntil(() => File.Exists(Path.Combine(sessionDir, "session.json")) && sessions.Status(sessionDir).State?.Status == "armed", 15000, "ps session armed");

            const int poolCount = 12;
            var gamePids = new HashSet<int>();
            for (var i = 0; i < poolCount; i++)
            {
                var g = LaunchUnder(launcherDir, gameExe, "-n 400 127.0.0.1", Path.Combine(launcherDir, $"g-{i}.json"));
                games.Add(g);
                gamePids.Add(g.Id);
            }
            WaitUntil(() =>
            {
                var st = sessions.Status(sessionDir).State;
                return st is not null && st.Games.Count == poolCount && st.Status == "active";
            }, 25000, "all pool games active");
            Log(tag, $"ProtectedSession active on {poolCount} games");
            foreach (var g in games) StopProc(g);
            games.Clear();

            reused = reuseAny(denyReused ? otherExe : gameExe, gamePids, out var attempts);
            Log(tag, $"ProtectedSession PID reuse (pool={poolCount}, denyReused={denyReused}): hit={reused is not null} pid={reused?.Id} attempts={attempts}");
            if (reused is not null)
            {
                Oracle.SetBoost(reused.Handle, false);
                var before = Oracle.Boost(reused.Handle);
                if (denyReused) daclReused = DaclGuard.DenyQueryAndSet(reused.Handle);
                sessions.Command(sessionDir, "stop");
                WaitUntil(() => worker.HasExited && File.Exists(Path.Combine(sessionDir, "recovery-result.json")), 25000, "ps stop finished");
                var after = Oracle.Boost(reused.Handle);
                var st = sessions.Status(sessionDir);
                var matchedGame = st.State?.Games.FirstOrDefault(g => g.Identity.ProcessId == reused.Id);
                Log(tag, $"After ProtectedSession Stop: status={st.State?.Status} restored={st.Restored} reusedBoostBefore={before} reusedBoostAfter={after} matchedGameField={matchedGame?.Fields.FirstOrDefault()?.Status} errors={string.Join(" ; ", st.State?.Errors ?? [])}");
            }
            else
            {
                sessions.Command(sessionDir, "stop");
                WaitUntil(() => worker.HasExited && File.Exists(Path.Combine(sessionDir, "recovery-result.json")), 25000, "ps stop finished");
            }
        }
        finally
        {
            daclReused?.Dispose();
            try { File.WriteAllText(Path.Combine(launcherDir, "stop.signal"), ""); }
            catch (IOException error) { Log("CLEANUP", "stop signal: " + error.Message); }
            StopProc(reused);
            foreach (var g in games) StopProc(g);
            StopProc(launcher);
            StopProc(worker);
        }
    }

    private static Task RunRow3AAsync(string root, List<string> markers)
    {
        Log("ROW3A", "Governor with highest allowed controls (cpuPriority=High, ioPriority=3 High, gpuPriority=4 High) and Realtime refusal");
        var caseRoot = Path.Combine(root, "row3a");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-3a.exe");
        markers.Add(policyRoot);
        Process? proc = null;
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        try
        {
            var store = new ProcessPolicyStore(policyRoot);
            foreach (var (field, val) in new[] { ("cpuPriority", V("Realtime")), ("gpuPriority", V(5)) })
            {
                string refusal;
                try
                {
                    store.Save(new SavedProcessRule
                    {
                        SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                        Name = "Refusal check", Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                        Controls = new() { [field] = val }, CpuSelection = null,
                    });
                    refusal = "UNEXPECTEDLY ACCEPTED";
                }
                catch (Exception error) { refusal = error.GetType().Name + ": " + error.Message; }
                Log("ROW3A", $"SavedProcessRule refusal for {field}={val.GetRawText()}: {refusal}");
            }

            proc = StartProbe(exe);
            SetControls(proc, ProcessPriorityClass.BelowNormal, 1, 1);
            Log("ROW3A", $"Non-default originals set: {ReadControls(proc)}");

            SetPrivilege("SeIncreaseBasePriorityPrivilege", false);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Row3A max rule", Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                Controls = new() { ["cpuPriority"] = V("High"), ["ioPriority"] = V(3), ["gpuPriority"] = V(4) },
                CpuSelection = null,
            };
            store.Save(rule);
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe));
            var st = host.Tick();
            Log("ROW3A", $"After Tick (priv disabled): live={ReadControls(proc)} active={st.Instances.Count(i => i.Status == "active")} issues={string.Join(" ; ", st.Issues.Select(i => i.Field + ":" + i.Message))}");
            foreach (var inst in st.Instances.Where(i => i.Process.ProcessId == proc.Id))
            {
                var j = OperationFiles.Read<ProcessControlJournal>(inst.JournalPath);
                Log("ROW3A", $"  saved journal field={inst.Field} original={j.Changes[0].Original.GetRawText()} desired={j.Changes[0].Desired.GetRawText()} status={j.Changes[0].Status}");
            }
            var stopped = host.Stop();
            Log("ROW3A", $"After Stop (priv disabled): live={ReadControls(proc)} state.Status={stopped.Status} allRestored={stopped.Instances.All(i => i.Status == "restored")}");
        }
        finally
        {
            if (prevPriv == "Enabled" || prevPriv == "Disabled")
                try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
                catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
            StopProc(proc);
        }
        return Task.CompletedTask;
    }

    private static async Task RunRow3BAsync(string root)
    {
        Log("ROW3B", "Apply-once via ProcessControlsViewModel with cpuPriority=Realtime, ioPriority=3 (High), gpuPriority=5 (Realtime)");
        var caseRoot = Path.Combine(root, "row3b");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-3b.exe");
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        foreach (var mode in new[] { "default-token", "priv-enabled" })
        {
            Process? proc = null;
            try
            {
                if (mode == "priv-enabled") SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
                else if (prevPriv == "Enabled" || prevPriv == "Disabled") SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled");
                var currentPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");

                proc = StartProbe(exe);
                SetControls(proc, ProcessPriorityClass.BelowNormal, 1, 1);
                var engine = new ProcessControlEngine(id => id.ProcessId != proc.Id);
                WireApplyOnceUi(Path.Combine(caseRoot, mode), proc, engine);
                var page = new ProcessControlsViewModel();
                page.SelectedProcess = new CpuProcessChoice(proc.Id, "Row3B " + mode);
                await WaitReadTaskAsync(page);
                SelectOption(page, "cpuPriority", "Realtime");
                SelectOption(page, "ioPriority", 3);
                SelectOption(page, "gpuPriority", 5);
                await page.PreviewCommand.ExecuteAsync(null);
                await page.ApplyCommand.ExecuteAsync(null);
                var jApply = App.Operations.ProcessPointer is not null ? OperationFiles.Read<ProcessControlJournal>(App.Operations.ProcessPointer) : null;
                Log("ROW3B", $"[{mode}, priv={currentPriv}] After Apply: live={ReadControls(proc)} uiStatus={page.Status} uiDetail={page.Detail.Replace("\n", " | ")} journalStatus={jApply?.Status}");
                if (jApply is not null)
                    foreach (var c in jApply.Changes)
                        Log("ROW3B", $"  [{mode}] apply change {c.Name}: orig={c.Original.GetRawText()} desired={c.Desired.GetRawText()} status={c.Status} observed={c.Observed?.GetRawText()} err={c.Error}");

                await page.RestoreCommand.ExecuteAsync(null);
                var jRestore = App.Operations.ProcessPointer is not null ? OperationFiles.Read<ProcessControlJournal>(App.Operations.ProcessPointer) : null;
                Log("ROW3B", $"[{mode}, priv={currentPriv}] After Restore: live={ReadControls(proc)} CanRestore={page.CanRestore} uiStatus={page.Status} uiDetail={page.Detail.Replace("\n", " | ")} journalStatus={jRestore?.Status}");
            }
            finally
            {
                StopProc(proc);
            }
        }
        if (prevPriv == "Enabled" || prevPriv == "Disabled")
            try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
            catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
    }

    private static Task RunRow3CAsync(string root, List<string> markers)
    {
        Log("ROW3C", "Governor lowering a fixture whose ORIGINALS are Realtime CPU, High I/O (3), and Realtime GPU (5) then Stop");
        var caseRoot = Path.Combine(root, "row3c");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-3c.exe");
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        foreach (var mode in new[] { "default-token", "priv-enabled" })
        {
            var policyRoot = Path.Combine(caseRoot, mode, "process-rules");
            markers.Add(policyRoot);
            Process? proc = null;
            try
            {
                SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
                proc = StartProbe(exe);
                SetControls(proc, ProcessPriorityClass.RealTime, 3, 5);
                Log("ROW3C", $"[{mode}] Originals set: {ReadControls(proc)}");

                if (mode == "priv-enabled") SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
                else if (prevPriv == "Enabled" || prevPriv == "Disabled") SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled");
                var currentPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");

                var store = new ProcessPolicyStore(policyRoot);
                store.Save(new SavedProcessRule
                {
                    SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                    Name = "Row3C lower rule", Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                    Controls = new() { ["cpuPriority"] = V("BelowNormal"), ["ioPriority"] = V(1), ["gpuPriority"] = V(1) },
                    CpuSelection = null,
                });
                var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, exe));
                var st = host.Tick();
                Log("ROW3C", $"[{mode}, priv={currentPriv}] After Tick: live={ReadControls(proc)} active={st.Instances.Count(i => i.Status == "active")}");
                var stopped = host.Stop();
                Log("ROW3C", $"[{mode}, priv={currentPriv}] After Stop: live={ReadControls(proc)} state.Status={stopped.Status}");
                foreach (var inst in stopped.Instances.Where(i => i.Process.ProcessId == proc.Id))
                {
                    var j = OperationFiles.Read<ProcessControlJournal>(inst.JournalPath);
                    Log("ROW3C", $"  [{mode}] field={inst.Field} instStatus={inst.Status} err={inst.Error} | orig={j.Changes[0].Original.GetRawText()} jStatus={j.Status} cStatus={j.Changes[0].Status} obs={j.Changes[0].Observed?.GetRawText()} cErr={j.Changes[0].Error}");
                }
            }
            finally
            {
                StopProc(proc);
            }
        }
        if (prevPriv == "Enabled" || prevPriv == "Disabled")
            try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
            catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
        return Task.CompletedTask;
    }

    private static Task RunRow3DAsync(string root, List<string> markers)
    {
        Log("ROW3D", "Unreadable originals (running console PING with 0xC000000D gpuPriority + CREATE_SUSPENDED + DACL-blocked ReadGpu)");
        var caseRoot = Path.Combine(root, "row3d");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var pingExe = CopyPing(caseRoot, "roo-repro-3d-ping.exe");
        var probeExe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-3d-dacl.exe");
        markers.Add(policyRoot);
        Process? pingProc = null, blockedProc = null;
        DaclGuard? dacl = null;
        try
        {
            pingProc = StartPing(pingExe);
            pingProc.PriorityClass = ProcessPriorityClass.AboveNormal;
            pingProc.Refresh();
            using (var target = new ProcessTarget(pingProc.Id))
            {
                var snap = target.Snapshot();
                var gpuRead = snap.Controls["gpuPriority"];
                var cpuRead = snap.Controls["cpuPriority"];
                Log("ROW3D-PING", $"Running PING({pingProc.Id}) gpuRead.Known={gpuRead.Known} val={gpuRead.Value?.GetRawText()} err={gpuRead.Error?.Api}/{gpuRead.Error?.CodeKind}/0x{gpuRead.Error?.Code:X8}/{gpuRead.Error?.Message} | cpuRead.Known={cpuRead.Known} val={cpuRead.Value?.GetRawText()}");
            }

            var engine = new ProcessControlEngine(_ => false);
            string previewPing;
            try
            {
                engine.Preview(pingProc.Id, new() { ["gpuPriority"] = V(4) });
                previewPing = "PREVIEW SUCCEEDED";
            }
            catch (Exception error) { previewPing = "REFUSED " + error.GetType().Name + ": " + error.Message; }
            Log("ROW3D-PING", "ProcessControlEngine.Preview(gpuPriority=4) on unreadable-GPU process: " + previewPing);

            var store = new ProcessPolicyStore(policyRoot);
            store.Save(new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Row3D unreadable GPU rule", Enabled = true, MatchMode = "path", ExecutablePath = pingExe, ExecutableHash = null,
                Controls = new() { ["cpuPriority"] = V("BelowNormal"), ["gpuPriority"] = V(4) }, CpuSelection = null,
            });
            var host = new ProcessPolicyHost(store, p => !SameName(p.ExecutablePath, pingExe));
            var st = host.Tick();
            pingProc.Refresh();
            var pingInsts = st.Instances.Where(i => i.Process.ProcessId == pingProc.Id).ToArray();
            var pingIssues = st.Issues.Where(i => i.ProcessId == pingProc.Id).ToArray();
            Log("ROW3D-PING", $"Governor Tick on unreadable-GPU process: cpu={pingProc.PriorityClass} instances=[{string.Join(", ", pingInsts.Select(i => i.Field + "=" + i.Status))}] issues=[{string.Join(" ; ", pingIssues.Select(i => i.Field + ":" + i.Kind + ":" + i.Message))}]");
            var stopped = host.Stop();
            pingProc.Refresh();
            Log("ROW3D-PING", $"Governor Stop on unreadable-GPU process: status={stopped.Status} cpuAfter={pingProc.PriorityClass} instances=[{string.Join(", ", stopped.Instances.Where(i => i.Process.ProcessId == pingProc.Id).Select(i => i.Field + "=" + i.Status))}]");

            blockedProc = StartProbe(probeExe);
            SetControls(blockedProc, ProcessPriorityClass.AboveNormal, 1, 1);
            dacl = DaclGuard.DenySetInformation(blockedProc.Handle);
            using (var target = new ProcessTarget(blockedProc.Id))
            {
                var snap = target.Snapshot();
                var gpuRead = snap.Controls["gpuPriority"];
                Log("ROW3D-DACL", $"DACL-blocked({blockedProc.Id}) gpuRead.Known={gpuRead.Known} err={gpuRead.Error?.Api}/{gpuRead.Error?.CodeKind}/{gpuRead.Error?.Code}/{gpuRead.Error?.Message} blockedKeys={string.Join(",", snap.Blocked?.Keys ?? [])}");
            }
            string previewBlocked;
            try
            {
                engine.Preview(blockedProc.Id, new() { ["gpuPriority"] = V(4) });
                previewBlocked = "PREVIEW SUCCEEDED";
            }
            catch (Exception error) { previewBlocked = "REFUSED " + error.GetType().Name + ": " + error.Message; }
            Log("ROW3D-DACL", $"ProcessControlEngine.Preview(gpuPriority=4) on DACL-blocked fixture: {previewBlocked} | live={ReadControls(blockedProc)}");
        }
        finally
        {
            dacl?.Dispose();
            StopProc(pingProc);
            StopProc(blockedProc);
        }
        return Task.CompletedTask;
    }

    private static Task RunRow3EAsync(string root, List<string> markers)
    {
        Log("ROW3E", "GovernorClaims Restorable/Same for RealTime CPU and High I/O originals already back at original");
        var caseRoot = Path.Combine(root, "row3e");
        var policyRoot = Path.Combine(caseRoot, "process-rules");
        var exe = CopyPing(caseRoot, "roo-repro-3e.exe");
        markers.Add(policyRoot);
        Process? proc = null;
        var prevPriv = QueryPrivilegeState("SeIncreaseBasePriorityPrivilege");
        try
        {
            SetPrivilege("SeIncreaseBasePriorityPrivilege", true);
            proc = StartPing(exe);
            SetCpuIo(proc, ProcessPriorityClass.RealTime, 3);
            var startUtc = proc.StartTime.ToUniversalTime().ToString("o");
            var backupPath = Path.Combine(caseRoot, "settings", "backup.json");
            var pointerPath = Path.Combine(caseRoot, "settings", "process-profile-recovery.json");
            var bid = Guid.NewGuid().ToString("N");
            OperationFiles.Write(backupPath, new
            {
                actionId = "performance.applyProfile", backupId = bid, dryRun = false,
                snapshots = new[]
                {
                    new
                    {
                        processId = proc.Id, processName = Path.GetFileNameWithoutExtension(exe), executablePath = exe,
                        processStartTimeUtc = startUtc,
                        originalPriorityClass = "RealTime", originalIoPriority = "High",
                    },
                },
            });
            OperationFiles.Write(pointerPath, new { path = backupPath, id = bid });

            var store = new ProcessPolicyStore(policyRoot);
            foreach (var (label, controls) in new[]
            {
                ("cpuPriority-on-RealTime-original", new Dictionary<string, JsonElement> { ["cpuPriority"] = V("High") }),
                ("ioPriority-on-High-original", new Dictionary<string, JsonElement> { ["ioPriority"] = V(2) }),
            })
            {
                string res;
                var rule = new SavedProcessRule
                {
                    SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                    Name = label, Enabled = true, MatchMode = "path", ExecutablePath = exe, ExecutableHash = null,
                    Controls = controls, CpuSelection = null,
                };
                try { store.Save(rule); store.Delete(rule.RuleId); res = "ALLOWED (recognized original restored)"; }
                catch (Exception error) { res = "REFUSED: " + error.Message; }
                Log("ROW3E", $"{label}: {res}");
            }
        }
        finally
        {
            if (prevPriv == "Enabled" || prevPriv == "Disabled")
                try { SetPrivilege("SeIncreaseBasePriorityPrivilege", prevPriv == "Enabled"); }
                catch (Win32Exception error) { Log("CLEANUP", "restore privilege: " + error.Message); }
            StopProc(proc);
        }
        return Task.CompletedTask;
    }

    private static Task RunRow3NoPrivAsync(string root)
    {
        Log("ROW3F", "Apply-once cpuPriority=Realtime, ioPriority=3 (High), gpuPriority=5 (Realtime) when SeIncreaseBasePriorityPrivilege is removed from token, then elevated Undo");
        var caseRoot = Path.Combine(root, "row3f");
        var exe = CopyProbe(Path.Combine(caseRoot, "bin"), "roo-repro-3f.exe");
        foreach (var (field, valueJson) in new[] { ("cpuPriority", "\"Realtime\""), ("ioPriority", "3"), ("gpuPriority", "5") })
        {
            Process? proc = null;
            try
            {
                proc = StartProbe(exe);
                SetControls(proc, ProcessPriorityClass.BelowNormal, 1, 1);
                var outDir = Path.Combine(caseRoot, field);
                var res = RunChild("--repro-nopriv", "apply-once", proc.Id.ToString(CultureInfo.InvariantCulture), outDir, field, valueJson);
                Log("ROW3F", $"[{field}] no-priv Apply exit={res.Exit}: liveAfterApply={ReadControls(proc)} | {res.Output.Trim().Replace("\r", "").Replace("\n", " | ")}");

                var jPath = Path.Combine(outDir, "journal.json");
                if (File.Exists(jPath))
                {
                    var engine = new ProcessControlEngine(id => id.ProcessId != proc.Id);
                    try
                    {
                        var restored = engine.RestoreApplyOnce(jPath, caseRoot, null);
                        var c = restored.Changes.Single();
                        Log("ROW3F", $"[{field}] elevated RestoreApplyOnce: liveAfterRestore={ReadControls(proc)} journalStatus={restored.Status} changeStatus={c.Status} obs={c.Observed?.GetRawText()} err={c.Error}");
                    }
                    catch (Exception error)
                    {
                        Log("ROW3F", $"[{field}] elevated RestoreApplyOnce THREW {error.GetType().Name}: {error.Message} | liveAfterRestore={ReadControls(proc)}");
                    }
                }
            }
            finally
            {
                StopProc(proc);
            }
        }
        return Task.CompletedTask;
    }

    private static void WireApplyOnceUi(string folder, Process proc, ProcessControlEngine engine)
    {
        Directory.CreateDirectory(folder);
        App.Operations.ProcessPointer = null;
        App.Operations.ProcessReads = pid => { using var t = new ProcessTarget(pid); return t.Snapshot(); };
        using (var t = new ProcessTarget(proc.Id)) App.Operations.ProcessSnapshot = t.Snapshot();
        App.Operations.Review = desired =>
        {
            var dir = Path.Combine(folder, Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            var preview = Path.Combine(dir, "preview.json");
            var plan = engine.Preview(proc.Id, desired);
            OperationFiles.Write(preview, plan);
            return new(plan, preview, OperationFiles.HashFile(preview), Path.Combine(dir, "journal.json"));
        };
        App.Operations.Applies = review => engine.Apply(review.PreviewPath, review.Hash, review.JournalPath);
        App.Operations.Restores = journal => engine.RestoreApplyOnce(journal, folder, null);
    }

    private static Task WaitReadTaskAsync(ProcessControlsViewModel page)
        => (Task)typeof(ProcessControlsViewModel).GetField("_readTask", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(page)!;

    private static void SelectOption<T>(ProcessControlsViewModel page, string name, T value)
    {
        var raw = V(value).GetRawText();
        var row = page.Controls.Single(c => c.Name == name);
        row.Selected = row.Options.Single(o => o.Value?.GetRawText() == raw);
    }

    private static Process LaunchUnder(string launcherDir, string exe, string args, string outFile)
    {
        File.WriteAllText(Path.Combine(launcherDir, "launch.json"), JsonSerializer.Serialize(new { exe, args, @out = outFile }));
        WaitUntil(() => File.Exists(outFile), 10000, "game launched");
        using var doc = JsonDocument.Parse(File.ReadAllText(outFile));
        var pid = doc.RootElement.GetProperty("pid").GetInt32();
        var proc = Process.GetProcessById(pid);
        _ = proc.Handle;
        return proc;
    }

    private static void WaitUntil(Func<bool> condition, int timeoutMs, string description)
    {
        var clock = Stopwatch.StartNew();
        while (!condition())
        {
            if (clock.ElapsedMilliseconds > timeoutMs) throw new TimeoutException("Timed out waiting for: " + description);
            Thread.Sleep(50);
        }
    }

    private static string CopyProbe(string folder, string fileName)
    {
        Directory.CreateDirectory(folder);
        var sourceDir = Path.GetDirectoryName(Environment.ProcessPath!)!;
        foreach (var file in Directory.GetFiles(sourceDir))
        {
            var leaf = Path.GetFileName(file);
            if (leaf.EndsWith(".pdb", StringComparison.OrdinalIgnoreCase)) continue;
            var dest = Path.Combine(folder, leaf);
            if (!File.Exists(dest)) File.Copy(file, dest);
        }
        var target = Path.Combine(folder, fileName);
        File.Copy(Environment.ProcessPath!, target, true);
        return target;
    }

    private static Process StartProbe(string exePath)
    {
        var start = new ProcessStartInfo(exePath, "--repro-probe") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
        var proc = Process.Start(start) ?? throw new InvalidOperationException("Probe did not start: " + exePath);
        try
        {
            var ready = proc.StandardOutput.ReadLineAsync();
            if (!ready.Wait(10000) || ready.Result != "ready") throw new InvalidOperationException("Probe did not become ready: " + exePath);
            WaitUntil(() => D3DKMTGetProcessSchedulingPriorityClass(proc.Handle, out _) == 0, 5000, "probe GPU priority ready");
            return proc;
        }
        catch
        {
            StopProc(proc);
            throw;
        }
    }

    private static string CopyPing(string folder, string fileName)
    {
        Directory.CreateDirectory(folder);
        var path = Path.Combine(folder, fileName);
        File.Copy(Path.Combine(Environment.SystemDirectory, "PING.EXE"), path, true);
        return path;
    }

    private static Process StartPing(string exePath)
        => Process.Start(new ProcessStartInfo(exePath, "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true })
            ?? throw new InvalidOperationException("Fixture did not start: " + exePath);

    private static void StopProc(Process? process)
    {
        if (process is null) return;
        try { if (!process.HasExited) process.Kill(); process.WaitForExit(5000); }
        catch (Exception error) when (error is InvalidOperationException or Win32Exception) { Log("CLEANUP", "stop proc: " + error.Message); }
        process.Dispose();
    }

    private static void SetControls(Process proc, ProcessPriorityClass cpu, int io, int gpu)
    {
        proc.PriorityClass = cpu;
        Oracle.SetIo(proc.Handle, io);
        Oracle.SetGpu(proc.Handle, gpu);
        proc.Refresh();
    }

    private static void SetCpuIo(Process proc, ProcessPriorityClass cpu, int io)
    {
        proc.PriorityClass = cpu;
        Oracle.SetIo(proc.Handle, io);
        proc.Refresh();
    }

    private static string ReadControls(Process proc)
    {
        proc.Refresh();
        return $"cpu={proc.PriorityClass} io={Oracle.Io(proc.Handle)} gpu={Oracle.Gpu(proc.Handle)}";
    }

    private static string ReadCpuIoMem(Process proc)
    {
        proc.Refresh();
        return $"cpu={proc.PriorityClass} io={Oracle.Io(proc.Handle)} mem={Oracle.Memory(proc.Handle)}";
    }

    private static bool SameName(string left, string right) => string.Equals(Path.GetFileName(left), Path.GetFileName(right), StringComparison.OrdinalIgnoreCase);
    private static JsonElement V<T>(T value) => JsonSerializer.SerializeToElement(value, OperationFiles.Json);
    private static void Log(string tag, string message) => Console.WriteLine($"[{tag}] {message}");

    private static (int Exit, string Output) RunChild(params string[] childArgs)
    {
        var info = new ProcessStartInfo(Environment.ProcessPath!)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var a in childArgs) info.ArgumentList.Add(a);
        using var proc = Process.Start(info)!;
        var stdout = proc.StandardOutput.ReadToEndAsync();
        var stderr = proc.StandardError.ReadToEndAsync();
        proc.WaitForExit(60000);
        return (proc.ExitCode, stdout.GetAwaiter().GetResult() + "\n" + stderr.GetAwaiter().GetResult());
    }

    private static (int Exit, string Output) RunPowerShell(string scriptPath, params string[] scriptArgs)
    {
        var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var a in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", scriptPath }.Concat(scriptArgs))
            info.ArgumentList.Add(a);
        using var proc = Process.Start(info)!;
        var stdout = proc.StandardOutput.ReadToEndAsync();
        var stderr = proc.StandardError.ReadToEndAsync();
        proc.WaitForExit(60000);
        return (proc.ExitCode, stdout.GetAwaiter().GetResult() + "\n" + stderr.GetAwaiter().GetResult());
    }

    private static void ClearMarkers(string root)
    {
        try
        {
            using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            var name = PolicyRootSecurity.MarkerName(root);
            markers?.DeleteValue(name, false);
            markers?.DeleteValue(name + PolicyRootSecurity.ProtectedAtSuffix, false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException or SecurityException) { Log("CLEANUP", "markers: " + error.Message); }
    }

    private static void DeleteDirectoryWithRetry(string path)
    {
        for (var i = 0; i < 20; i++)
        {
            try { if (Directory.Exists(path)) Directory.Delete(path, true); return; }
            catch (IOException) { Thread.Sleep(200); }
            catch (UnauthorizedAccessException) { Thread.Sleep(200); }
        }
    }

    private static string QueryPrivilegeState(string name)
    {
        try
        {
            var prev = SetPrivilege(name, false);
            SetPrivilege(name, prev);
            return prev ? "Enabled" : "Disabled";
        }
        catch (Win32Exception error) when (error.NativeErrorCode == 1300) { return "Absent"; }
        catch (Exception error) { return "Error:" + error.Message; }
    }

    private static void RemovePrivilege(string name)
    {
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out var token)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (token)
        {
            if (!LookupPrivilegeValue(null, name, out var luid)) throw new Win32Exception(Marshal.GetLastWin32Error());
            var state = new TokenPrivilege { Count = 1, Luid = luid, Attributes = 4u };
            if (!AdjustTokenPrivileges(token, false, ref state, Marshal.SizeOf<TokenPrivilege>(), out _, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }

    private static bool SetPrivilege(string name, bool enabled)
    {
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out var token)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (token)
        {
            if (!LookupPrivilegeValue(null, name, out var luid)) throw new Win32Exception(Marshal.GetLastWin32Error());
            var state = new TokenPrivilege { Count = 1, Luid = luid, Attributes = enabled ? 2u : 0u };
            if (!AdjustTokenPrivileges(token, false, ref state, Marshal.SizeOf<TokenPrivilege>(), out var previous, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (Marshal.GetLastWin32Error() == 1300) throw new Win32Exception(1300, name + " is not held by this token.");
            return previous.Count == 0 ? enabled : (previous.Attributes & 2) != 0;
        }
    }

    private sealed class DaclGuard : IDisposable
    {
        private readonly IntPtr _handle;
        private readonly IntPtr _origSd;
        private readonly IntPtr _origDacl;
        private bool _disposed;

        private DaclGuard(IntPtr handle, IntPtr origSd, IntPtr origDacl)
        {
            _handle = handle;
            _origSd = origSd;
            _origDacl = origDacl;
        }

        public static DaclGuard DenySetInformation(IntPtr processHandle) => ApplyDeny(processHandle, "0x200");

        public static DaclGuard DenyQueryAndSet(IntPtr processHandle) => ApplyDeny(processHandle, "0x1200");

        private static DaclGuard ApplyDeny(IntPtr processHandle, string mask)
        {
            var rc = GetSecurityInfo(processHandle, 6, 4, out _, out _, out var origDacl, out _, out var origSd);
            if (rc != 0) throw new Win32Exception((int)rc, "GetSecurityInfo failed");
            var sid = WindowsIdentity.GetCurrent().User!.Value;
            var sddl = $"D:(D;;{mask};;;{sid})(D;;{mask};;;BA)(A;;0x1FFFFF;;;{sid})(A;;0x1FFFFF;;;BA)(A;;0x1FFFFF;;;SY)";
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var newSd, out _))
            {
                LocalFree(origSd);
                throw new Win32Exception(Marshal.GetLastWin32Error(), "ConvertStringSecurityDescriptorToSecurityDescriptor failed");
            }
            try
            {
                if (!GetSecurityDescriptorDacl(newSd, out _, out var newDacl, out _))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "GetSecurityDescriptorDacl failed");
                var setRc = SetSecurityInfo(processHandle, 6, 4u | 0x80000000u, IntPtr.Zero, IntPtr.Zero, newDacl, IntPtr.Zero);
                if (setRc != 0) throw new Win32Exception((int)setRc, "SetSecurityInfo(deny) failed");
                return new DaclGuard(processHandle, origSd, origDacl);
            }
            catch
            {
                LocalFree(origSd);
                throw;
            }
            finally
            {
                LocalFree(newSd);
            }
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            try { SetSecurityInfo(_handle, 6, 4u, IntPtr.Zero, IntPtr.Zero, _origDacl, IntPtr.Zero); }
            finally { LocalFree(_origSd); }
        }
    }

    private static class Oracle
    {
        public static uint Memory(IntPtr process) => GetProcessInformation(process, 0, out var value, 4) ? value : throw new Win32Exception(Marshal.GetLastWin32Error());
        public static void SetMemory(IntPtr process, uint value) { if (!SetProcessInformation(process, 0, ref value, 4)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
        public static bool Boost(IntPtr process) => GetProcessPriorityBoost(process, out var disabled) ? !disabled : throw new Win32Exception(Marshal.GetLastWin32Error());
        public static void SetBoost(IntPtr process, bool enabled) { if (!SetProcessPriorityBoost(process, !enabled)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
        public static int Io(IntPtr process) => NtQueryInformationProcess(process, 33, out var value, 4, IntPtr.Zero) == 0 ? value : throw new InvalidOperationException("Oracle Io query failed");
        public static void SetIo(IntPtr process, int value)
        {
            var status = NtSetInformationProcess(process, 33, ref value, 4);
            if (status != 0) throw new InvalidOperationException($"Oracle SetIo({value}) failed: NTSTATUS 0x{unchecked((uint)status):X8}");
        }
        public static int Gpu(IntPtr process)
        {
            var status = D3DKMTGetProcessSchedulingPriorityClass(process, out var value);
            return status == 0 ? value : throw new InvalidOperationException($"Oracle Gpu query failed: NTSTATUS 0x{unchecked((uint)status):X8}");
        }
        public static void SetGpu(IntPtr process, int value)
        {
            var status = D3DKMTSetProcessSchedulingPriorityClass(process, value);
            if (status != 0) throw new InvalidOperationException($"Oracle SetGpu({value}) failed: NTSTATUS 0x{unchecked((uint)status):X8}");
        }
    }

    [StructLayout(LayoutKind.Sequential)] private struct PrivilegeLuid { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] private struct TokenPrivilege { public uint Count; public PrivilegeLuid Luid; public uint Attributes; }

    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr LocalFree(IntPtr hMem);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessInformation(IntPtr process, int informationClass, out uint value, uint length);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetProcessInformation(IntPtr process, int informationClass, ref uint value, uint length);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessPriorityBoost(IntPtr process, [MarshalAs(UnmanagedType.Bool)] out bool disabled);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetProcessPriorityBoost(IntPtr process, [MarshalAs(UnmanagedType.Bool)] bool disabled);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out SafeFileHandle token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool LookupPrivilegeValue(string? system, string name, out PrivilegeLuid luid);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(SafeFileHandle token, bool disableAll, ref TokenPrivilege state, int length, out TokenPrivilege previous, out int needed);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern uint GetSecurityInfo(IntPtr handle, int objectType, uint securityInfo, out IntPtr sidOwner, out IntPtr sidGroup, out IntPtr dacl, out IntPtr sacl, out IntPtr securityDescriptor);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern uint SetSecurityInfo(IntPtr handle, int objectType, uint securityInfo, IntPtr sidOwner, IntPtr sidGroup, IntPtr dacl, IntPtr sacl);
    [DllImport("advapi32.dll", EntryPoint = "ConvertStringSecurityDescriptorToSecurityDescriptorW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string stringSecurityDescriptor, uint stringSDRevision, out IntPtr securityDescriptor, out uint securityDescriptorSize);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetSecurityDescriptorDacl(IntPtr pSecurityDescriptor, [MarshalAs(UnmanagedType.Bool)] out bool bDaclPresent, out IntPtr pDacl, [MarshalAs(UnmanagedType.Bool)] out bool bDaclDefaulted);
    [DllImport("ntdll.dll")] private static extern int NtQueryInformationProcess(IntPtr process, int informationClass, out int value, int length, IntPtr returned);
    [DllImport("ntdll.dll")] private static extern int NtSetInformationProcess(IntPtr process, int informationClass, ref int value, int length);
    [DllImport("gdi32.dll")] private static extern int D3DKMTGetProcessSchedulingPriorityClass(IntPtr process, out int value);
    [DllImport("gdi32.dll")] private static extern int D3DKMTSetProcessSchedulingPriorityClass(IntPtr process, int value);
}
