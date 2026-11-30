using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class NoWayBackChecks
{
    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var news = catalog.Settings.Single(setting => setting.Id == "windows.1685f7eddddce555");
        var off = news.Options.Single(option => option.Changes.Single().Dword == 0).Id;
        var remove = news.Options.Single(option => option.Changes.Single().Dword is null).Id;
        var address = news.Options.Single(option => option.Id == off).Changes.Single().Address;
        var presets = catalog.Presets.Where(preset => preset.Selections.Any(selection => selection.SettingId == news.Id)).ToArray();
        var subset = catalog with { Settings = [news], Presets = presets, Incompatible = null };
        foreach (var scenario in new[] { "delete", "write", "undo" })
        {
            var directory = Path.Combine(root, "no-way-back-" + scenario);
            var fixture = new Fixture(directory, subset, 26100) { Missing = false };
            var path = Path.Combine(directory, "windows.json"); var data = OperationFiles.Read<TweakFixture>(path);
            var parts = address.KeyPath.Split('\\');
            for (var count = 1; count <= parts.Length; count++)
            {
                var key = @"\REGISTRY\MACHINE\" + string.Join('\\', parts.Take(count)); data.Keys.TryAdd(key.ToUpperInvariant(), new(key, "fixture", []));
            }
            if (scenario == "delete") data.Keys[(@"\REGISTRY\MACHINE\" + address.KeyPath).ToUpperInvariant()].Values[address.ValueName!.ToUpperInvariant()] = new(address.ValueName, 4, BitConverter.GetBytes(0u));
            OperationFiles.Write(path, data);
            bool Zero() => fixture.Windows.Read(address).Value?.Bytes.SequenceEqual(BitConverter.GetBytes(0u)) == true;
            var reviewed = "";
            async Task<WindowsTweaksViewModel> Pick(string option)
            {
                App.Operations = fixture; var model = new WindowsTweaksViewModel(); await model.RefreshCommand.ExecuteAsync(null);
                var row = model.Rows.Single(item => item.Id == news.Id); row.Selected = row.Choices.Single(choice => choice.Id == option);
                await model.ReviewCommand.ExecuteAsync(null); reviewed = model.Detail;
                model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                return model;
            }
            async Task<string> Undo(WindowsTweaksViewModel model)
            {
                await model.ReviewRestoreCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                return model.Status;
            }
            if (scenario == "undo")
            {
                var applied = await Pick(off);
                check(Zero() && fixture.Windows.ReadState()!.Profiles.Length == 1, "Off writes 0 while Windows allows writes");
                fixture.WriteRefused = target => target == address;
                var status = await Undo(applied);
                check(fixture.Windows.Read(address).Value is null && fixture.Windows.ReadState()!.Profiles.Length == 0,
                    "Undo is never blocked by the way-back check: it removes the 0 after Windows starts refusing writes to the value (" + status + ")");
                continue;
            }
            fixture.WriteRefused = target => target == address;
            var before = OperationFiles.HashFile(path);
            var picked = scenario == "delete" ? remove : off;
            var model = await Pick(picked);
            var undone = await Undo(model);
            check(OperationFiles.HashFile(path) == before && fixture.Windows.ReadState()?.Profiles is null or { Length: 0 },
                "Picking " + (scenario == "delete" ? "Remove this override on a value Windows lets PVU delete but not write back" : "Off on a value Windows won't let PVU write")
                + ", applying and undoing leaves the value as it was with nothing held (" + undone + ")");
            var row = model.Rows.Single(item => item.Id == news.Id);
            check(row.CanApplyChoice(picked) && reviewed.Contains(news.Name + " is not supported on this Windows build or edition.", StringComparison.Ordinal),
                "The page still shows that choice, and its review says it is not supported here: " + reviewed);
            var refused = false;
            try { fixture.Engine.Preview("my-settings", [new(news.Id, picked)]); } catch (InvalidDataException) { refused = true; }
            check(refused, "A direct review of that choice is refused");
            foreach (var preset in presets.Where(preset => preset.Selections.Contains(new(news.Id, picked))))
            {
                var message = "";
                try { fixture.Engine.PreviewPreset("preset-" + preset.Id, preset.Id); } catch (InvalidDataException error) { message = error.Message; }
                check(message == "None of this preset's settings are available on this PC.", "Preset " + preset.Id + " skips that choice and, with nothing left, applies nothing");
            }
            check(OperationFiles.HashFile(path) == before && (scenario == "write" ? fixture.Windows.Read(address).Value is null : Zero()), "Refused reviews leave the value untouched");
        }
    }
}
