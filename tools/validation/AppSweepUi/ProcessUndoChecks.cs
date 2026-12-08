using System.Diagnostics;
using System.Reflection;
using System.Text.Json;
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
            await page.RestoreCommand.ExecuteAsync(null);
            probe.Refresh();
            check(probe.PriorityClass == ProcessPriorityClass.Idle && !page.CanRestore && page.CanEdit && App.Operations.ProcessPointer is null
                    && page.Status == ProcessControlEngine.LeftAsSet && page.Detail == "CPU priority: left as another program set it",
                "Undo after another program changed the CPU priority keeps its value, says which setting it left and unlocks the page" + " | got: " + page.Status + " | " + page.Detail);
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
            var stranded = Strand(young.JournalPath, 600);
            App.Operations.ProcessPointer = young.JournalPath;
            var opened = new ProcessControlsViewModel();
            await opened.InitializeAsync();
            Soft(opened.CanRestore && !opened.CanEdit && opened.Detail == OperationFiles.Finishing,
                "Opening Processes while the last change is still being saved keeps Undo and refuses another change"
                + " | got: " + opened.CanRestore + " " + opened.CanEdit + " " + opened.Detail);
            File.SetLastWriteTimeUtc(stranded, DateTime.UtcNow.AddSeconds(-30));
            await opened.ObserveAsync();
            Soft(opened.CanRestore && !opened.CanEdit && opened.Detail != OperationFiles.Finishing,
                "The next check reads that change once it is saved and still offers Undo | got: " + opened.CanRestore + " " + opened.Detail);
            await opened.RestoreCommand.ExecuteAsync(null);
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
        finally
        {
            App.Operations.Review = null; App.Operations.Applies = null; App.Operations.Restores = null; App.Operations.ProcessSnapshot = null; App.Operations.ProcessPointer = null;
            App.Operations.CpuPointer = null;
            App.Operations.CpuApplyError = null;
            if (!probe.HasExited) { probe.Kill(); probe.WaitForExit(); }
            Directory.Delete(root, true);
        }
    }
}
