using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ProcessUndoChecks
{
    public static async Task RunAsync(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-process-undo-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        using var probe = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true })
            ?? throw new InvalidOperationException("The fixture did not start.");
        var leftovers = new List<Exception>();
        Exception? failure = null;
        try
        {
            probe.PriorityClass = ProcessPriorityClass.Normal;
            var engine = new ProcessControlEngine(identity => identity.ProcessId != probe.Id);
            using (var target = new ProcessTarget(probe.Id)) App.Operations.ProcessSnapshot = target.Snapshot();
            App.Operations.Review = desired =>
            {
                var directory = Path.Combine(root, Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(directory);
                var preview = Path.Combine(directory, "preview.json");
                var plan = engine.Preview(probe.Id, desired);
                OperationFiles.Write(preview, plan);
                return new(plan, preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            };
            App.Operations.Applies = review => engine.Apply(review.PreviewPath, review.Hash, review.JournalPath);
            App.Operations.Restores = journal => engine.RestoreApplyOnce(journal, root, null);
            var page = new ProcessControlsViewModel();
            async Task Review(string priority)
            {
                var control = page.Controls.Single(row => row.Name == "cpuPriority");
                control.Selected = control.Options.Single(option => option.Value?.GetString() == priority);
                await page.PreviewCommand.ExecuteAsync(null);
            }
            page.SelectedProcess = new CpuProcessChoice(probe.Id, "Undo fixture");
            await (Task)typeof(ProcessControlsViewModel).GetField("_readTask", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(page)!;
            await Review("BelowNormal");
            await page.ApplyCommand.ExecuteAsync(null);
            probe.Refresh();
            check(probe.PriorityClass == ProcessPriorityClass.BelowNormal && page.CanRestore && !page.CanEdit && page.Detail == "CPU priority: set to Below normal",
                "Apply once lowers the fixture's CPU priority and the Processes page waits for Undo" + " | got: " + probe.PriorityClass + " | " + page.Status + " | " + page.Detail);
            probe.PriorityClass = ProcessPriorityClass.Idle;
            var undo = App.Operations.Restores;
            string? during = null;
            App.Operations.Restores = journal => { during = page.Status; return undo(journal); };
            await page.RestoreCommand.ExecuteAsync(null);
            probe.Refresh();
            check(probe.PriorityClass == ProcessPriorityClass.Idle && !page.CanRestore && page.CanEdit && App.Operations.ProcessPointer is null
                    && page.Status == ProcessControlEngine.LeftAsSet && page.Detail == "CPU priority: left as another program set it",
                "Undo after another program changed the CPU priority keeps its value, says which setting it left and unlocks the page" + " | got: " + page.Status + " | " + page.Detail);
            check(during == "Undoing the change", "Undo on the Processes page says so while it runs | got: " + during);
            var priority = page.Controls.Single(row => row.Name == "cpuPriority");
            priority.Selected = priority.Options.Single(option => option.Value?.GetString() == "AboveNormal");
            check(page.Status == "Settings for Undo fixture" && !page.Detail.Contains("left as another program set it", StringComparison.Ordinal),
                "Changing CPU priority after that Undo clears its result at once | got: " + page.Status + " | " + page.Detail);
            await Review("BelowNormal");
            await page.ApplyCommand.ExecuteAsync(null);
            await page.CatchUpUndoAsync();
            check(page.CanRestore && !page.CanEdit && page.Detail == "CPU priority: set to Below normal", "A change that is still active keeps its result and Undo when the page catches up | got: " + page.Status + " | " + page.Detail);
            var active = App.Operations.ProcessPointer!;
            var record = File.ReadAllBytes(active);
            File.WriteAllText(active, """{"changes":[null]}""");
            Exception? unread = null;
            try { await page.CatchUpUndoAsync(); }
            catch (InvalidDataException error) { unread = error; }
            check(unread is not null && page.CanRestore && !page.CanEdit, "A record that can't be read keeps the Processes page locked with Undo | got: " + page.CanRestore + " | " + page.Status);
            File.WriteAllBytes(active, record);
            var partly = ProcessControlEngine.ReadJournal(active);
            partly.Status = "needsReconciliation";
            OperationFiles.Write(active, partly);
            await page.CatchUpUndoAsync();
            check(page.CanRestore && !page.CanEdit && page.Status == "Undo the earlier change before you make another." && page.Detail == "", "An undo on the Undo page that left a setting stops the Processes page calling the change done | got: " + page.Status + " | " + page.Detail);
            File.WriteAllBytes(active, record);
            var chosen = page.SelectedProcess;
            var restore = App.Operations.Restores!;
            using var entered = new ManualResetEventSlim();
            using var release = new ManualResetEventSlim();
            App.Operations.Restores = journal => { entered.Set(); release.Wait(TimeSpan.FromSeconds(30)); return restore(journal); };
            var elsewhere = Task.Run(() => App.Operations.RestoreControlsAsync(active));
            var held = entered.Wait(TimeSpan.FromSeconds(30));
            try
            {
                await page.CatchUpUndoAsync();
                check(held && page.CanRestore && !page.CanEdit, "An undo that is still running on the Undo page keeps the Processes page locked | got: " + held + " | " + page.CanRestore);
            }
            finally { release.Set(); }
            await elsewhere;
            App.Operations.Restores = restore;
            await page.CatchUpUndoAsync();
            probe.Refresh();
            check(probe.PriorityClass == ProcessPriorityClass.Idle && !page.CanRestore && page.CanEdit && page.Status == "Settings for Undo fixture",
                "A change undone on the Undo page unlocks the Processes page | got: " + probe.PriorityClass + " | " + page.CanRestore + " | " + page.Status);
            check(ReferenceEquals(page.SelectedProcess, chosen) && page.Controls.Single(row => row.Name == "cpuPriority").Selected.Value?.GetString() == "BelowNormal",
                "The picked app and its picked settings stay after that | got: " + page.SelectedProcess?.Name);
            await Review("BelowNormal");
            await page.ApplyCommand.ExecuteAsync(null);
            var undone = App.Operations.ProcessPointer!;
            await App.Operations.RestoreControlsAsync(undone);
            App.Operations.ProcessPointer = undone;
            using var reading = new ManualResetEventSlim();
            using var answer = new ManualResetEventSlim();
            App.Operations.JournalRead = () => { App.Operations.JournalRead = null; reading.Set(); answer.Wait(TimeSpan.FromSeconds(30)); };
            var catching = page.CatchUpUndoAsync();
            while (!reading.IsSet && !catching.IsCompleted) await Task.Delay(10);
            App.Operations.JournalRead = null;
            (string Status, string Detail) newest;
            try
            {
                await page.RestoreCommand.ExecuteAsync(null);
                newest = (page.Status, page.Detail);
            }
            finally { answer.Set(); }
            await catching;
            check(newest.Status == "Original settings restored." && (page.Status, page.Detail) == newest,
                "An undo that finishes while the page catches up keeps its result | got: " + newest + " | " + (page.Status, page.Detail));
            await page.CatchUpUndoAsync();
            await Review("BelowNormal");
            page.RuleName = "Undo fixture";
            await page.SaveRuleCommand.ExecuteAsync(null);
            var saved = page.Status;
            var governor = App.Operations.Governor;
            App.Operations.Governor = governor with { Summary = governor.Summary with { Paused = true } };
            try { await page.ObserveAsync(); }
            finally { App.Operations.Governor = governor; }
            check(saved == "Rule saved and on." && page.Status.StartsWith("Rule saved. App rules are paused", StringComparison.Ordinal),
                "Pausing app rules on the Undo page stops the Processes page calling the saved rule on | got: " + saved + " | " + page.Status);
            await Review("AboveNormal");
            check(page.CanApply, "A new Apply once review can be applied after that Undo");
            var failures = new List<string>();
            void Soft(bool passed, string message)
            {
                Console.WriteLine((passed ? "PASS " : "FAIL ") + message);
                if (!passed) failures.Add(message);
            }
            string Strand(string journal, int seconds)
            {
                var temporary = OperationFiles.TemporaryPath(journal);
                File.Move(journal, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
                return temporary;
            }

            App.Operations.Applies = review =>
            {
                engine.Apply(review.PreviewPath, review.Hash, review.JournalPath);
                Strand(review.JournalPath, -30);
                throw new IOException("The record was not saved under its own name.");
            };
            await page.ApplyCommand.ExecuteAsync(null);
            probe.Refresh();
            Soft(probe.PriorityClass == ProcessPriorityClass.AboveNormal && page.CanRestore,
                "An Apply once that changed the CPU priority, then failed with its record under a temporary name, keeps Undo"
                + " | got: " + probe.PriorityClass + " | " + page.Status);
            await page.RestoreCommand.ExecuteAsync(null);
            probe.Refresh();
            Soft(probe.PriorityClass == ProcessPriorityClass.Idle && !page.CanRestore,
                "Undo reads that record and puts the CPU priority back | got: " + probe.PriorityClass + " | " + page.Status);

            probe.PriorityClass = ProcessPriorityClass.Idle;
            var young = App.Operations.Review!(new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") });
            engine.Apply(young.PreviewPath, young.Hash, young.JournalPath);
            App.Operations.ProcessPointer = young.JournalPath;
            var intact = File.ReadAllBytes(young.JournalPath);
            File.WriteAllText(young.JournalPath, """{"changes":[null]}""");
            var damaged = new ProcessControlsViewModel();
            await damaged.InitializeAsync();
            Soft(!damaged.CanEdit && !damaged.CanPreview && !damaged.CanApply && damaged.CanRestore &&
                damaged.Status.Contains("attention") && damaged.Detail.Contains("journal.json") && App.Operations.ProcessPointer == young.JournalPath,
                "Opening Processes with a damaged saved change blocks direct changes and identifies the recovery record | got: " + damaged.Status + " " + damaged.Detail);
            File.WriteAllBytes(young.JournalPath, intact);
            var stranded = Strand(young.JournalPath, 600);
            var opened = new ProcessControlsViewModel();
            var unsaved = Path.Combine(root, "cpu-unsaved.json");
            OperationFiles.Write(unsaved, new { status = "applied" });
            Strand(unsaved, 600);
            void CpuStillSaving() => App.Operations.JournalRead = () => { App.Operations.JournalRead = null; OperationFiles.Read<JsonElement>(unsaved); };
            CpuStillSaving();
            await opened.InitializeAsync();
            Soft(opened.CanRestore && !opened.CanEdit && opened.Detail == OperationFiles.Finishing,
                "Opening Processes while the last change is still being saved keeps Undo and refuses another change"
                + " | got: " + opened.CanRestore + " " + opened.CanEdit + " " + opened.Detail);
            File.SetLastWriteTimeUtc(stranded, DateTime.UtcNow.AddSeconds(-30));
            CpuStillSaving();
            await opened.ObserveAsync();
            Soft(opened.CanRestore && !opened.CanEdit && opened.Detail != OperationFiles.Finishing,
                "The next check reads that change once it is saved and still offers Undo | got: " + opened.CanRestore + " " + opened.Detail);
            using var cpuReading = new ManualResetEventSlim();
            using var cpuAnswer = new ManualResetEventSlim();
            App.Operations.JournalRead = () => { App.Operations.JournalRead = null; cpuReading.Set(); cpuAnswer.Wait(TimeSpan.FromSeconds(30)); throw new IOException("The CPU record can't be read."); };
            var observing = opened.ObserveAsync();
            while (!cpuReading.IsSet && !observing.IsCompleted) await Task.Delay(10);
            App.Operations.JournalRead = null;
            (string Status, string Detail) result;
            try
            {
                await opened.RestoreCommand.ExecuteAsync(null);
                result = (opened.Status, opened.Detail);
            }
            finally { cpuAnswer.Set(); }
            await observing;
            Soft(cpuReading.IsSet && result.Status == "Original settings restored." && (opened.Status, opened.Detail) == result,
                "A CPU record that can't be read doesn't replace the result of an undo that finished meanwhile | got: " + result + " | " + (opened.Status, opened.Detail));
            probe.Refresh();
            Soft(probe.PriorityClass == ProcessPriorityClass.Idle && !opened.CanRestore,
                "Undo of that change puts the CPU priority back | got: " + probe.PriorityClass + " | " + opened.Status);

            var cpuJournal = Path.Combine(root, "cpu", "journal.json");
            OperationFiles.Write(cpuJournal, new { status = "applied", preview = new { } });
            var cpuStranded = Strand(cpuJournal, 600);
            App.Operations.CpuPointer = cpuJournal;
            var cpu = new CpuSetsViewModel();
            await cpu.InitializeAsync();
            Soft(cpu.CanRestore && !cpu.CanChooseProcess && cpu.Detail == OperationFiles.Finishing,
                "Opening the CPU panel while its last selection is still being saved keeps Restore and refuses another selection"
                + " | got: " + cpu.CanRestore + " " + cpu.CanChooseProcess + " " + cpu.Detail);
            File.Delete(cpuStranded);
            App.Operations.CpuPointer = null;

            var refreshed = new CpuSetsViewModel();
            await refreshed.InitializeAsync();
            OperationFiles.Write(cpuJournal, new { status = "applied", preview = new { } });
            cpuStranded = Strand(cpuJournal, 600);
            App.Operations.CpuPointer = cpuJournal;
            await refreshed.RefreshCommand.ExecuteAsync(null);
            Soft(refreshed.CanRestore && !refreshed.CanChooseProcess,
                "Refreshing the CPU panel finds a selection still being saved and keeps Restore | got: " + refreshed.CanRestore);
            File.Delete(cpuStranded);
            App.Operations.CpuPointer = null;

            var failed = new CpuSetsViewModel();
            var review = new CpuSetReview(new CpuSetPlan(), Path.Combine(root, "cpu", "preview.json"), "hash", cpuJournal);
            typeof(CpuSetsViewModel).GetField("_review", BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(failed, review);
            failed.HasReview = true;
            OperationFiles.Write(cpuJournal, new { status = "applied", preview = new { } });
            Strand(cpuJournal, -30);
            App.Operations.CpuApplyError = new IOException("The record was not saved under its own name.");
            await failed.ApplyCommand.ExecuteAsync(null);
            Soft(failed.CanRestore && !failed.CanChooseProcess,
                "A CPU selection that failed with its record under a temporary name keeps Restore | got: " + failed.CanRestore);
            check(failures.Count == 0, "Every temporary-record case on Processes and the CPU panel holds" + string.Concat(failures.Select(item => "\n    " + item)));
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            App.Operations.Review = null; App.Operations.Applies = null; App.Operations.Restores = null; App.Operations.ProcessSnapshot = null; App.Operations.ProcessPointer = null;
            App.Operations.CpuPointer = null;
            App.Operations.CpuApplyError = null;
            var probeStuck = false;
            try { if (!probe.HasExited) { probe.Kill(); probeStuck = !probe.WaitForExit(10000); } }
            catch (Exception error) { leftovers.Add(error); probeStuck = true; }
            if (probeStuck) leftovers.Add(new TimeoutException("The PING fixture " + probe.Id + " could not be confirmed ended, so " + root + " was left"));
            else try { Directory.Delete(root, true); } catch (Exception error) { leftovers.Add(error); }
            if (failure is not null && leftovers.Count != 0) throw new AggregateException("The temporary-record checks failed and their cleanup was not complete.", leftovers.Prepend(failure));
        }
        if (leftovers.Count != 0) throw new AggregateException("Temporary-record cleanup was not complete.", leftovers);
    }

    public static void WithoutBasePriority(string[] args)
    {
        if (!OpenProcessToken(Process.GetCurrentProcess().Handle, 0x28, out var token)) throw new Win32Exception();
        using (token)
        {
            if (!LookupPrivilegeValue(null, "SeIncreaseBasePriorityPrivilege", out var luid)) throw new Win32Exception();
            var removed = new TokenPrivilege { Count = 1, Luid = luid, Attributes = 4 };
            if (!AdjustTokenPrivileges(token, false, ref removed, 0, IntPtr.Zero, IntPtr.Zero) || Marshal.GetLastWin32Error() is not (0 or 1300)) throw new Win32Exception();
        }
        if (args is ["stop", var policyRoot, var exe])
            new ProcessPolicyHost(new ProcessPolicyStore(policyRoot), process => !SameFile(process.ExecutablePath, exe)).Run(CancellationToken.None, TimeSpan.Zero);
        else if (args is ["apply", var preview, var hash, var journal])
        {
            var id = OperationFiles.Read<ProcessControlPreview>(preview).Identity.ProcessId;
            new ProcessControlEngine(identity => identity.ProcessId != id).Apply(preview, hash, journal);
        }
    }

    public static async Task NativePolicyAsync(Action<bool, string> check)
    {
        check(PolicyRootSecurity.MarkerKey.StartsWith(@"Software\RooIndustriesSweepFixture-", StringComparison.Ordinal), "The native policy undo check keeps its root markers under its run's own fixture key");
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-native-policy-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var fixtures = new List<Process>();
        var retry = App.Operations.RetryRestore;
        var failures = new List<string>();
        var stuck = "";
        void Row(bool passed, string message)
        {
            Console.WriteLine((passed ? "PASS " : "FAIL ") + message);
            if (!passed) failures.Add(message);
        }
        Process Start(string name)
        {
            var exe = Path.Combine(root, name + ".exe");
            File.Copy(Path.Combine(Environment.SystemDirectory, "PING.EXE"), exe);
            var fixture = Process.Start(new ProcessStartInfo(exe, "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true }) ?? throw new InvalidOperationException("The fixture did not start.");
            fixtures.Add(fixture);
            return fixture;
        }
        string PathOf(Process fixture)
        {
            using var target = new ProcessTarget(fixture.Id);
            return target.Identity().ExecutablePath;
        }
        string Run(string file, params string[] args)
        {
            var info = new ProcessStartInfo(file) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
            foreach (var arg in args) info.ArgumentList.Add(arg);
            using var child = Process.Start(info)!;
            var output = child.StandardOutput.ReadToEndAsync();
            var error = child.StandardError.ReadToEndAsync();
            var ended = false;
            try
            {
                if (child.WaitForExit(RooIndustriesJobChild.ChildDeadline)) { ended = true; return output.Result + error.Result; }
                child.Kill(true);
                ended = child.WaitForExit(10000);
                throw new TimeoutException(Path.GetFileName(file) + " " + (ended ? "was ended" : "was still running 10 s after it was ended") + " after " + RooIndustriesJobChild.ChildDeadline / 1000 + " s: " + (Task.WaitAll([output, error], 10000) ? output.Result + " " + error.Result : "its output stayed open for 10 s"));
            }
            finally { if (!ended) stuck += " " + child.Id; }
        }
        string Child(params string[] args) => Run(Environment.ProcessPath!, ["without-base-priority", .. args]);
        var leftovers = new List<Exception>();
        Exception? failure = null;
        try
        {
            var governed = Start("roo-industries-governed-" + Guid.NewGuid().ToString("N")[..8]);
            var exe = PathOf(governed);
            governed.PriorityClass = ProcessPriorityClass.RealTime;
            governed.Refresh();
            if (governed.PriorityClass != ProcessPriorityClass.RealTime) { Console.WriteLine("SKIP Realtime priority rows need an administrator token"); return; }
            var policyRoot = Path.Combine(root, "process-rules");
            Directory.CreateDirectory(policyRoot);
            PolicyRootSecurity.Secure(policyRoot);
            var store = new ProcessPolicyStore(policyRoot);
            var ruleId = Guid.NewGuid().ToString("N");
            OperationFiles.Write(Path.Combine(store.RulesDirectory, ruleId + ".json"), new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = ruleId, Revision = ruleId, Owner = OperationOwner.Current(), Name = "Realtime fixture", Enabled = true, MatchMode = "filename",
                ExecutablePath = exe, ExecutableHash = null, Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") }, CpuSelection = null,
            });
            ProcessPolicyHost Host() => new(store, process => !SameFile(process.ExecutablePath, exe));
            Host().Tick();
            governed.Refresh();
            Row(governed.PriorityClass == ProcessPriorityClass.BelowNormal, "The governor lowers a Realtime fixture | got: " + governed.PriorityClass);
            OperationFiles.Write(store.SettingsPath, new GovernorSettings(1, true));
            var stop = Child("stop", policyRoot, exe);
            governed.Refresh();
            var instance = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Single(item => item.Process.ProcessId == governed.Id);
            App.Operations.GovernorRead = () => Task.FromResult(GovernorProbe.Read(policyRoot));
            App.Operations.RetryRestore = () => Task.Run(() => Host().Run(CancellationToken.None, TimeSpan.Zero));
            var rules = new ProcessControlsViewModel();
            await rules.RefreshRulesCommand.ExecuteAsync(null);
            Row(governed.PriorityClass == ProcessPriorityClass.BelowNormal && rules.RetryAvailable && instance.Error?.Contains("SeIncreaseBasePriorityPrivilege", StringComparison.Ordinal) == true,
                "A governor stop without the privilege a Realtime original needs changes nothing, keeps Retry and names the privilege | got: " + governed.PriorityClass + " | " + instance.Status + " " + instance.Error + " | " + rules.GovernorDetail + " | " + stop.Trim());
            var record = OperationFiles.Read<ProcessControlJournal>(instance.JournalPath);
            var change = record.Changes.Single();
            governed.PriorityClass = ProcessPriorityClass.High;
            change.Status = "restoreIntent";
            change.Observed = JsonSerializer.SerializeToElement("High");
            change.Error = "Restoration readback did not match the saved original.";
            change.ErrorKind = null;
            OperationFiles.Write(instance.JournalPath, record);
            await rules.RetryRestoreCommand.ExecuteAsync(null);
            governed.Refresh();
            Row(governed.PriorityClass == ProcessPriorityClass.RealTime && !rules.RetryAvailable,
                "Retry after a restore Windows clamped to High puts the Realtime original back | got: " + governed.PriorityClass + " | " + rules.Status + " | " + rules.GovernorDetail);

            var engine = new ProcessControlEngine(identity => !fixtures.Any(fixture => fixture.Id == identity.ProcessId));
            var target = 0;
            App.Operations.Review = desired =>
            {
                var directory = Path.Combine(root, Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(directory);
                var preview = Path.Combine(directory, "preview.json");
                var plan = engine.Preview(target, desired);
                OperationFiles.Write(preview, plan);
                return new(plan, preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            };
            App.Operations.Restores = journal => engine.RestoreApplyOnce(journal, root, null);
            async Task<ProcessControlsViewModel> Open(Process fixture, string priority)
            {
                target = fixture.Id;
                using (var read = new ProcessTarget(fixture.Id)) App.Operations.ProcessSnapshot = read.Snapshot();
                var page = new ProcessControlsViewModel { SelectedProcess = new CpuProcessChoice(fixture.Id, "Undo fixture") };
                await (Task)typeof(ProcessControlsViewModel).GetField("_readTask", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(page)!;
                var control = page.Controls.Single(row => row.Name == "cpuPriority");
                control.Selected = control.Options.Single(option => option.Value?.GetString() == priority);
                await page.PreviewCommand.ExecuteAsync(null);
                await page.ApplyCommand.ExecuteAsync(null);
                return page;
            }

            var lowered = Start("roo-industries-realtime-apply");
            lowered.PriorityClass = ProcessPriorityClass.BelowNormal;
            App.Operations.Applies = review => { var output = Child("apply", review.PreviewPath, review.Hash, review.JournalPath); return File.Exists(review.JournalPath) ? OperationFiles.Read<ProcessControlJournal>(review.JournalPath) : throw new InvalidOperationException(output); };
            var realtime = await Open(lowered, "Realtime");
            lowered.Refresh();
            Row(lowered.PriorityClass == ProcessPriorityClass.BelowNormal && realtime.CanRestore && realtime.Detail.Contains("SeIncreaseBasePriorityPrivilege", StringComparison.Ordinal),
                "Apply once to Realtime without the privilege changes nothing, keeps Undo and names the privilege | got: " + lowered.PriorityClass + " | " + realtime.Status + " | " + realtime.Detail);
            await realtime.RestoreCommand.ExecuteAsync(null);
            lowered.Refresh();
            Row(lowered.PriorityClass == ProcessPriorityClass.BelowNormal && !realtime.CanRestore, "Undo of that refused Realtime change clears Undo | got: " + realtime.Status + " | " + realtime.Detail);

            var legacy = Start("roo-industries-legacy-snapshot");
            legacy.PriorityClass = ProcessPriorityClass.Normal;
            var backup = Path.Combine(root, "process-profile-backup.json");
            var earlier = legacy.StartTime.ToUniversalTime().AddSeconds(-1).ToString("O");
            void WriteProfile(string? processStartTimeUtc) => OperationFiles.Write(backup, new
            {
                actionId = "performance.applyProfile", backupId = "legacy", profileId = "legacy", dryRun = false,
                snapshots = new[] { new
                {
                    processId = legacy.Id, processName = "roo-industries-legacy-snapshot", executablePath = PathOf(legacy),
                    originalPriorityClass = "Normal", appliedPriorityClass = "BelowNormal", capturedAtUtc = earlier,
                    processStartTimeUtc, startTimeUtc = legacy.StartTime.ToUniversalTime().ToString("O"),
                } },
            });
            WriteProfile(earlier);
            var pointer = Path.Combine(root, "settings", "process-profile-recovery.json");
            OperationFiles.Write(pointer, new { path = backup, id = "legacy" });
            var snapshotBytes = File.ReadAllBytes(backup);
            var pointerBytes = File.ReadAllBytes(pointer);
            bool Kept() => File.ReadAllBytes(backup).AsSpan().SequenceEqual(snapshotBytes) && File.ReadAllBytes(pointer).AsSpan().SequenceEqual(pointerBytes);
            App.Operations.Applies = review => engine.Apply(review.PreviewPath, review.Hash, review.JournalPath);
            var page = await Open(legacy, "AboveNormal");
            legacy.PriorityClass = ProcessPriorityClass.BelowNormal;
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(), Name = "Legacy fixture", Enabled = true, MatchMode = "path",
                ExecutablePath = PathOf(legacy), ExecutableHash = null, Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("High") }, CpuSelection = null,
            };
            string? refused = null;
            try { store.Save(rule); }
            catch (Exception error) { refused = error.Message; }
            var saved = store.ReadRules().Select(pair => pair.Rule).SingleOrDefault(item => item.RuleId == rule.RuleId);
            Row(refused is null && saved is { Enabled: true } && saved.ExecutablePath == rule.ExecutablePath,
                "A Background limits change for an earlier process with the same ID does not block a rule save | got: " + (refused ?? saved?.ExecutablePath));
            Row(Kept(),
                "That rule save leaves the saved Background limits change and its recovery pointer byte for byte");
            var reopened = new ProcessControlsViewModel();
            await reopened.InitializeAsync();
            Row(page.CanRestore && reopened.CanRestore, "After that rule save the page still offers Undo for the direct change | got: " + reopened.Status + " | " + reopened.Detail);
            store.SetPaused(false);
            Row(!store.Paused() && Kept(), "Starting the governor keeps the earlier process backup and pointer intact");
            WriteProfile(null);
            snapshotBytes = File.ReadAllBytes(backup);
            refused = null;
            try { store.Save(rule); }
            catch (InvalidOperationException error) { refused = error.Message; }
            Row(refused?.Contains("has no start time", StringComparison.Ordinal) == true && refused.Contains(backup, StringComparison.Ordinal) && Kept(),
                "A missing start time blocks the rule save and identifies the unchanged backup | got: " + refused);
            await page.RestoreCommand.ExecuteAsync(null);
            legacy.Refresh();
            Row(legacy.PriorityClass == ProcessPriorityClass.BelowNormal && page.CanRestore && page.Detail.Contains("has no start time", StringComparison.Ordinal),
                "Undo refuses a value a saved Background limits change with no start time may own, keeps Undo and names the reason | got: " + legacy.PriorityClass + " | " + page.Status + " | " + page.Detail);

            Host().Tick();
            var kept = Kept();
            var scripts = new DirectoryInfo(AppContext.BaseDirectory);
            while (!File.Exists(Path.Combine(scripts.FullName, "backend", "scripts", "Restore-ProcessProfileBackup.ps1"))) scripts = scripts.Parent ?? throw new DirectoryNotFoundException("backend\\scripts\\Restore-ProcessProfileBackup.ps1 not found above " + AppContext.BaseDirectory);
            App.Live.ProcessRestore = recovery => Run("powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(scripts.FullName, "backend", "scripts", "Restore-ProcessProfileBackup.ps1"), "-BackupPath", recovery.Path, "-ConfirmApply");
            App.Live.ProcessProfileRecovery = new(backup, "legacy");
            App.Live.Classification = new() { Processes = [new ProcessItem { Pid = legacy.Id, Name = "roo-industries-legacy-snapshot", Category = "backgroundApp", WorkingSetBytes = 1024 }] };
            var profiles = new PerformanceProfilesViewModel();
            await profiles.InitializeAsync();
            await profiles.RestoreProfileCommand.ExecuteAsync(null);
            legacy.Refresh();
            var still = Kept();
            Row(!store.Paused() && kept && still && profiles.RestoreAvailable && App.Live.ProcessProfileRecovery?.Path == backup && profiles.ActionDetail.Contains("start time could not be verified", StringComparison.Ordinal),
                "A governor pass and Restore preserve the damaged backup and pointer, name the missing start time and keep Undo"
                + " | kept after pass " + kept + " | kept after Restore " + still + " | " + legacy.PriorityClass + " | " + profiles.ActionTitle + " | " + profiles.ActionDetail);
            check(failures.Count == 0, "Every native process policy undo row holds" + string.Concat(failures.Select(item => "\n    " + item)));
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            App.Operations.GovernorRead = null; App.Operations.RetryRestore = retry; App.Operations.Review = null; App.Operations.Applies = null; App.Operations.Restores = null;
            App.Operations.ProcessSnapshot = null; App.Operations.ProcessPointer = null;
            App.Live.ProcessRestore = null; App.Live.ProcessProfileRecovery = null; App.Live.Classification = null;
            foreach (var fixture in fixtures)
                using (fixture)
                    try { if (!fixture.HasExited) { fixture.Kill(); if (!fixture.WaitForExit(10000)) stuck += " " + fixture.Id; } }
                    catch (Exception error) { leftovers.Add(error); stuck += " " + fixture.Id; }
            if (stuck.Length != 0) leftovers.Add(new TimeoutException("The PING fixtures or helpers" + stuck + " could not be confirmed ended, so " + root + " was left"));
            else
                try { Directory.Delete(root, true); } catch (Exception error) { leftovers.Add(error); }
            if (failure is not null && leftovers.Count != 0) throw new AggregateException("The native process policy undo checks failed and their cleanup was not complete.", leftovers.Prepend(failure));
            if (leftovers.Count != 0) throw new AggregateException("Native process policy undo cleanup was not complete.", leftovers);
        }
    }

    private static bool SameFile(string left, string right) => string.Equals(Path.GetFileName(left), Path.GetFileName(right), StringComparison.OrdinalIgnoreCase);

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct TokenPrivilege { public uint Count; public long Luid; public uint Attributes; }

    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out SafeFileHandle token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool LookupPrivilegeValue(string? system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(SafeFileHandle token, bool disableAll, ref TokenPrivilege state, int length, IntPtr previous, IntPtr needed);
}
