using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class SwitchRoundTripChecks
{
    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var definitions = catalog.Settings.ToDictionary(setting => setting.Id);
        WindowsTweakRow Fresh(TweakDefinition setting) { var row = new WindowsTweakRow(setting, definitions, _ => { }); row.ShowDetails = false; return row; }
        var simple = catalog.Settings.Where(setting => !setting.Advanced && setting.Options.Length > 1).ToArray();
        var withDefault = simple.Where(setting => Fresh(setting).ActionChoices.Any(choice => Reset(setting, choice.Id))).ToArray();
        var several = withDefault.Where(setting => setting.Options.Length > 2).ToArray();
        check(withDefault.Length > 150 && several.Length > 5, "The catalog has simple settings with a Windows default, " + withDefault.Length + " in all and " + several.Length + " with several choices");
        var turned = new List<string>();
        foreach (var setting in simple)
        {
            var row = Fresh(setting); var title = row.Title; var choice = row.Action; var offered = setting.Options.Select(option => option.Id).ToArray();
            void Show(string option) => row.Observe(new(setting.Id, setting.Name, true, [option], [], null, offered));
            Show(choice.Id); if (!row.ToggleOn || row.Title != title) { turned.Add(setting.Id + " on"); continue; }
            row.ToggleOn = false; if (!row.HasPendingChange) { if (!row.ChoiceStatus.StartsWith("Already on", StringComparison.Ordinal)) turned.Add(setting.Id + " off"); continue; }
            Show(row.Selected.Id); if (row.ToggleOn || row.HasPendingChange || row.Title != title) { turned.Add(setting.Id + " turned off reads " + row.Title); continue; }
            row.ToggleOn = true; if (row.Selected != choice || !row.HasPendingChange || row.Title != title) turned.Add(setting.Id + " on again");
        }
        check(turned.Count == 0, "All " + simple.Length + " simple settings with more than one choice keep their title through on, off and on again: " + turned.Count + " wrong. " + string.Join("; ", turned.Take(6)));
        await Group("two-option", withDefault.Except(several).Take(1).ToArray(), 1);
        await Group("several-choice", several.Take(1).ToArray(), 1);
        await Group("simple", withDefault, 150);
        await Group("simple two-choice, no Windows default,", simple.Except(withDefault).Where(setting => setting.Options.Length == 2).ToArray(), 10);

        async Task Group(string kind, TweakDefinition[] settings, int least)
        {
            var wrong = new List<string>(); var ran = 0;
            foreach (var setting in settings)
            {
                var ids = new[] { setting.Id }.Concat(setting.Alternatives ?? []).ToHashSet();
                var problem = await RoundTrip(Path.Combine(root, "switch-" + kind.Length + "-" + setting.Id), catalog with { Settings = catalog.Settings.Where(item => ids.Contains(item.Id)).ToArray(), Presets = [], Incompatible = null }, setting);
                if (problem is null) continue;
                ran++; if (problem.Length > 0) wrong.Add(setting.Id + " " + problem);
            }
            Console.WriteLine("Switched " + ran + " of " + settings.Length + " " + kind + " settings");
            check(ran >= least && wrong.Count == 0, "Every " + kind + " setting keeps its title when it is turned off, and turns on again after a refresh and a restart: " + ran + " run, " + wrong.Count + " wrong. " + string.Join("; ", wrong.Take(6)));
        }
    }
    static bool Reset(TweakDefinition setting, string id)
    {
        var option = setting.Options.Single(item => item.Id == id);
        return ActionChecks.WindowsDefault(option.Name) || ActionChecks.WindowsDefault(WindowsTweakPresentation.Choice(setting, option));
    }
    static async Task<string?> RoundTrip(string folder, TweakCatalog catalog, TweakDefinition setting)
    {
        var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture;
        async Task<WindowsTweaksViewModel> Open() { var opened = Fixture.OpenPage(); opened.ShowAdvanced = false; await opened.RefreshCommand.ExecuteAsync(null); return opened; }
        var model = await Open();
        WindowsTweakRow? Row() => model.Rows.SingleOrDefault(row => row.Id == setting.Id);
        if (Row() is not { IsApplied: false } start) return null;
        var title = start.Title; var choice = start.Action;
        async Task<bool> Apply() { var before = fixture.Applies; await model.ReviewCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); return fixture.Applies == before + 1; }
        string? On(string when)
        {
            var row = Row()!;
            if (row.ToggleOn || row.HasPendingChange || row.Title != title) return when + " it reads \"" + row.Title + "\" " + (row.ToggleOn ? "on" : "off") + ", not \"" + title + "\" off";
            row.ToggleOn = true;
            return row.Selected == row.Action && row.Action.Id == choice.Id && row.HasPendingChange && row.ToggleOn && row.Title == title ? null : when + " turning it on picks nothing";
        }
        if (On("At first") is { } first) return first;
        if (!await Apply()) return null;
        if (Row() is not { ToggleOn: true, HasPendingChange: false } on || on.Title != title) return "applied, it does not read on";
        on.ToggleOn = false;
        if (on.Title != title || !on.HasPendingChange || on.ToggleOn) return "turning it off changes its title or picks nothing";
        if (!await Apply()) return "turning it off does not apply";
        if (On("Turned off,") is { } off) return off;
        Row()!.ToggleOn = false; await model.RefreshCommand.ExecuteAsync(null);
        if (On("After a refresh") is { } refreshed) return refreshed;
        model = await Open();
        if (On("After a restart") is { } restarted) return restarted;
        return await Apply() && Row() is { ToggleOn: true, HasPendingChange: false } again && again.Title == title ? "" : "turning it on again does not apply";
    }
}
