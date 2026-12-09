using System.Reflection;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ActionOrderChecks
{
    public static async Task RunAsync(Action<bool, string> check)
    {
        var failures = new List<string>();
        void Case(bool passed, string name)
        {
            Console.WriteLine((passed ? "PASS " : "FAIL ") + name);
            if (!passed) failures.Add(name);
        }
        void Set(object target, string field, object? value) => target.GetType().GetField(field, BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(target, value);
        var gate = new TaskCompletionSource();
        Task Held() => gate.Task;
        async Task Read(string page, bool during, Func<Task> start, Func<Task<bool>> act, Func<string> status, Func<bool> busy)
        {
            gate = new(TaskCreationOptions.RunContinuationsAsynchronously);
            var init = start();
            var (started, acted) = (false, "");
            if (during) { started = await act(); acted = status(); }
            gate.SetException(new IOException("Controlled saved read failure"));
            await init;
            if (!during) { started = await act(); acted = status(); }
            Case((during ? !started : started && status() == acted) && !busy(),
                page + (during ? ": no action starts while the saved read runs" : ": an action after the saved read keeps its own status"));
        }

        App.Live.LastError = null; App.Live.BeforeInstalledApps = null; App.Live.AfterInstalledApps = null;
        App.Live.Inventory = new ProcessInventory { Processes = [new ProcessItem { Pid = 4242, Name = "launcher.exe", Category = "backgroundApp" }] };
        App.Live.InstalledApps = new InstalledAppInventory { Apps = [new InstalledApp { AppId = "registry:orders", DisplayName = "Roo Industries Fixture Orders", SourceType = "registry" }], Complete = true };
        App.Operations.LastRemoval = null; App.Operations.RemovalHistory = []; App.Operations.FileRestore = null;
        App.Operations.ProcessPointer = null; App.Operations.ProcessReadGate = null;
        App.Operations.GameSessions = [new GameSessionEntry(@"C:\Fixture\orders-session", new ProtectedSessionStatus(null, true, null))];
        try
        {
            foreach (var during in new[] { true, false })
            {
                App.Operations.CpuPointer = "orders-cpu-journal.json";
                OptimizerService.JournalGate = Held;
                var cpu = new CpuSetsViewModel();
                await Read("CPU sets", during, cpu.InitializeAsync,
                    () => { if (!cpu.CanChooseProcess) return Task.FromResult(false); cpu.SelectedProcess = cpu.Processes[0]; return Task.FromResult(true); },
                    () => cpu.Status, () => cpu.Busy);
                OptimizerService.JournalGate = null;
                App.Operations.CpuPointer = null;

                App.Operations.GovernorRead = async () => { await gate.Task; return App.Operations.Governor; };
                var processes = new ProcessControlsViewModel();
                await Read("Processes", during, processes.InitializeAsync,
                    () => { if (!processes.CanEdit) return Task.FromResult(false); processes.SelectedProcess = processes.Processes[0]; return Task.FromResult(true); },
                    () => processes.Status, () => processes.Busy);
                App.Operations.GovernorRead = null;

                App.Operations.LastRemovalGate = Held;
                var removal = new BulkRemovalViewModel();
                await Read("Remove apps", during, removal.InitializeAsync,
                    async () => { if (!removal.CanSelect) return false; removal.SetSelection([removal.Apps[0]]); await removal.PreviewCommand.ExecuteAsync(null); return true; },
                    () => removal.Status, () => removal.Busy);
                App.Operations.LastRemovalGate = null;

                App.Operations.LaunchProfilesGate = Held;
                gate = new(TaskCreationOptions.RunContinuationsAsynchronously);
                var game = new GameSessionViewModel();
                var init = game.InitializeAsync();
                var chosen = new GameLauncherChoice(4200, "other.exe", "other");
                if (during) game.SelectedLauncher = chosen;
                gate.SetException(new IOException("Controlled saved read failure"));
                await init;
                App.Operations.LaunchProfilesGate = null;
                Case(during ? game.SelectedSession is null && game.SelectedLauncher == chosen : game.SelectedSession?.SessionRoot == @"C:\Fixture\orders-session",
                    during ? "Games: a launcher picked while the saved launch settings load stays picked" : "Games: an untouched page still opens the running session");

                var stop = new BulkRemovalViewModel();
                Set(stop, "_review", new BulkRemovalReview(new BulkRemovalPlan(), "orders-preview.json", "fixture-hash", "orders-journal.json"));
                Set(stop, "_phase", "preview");
                var running = new TaskCompletionSource<OptimizerResult<BulkRemovalJournal>>(TaskCreationOptions.RunContinuationsAsynchronously);
                var cancel = new TaskCompletionSource<OptimizerResult<BulkRemovalJournal>>(TaskCreationOptions.RunContinuationsAsynchronously);
                App.Operations.ApplyRemoval = () => running.Task;
                App.Operations.CancelRemoval = () => cancel.Task;
                var apply = stop.ApplyCommand.ExecuteAsync(null);
                Set(stop, "_journalObserved", true);
                var stopping = stop.CancelCommand.ExecuteAsync(null);
                if (during) { running.SetException(new IOException("Controlled removal failure")); await apply; cancel.SetResult(new() { Status = "success" }); await stopping; }
                else { cancel.SetResult(new() { Status = "success" }); await stopping; running.SetException(new IOException("Controlled removal failure")); await apply; }
                App.Operations.ApplyRemoval = null; App.Operations.CancelRemoval = null;
                Case(stop.Status == "Removal needs checking." && !stop.Busy,
                    during ? "Remove apps: a Stop that returns after the removal ended keeps the removal's result" : "Remove apps: a Stop that returns first still ends on the removal's result");
            }
        }
        finally
        {
            OptimizerService.JournalGate = null;
            App.Operations.CpuPointer = null; App.Operations.GovernorRead = null; App.Operations.LastRemovalGate = null; App.Operations.LaunchProfilesGate = null;
            App.Operations.ApplyRemoval = null; App.Operations.CancelRemoval = null; App.Operations.GameSessions = [];
        }
        check(failures.Count == 0, "A page's saved-state read never replaces the result of an action, in either order"
            + (failures.Count == 0 ? "" : " | failed: " + string.Join("; ", failures)));
    }
}
