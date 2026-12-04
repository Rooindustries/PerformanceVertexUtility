using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite
{
    static class App
    {
        public static LiveDataService Live { get; set; } = null!;
        public static OptimizerService Operations { get; set; } = null!;
    }
}

static class CpuPanelChecks
{
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessDefaultCpuSets(IntPtr process, [Out] uint[] ids, uint count, out uint needed);

    static uint[] Assigned(Process process)
    {
        var ids = new uint[1024];
        if (!GetProcessDefaultCpuSets(process.Handle, ids, (uint)ids.Length, out var needed)) throw new Win32Exception();
        return ids.Take((int)needed).Order().ToArray();
    }

    public static async Task Run(List<string> failures, string repo, string fixture)
    {
        void Soft(bool passed, string message)
        {
            Console.WriteLine((passed ? "PASS " : "FAIL ") + message);
            if (!passed) failures.Add(message);
        }
        var root = Path.Combine(fixture, "cpu-panel");
        var previous = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT");
        var ping = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true };
        using var probe = Process.Start(ping)!;
        OptimizerService? operations = null;
        try
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", repo);
            operations = BoundChecks.Leased(Path.Combine(root, "operations"));
            App.Operations = operations;
            App.Live = new LiveDataService(new BackendLocator(), Path.Combine(root, "settings"));
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", previous);
            var original = Assigned(probe);
            var read = await operations.ReadCpuSetsAsync(probe.Id);
            var chosen = read.Data!.Topology.First(cpu => cpu.Available && !original.Contains(cpu.Id)).Id;
            var review = await operations.PreviewCpuSetsAsync(probe.Id, [chosen], false);
            var applied = await operations.ApplyCpuSetsAsync(review);
            var given = applied.RestoreAvailable && Assigned(probe).SequenceEqual([chosen]);
            Soft(given, "The CPU panel's backend gives the fixture one CPU, checked in Windows");
            if (!given) return;
            bool Found() => string.Equals(operations.FindLastJournal("cpu"), review.JournalPath, StringComparison.OrdinalIgnoreCase);
            using (OperationFiles.Lock(review.JournalPath))
                Soft(Found(), "The CPU panel finds its last selection while the backend holds that selection's lock");

            var temporary = OperationFiles.TemporaryPath(review.JournalPath);
            File.Move(review.JournalPath, temporary);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(600));
            var page = new CpuSetsViewModel();
            await page.InitializeAsync();
            Soft(page.CanRestore && page.Detail == OperationFiles.Finishing,
                "Opening the CPU panel while its last selection is still being saved offers Restore and says it is still finishing"
                + " | got: " + page.CanRestore + " " + page.Detail);
            await page.RestoreCommand.ExecuteAsync(null);
            Soft(page.CanRestore && page.Detail == OperationFiles.Finishing && Assigned(probe).SequenceEqual([chosen]),
                "Restore while that selection is still being saved says it is still finishing and changes nothing | got: " + page.Detail);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
            Soft(Found() && !File.Exists(review.JournalPath) && File.Exists(temporary),
                "Looking up a saved selection left under its temporary name never publishes it");
            var pointer = Path.Combine(root, "operations", "cpu-active.txt");
            var carriedPointer = OperationFiles.TemporaryPath(pointer);
            File.Move(pointer, carriedPointer);
            File.SetLastWriteTimeUtc(carriedPointer, DateTime.UtcNow.AddSeconds(-30));
            Soft(Found() && !File.Exists(pointer), "The CPU panel finds its last selection when the pointer to it was left under its temporary name");
            File.Move(carriedPointer, pointer);
            await page.RestoreCommand.ExecuteAsync(null);
            var back = Assigned(probe);
            Soft(!page.CanRestore && back.SequenceEqual(original),
                "Restore once that selection is saved puts back the original CPU selection, checked in Windows"
                + " | got: " + page.Status + " " + page.Detail + " | " + string.Join(",", back));
        }
        catch (Exception error) { Soft(false, "The CPU panel check stopped: " + error.GetType().Name + ": " + error.Message); }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", previous);
            var lease = typeof(OptimizerService).GetField("_storageLease", BindingFlags.Instance | BindingFlags.NonPublic);
            (lease?.GetValue(operations) as IDisposable)?.Dispose();
            if (!probe.HasExited) { probe.Kill(); probe.WaitForExit(); }
        }
    }
}
