using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class HomeChecks
{
    const string Plain = "See the changes";
    const string Failed = "Couldn't check what can be undone";

    public static async Task RunAsync(Action<bool, string> check)
    {
        static async Task Until(Func<bool> condition) { for (var i = 0; i < 250 && !condition(); i++) await Task.Delay(20); }
        static TweakInspection Inspection(params string[] on) => new(FakeOptimizerService.WindowsContext, "fixture", null,
            [.. new[] { "a", "b" }.Select(id => new TweakSettingStatus(id, id, true, on.Contains(id) ? ["on"] : ["off"], [], null))]);
        var saved = (App.Live.Inventory, App.Live.InstalledApps);
        var inspections = new List<TaskCompletionSource<TweakInspection>>(); var recoveries = new List<TaskCompletionSource<TweakRecovery>>();
        var preset = new TweakPreset(WindowsTweaksViewModel.FpsPresetId, "Fixture preset", [new("a", "on"), new("b", "on")]);
        try
        {
            App.Live.Inventory = new() { Summary = new(), Processes = [] }; App.Live.InstalledApps = new() { Apps = [] };
            App.Operations.CatalogRead = () => Task.FromResult(new TweakCatalogResult(new(1, "fixture", [], [preset]), "fixture"));
            App.Operations.InspectionRead = () => { lock (inspections) { inspections.Add(new(TaskCreationOptions.RunContinuationsAsynchronously)); return inspections[^1].Task; } };
            App.Operations.RecoveryRead = () => { lock (recoveries) { recoveries.Add(new(TaskCreationOptions.RunContinuationsAsynchronously)); return recoveries[^1].Task; } };
            var model = new DashboardViewModel();
            async Task Reads(int count, Func<Task> load)
            {
                await load(); await Until(() => inspections.Count == count && recoveries.Count == count);
                check(inspections.Count == count && recoveries.Count == count, "Home starts read " + count + " of the Windows settings");
            }
            void Fail(int read) { inspections[read].SetException(new IOException("Controlled settings read failure")); recoveries[read].SetException(new IOException("Controlled recovery read failure")); }
            void Finish(int read, params string[] on) { inspections[read].SetResult(Inspection(on)); recoveries[read].SetResult(new(null, null, null)); }

            await Reads(1, model.ReloadAsync);
            check(model.ShowPreset && model.PresetLabel == Plain && model.TweaksOn == "", "While Home loads, its button names no number of changes: " + model.PresetLabel);
            Fail(0); await Until(() => model.TweaksOn == Failed); await Task.Delay(100);
            check(model.ShowPreset && model.PresetLabel == Plain && model.TweaksOn == Failed, "After a failed first read Home says so and its button names no number: " + model.PresetLabel + ", " + model.TweaksOn);

            await Reads(2, model.ReloadAsync);
            Finish(1); await Until(() => model.PresetLabel != Plain && model.TweaksOn == "");
            check(model.ShowPreset && model.PresetLabel == "See the 2 changes" && model.TweaksOn == "", "A finished read puts its number on Home's button: " + model.PresetLabel);

            await Reads(3, model.ReloadAsync);
            Fail(2); await Until(() => model.PresetLabel == Plain && model.TweaksOn == Failed);
            check(model.ShowPreset && model.PresetLabel == Plain && model.TweaksOn == Failed, "A later failed read takes the old number and state off Home: " + model.PresetLabel + ", " + model.TweaksOn);

            await Reads(4, model.ReloadAsync); await Reads(5, model.InitializeAsync);
            Finish(4, "a"); await Until(() => model.PresetLabel == "See 1 change" && model.TweaksOn == "");
            inspections[3].SetResult(Inspection()); recoveries[3].SetException(new IOException("Controlled recovery read failure")); await Task.Delay(300);
            check(model.PresetLabel == "See 1 change" && model.TweaksOn == "", "An older read that ends last changes nothing on Home: " + model.PresetLabel + ", " + model.TweaksOn);

            await Reads(6, model.ReloadAsync);
            Finish(5, "a", "b"); await Until(() => !model.ShowPreset);
            check(!model.ShowPreset, "With every change in place Home hides the button");

            var timedOut = Inspection("b"); timedOut = timedOut with { Settings = [timedOut.Settings[0] with { Error = TweakEngine.FeaturesTimedOut }, timedOut.Settings[1]] };
            await Reads(7, model.ReloadAsync);
            inspections[6].SetResult(timedOut); recoveries[6].SetResult(new(null, null, null)); await Task.Delay(300);
            check(!model.ShowPreset, "A setting that could not be read yet is not counted");
            await Reads(8, model.InitializeAsync);
            Finish(7, "b"); await Until(() => model.ShowPreset && model.PresetLabel == "See 1 change");
            check(model.ShowPreset && model.PresetLabel == "See 1 change", "The next visit to Home reads again and shows the button: " + model.PresetLabel);
            await Reads(9, model.InitializeAsync);
            check(model.ShowPreset && model.PresetLabel == "See 1 change", "The old number stays on Home's button until the next read ends: " + model.PresetLabel);
            Finish(8); await Until(() => model.PresetLabel == "See the 2 changes");
            check(model.PresetLabel == "See the 2 changes", "A change made in Windows shows on the next visit to Home: " + model.PresetLabel);
        }
        finally
        {
            (App.Live.Inventory, App.Live.InstalledApps) = saved;
            App.Operations.CatalogRead = null; App.Operations.InspectionRead = null; App.Operations.RecoveryRead = null;
        }
    }
}
