using System.Text.Json;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class NewerBuildChecks
{
    const string PresetId = "gaming.fullscreen-optimizations.15.disabled";
    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        using var document = JsonDocument.Parse("""
        {"switches":{"newer":{"Type":"Registry","Header":"Newer build switch","Description":"Imported explanation.","Params":{"Section":"User","Path":"Software\\RooIndustriesUiModelFixture","Name":"Newer","ValueOn":"1","ValueOff":"0","ValueKind":"DWord"}},
          "removed":{"Type":"Registry","Header":"Removed build switch","Params":{"Section":"User","Path":"Software\\RooIndustriesUiModelFixture","Name":"Removed","ValueOn":"1","ValueOff":"0","ValueKind":"DWord"}}}}
        """);
        var saved = CustomTweaks.ParseConstructor(document.RootElement)
            .Select(entry => entry with { MaximumBuild = entry.Name == "Removed build switch" ? 22620 : 26200 }).ToArray();
        catalog = CustomTweaks.Merge(catalog, saved);
        var newest = catalog.CheckedThroughBuild!.Value;
        var (expected, opened, _) = await Load(root, catalog, newest);
        check(opened.Rows.Single(row => row.Name == "Newer build switch").Help == "Imported explanation.", "An imported setting shows its own text behind the details button");
        var owned = CustomTweaks.Merge(new(1, "ownership", [], []), [new("ownership.fixture", "File ownership: fixture.txt", "File permissions", "Raw ownership note", 10240, null, ["*"], "none",
            [new("take", "Take ownership", [], Controls: [new(new("file-ownership", @"selected:C:\fixture.txt", "permissions"), ControlValues.From(new { takeOwnership = true }))])], [new("Built-in", "selected file", "fixture")], Advanced: true)]).Settings.Single();
        var help = new WindowsTweakRow(owned, new Dictionary<string, TweakDefinition>(), _ => { }).Help;
        check(help.Contains("full control", StringComparison.Ordinal) && help.Contains("Files and folders inside don't get this access and stay as they are", StringComparison.Ordinal) && help.Contains("Rules that deny access still count", StringComparison.Ordinal),
            "A file ownership row keeps every permission warning: " + help);
        foreach (var build in new[] { newest + 100, newest + 10000 })
        {
            var (offered, model, fixture) = await Load(root, catalog, build);
            check(offered.Keys.Order().SequenceEqual(expected.Keys.Order()), "Every setting row is listed on Windows build " + build);
            check(offered[catalog.Settings.Single(setting => setting.Name == "Removed build switch").Id] == "unavailable",
                "A saved custom switch that stops at build 22620 stays unavailable on Windows build " + build);
            foreach (var group in catalog.Settings.GroupBy(setting => setting.Category))
                check(group.All(setting => offered[setting.Id] == expected[setting.Id]) && group.Any(setting => offered[setting.Id] != "unavailable"),
                    group.Key + " settings on Windows build " + build + " are offered as on build " + newest);
            var preset = catalog.Presets.Single(item => item.Id == PresetId);
            var addresses = preset.Selections.SelectMany(selection => catalog.Resolve(selection).Option.Changes).Select(change => change.Address).ToArray();
            model.SelectedPreset = new(preset.Id, preset.Name);
            await model.ReviewCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
            check(fixture.Applies == 1 && fixture.Windows.ReadState()?.Profiles.Single().Selections.ToHashSet().SetEquals(preset.Selections) == true
                && addresses.All(address => fixture.Windows.Read(address).Value is not null), "The " + preset.Name + " preset applies on Windows build " + build);
            await model.ReviewRestoreCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
            check(fixture.Windows.ReadState()?.Profiles.Length == 0 && addresses.All(address => fixture.Windows.Read(address).Value is null),
                "Undo restores the " + preset.Name + " preset on Windows build " + build);
        }
    }
    static async Task<(Dictionary<string, string> Offered, WindowsTweaksViewModel Model, Fixture Fixture)> Load(string root, TweakCatalog catalog, int build)
    {
        var fixture = new Fixture(Path.Combine(root, "newer-build-" + build), catalog, build) { Missing = false };
        App.Operations = fixture; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
        model.ShowAdvanced = true;
        var offered = model.Rows.ToDictionary(row => row.Id, row => row.UnavailableHere ? "unavailable" : string.Join(",", row.Choices.Where(choice => row.CanApplyChoice(choice.Id)).Select(choice => choice.Id)));
        return (offered, model, fixture);
    }
}
