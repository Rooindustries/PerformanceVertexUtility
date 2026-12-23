using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class SharedValueChecks
{
    const string RefreshRate = "windows.670228df8894e32e", WindowedGames = "windows.2d6f1c41f1387e03", FastStartup = "windows.2c7c4b59387c9e69", Hibernation = "windows.83a710923cb5a9bb";

    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var folder = 0;
        async Task<(Fixture Fixture, WindowsTweaksViewModel Model)> Open(string[] ids, int build = 26200, string? graphics = null)
        {
            var directory = Path.Combine(root, "shared-values-" + folder++);
            var fixture = new Fixture(directory, catalog with { Settings = ids.Select(id => catalog.Settings.Single(setting => setting.Id == id)).ToArray(), Presets = [], Incompatible = null }, build) { Missing = false };
            var path = Path.Combine(directory, "windows.json"); var state = OperationFiles.Read<TweakFixture>(path);
            if (graphics is not null)
            {
                var address = catalog.Settings.Single(setting => setting.Id == RefreshRate).Options[0].Changes[0].Address;
                var native = fixture.Windows.Read(address).NativeKey;
                for (var end = native.IndexOf('\\', 1); end > 0; end = native.IndexOf('\\', end + 1)) state.Keys.TryAdd(native[..end].ToUpperInvariant(), new(native[..end], "fixture", []));
                state.Keys[native.ToUpperInvariant()] = new(native, "fixture", new() { [address.ValueName!.ToUpperInvariant()] = new(address.ValueName, 1, System.Text.Encoding.Unicode.GetBytes(graphics + '\0')) });
            }
            var power = new ControlAddress("hibernation", "system", "configuration");
            state.Controls[power.Key] = new(power, power.Key, "power-capabilities:s4=True", ControlValues.From(new { mode = "Reduced", enabled = 1, configuredType = 1, defaultEnabled = 1, sizePercent = 0, fastStartup = 1 }));
            OperationFiles.Write(path, state);
            App.Operations = fixture; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
            return (fixture, model);
        }
        static WindowsTweakRow Row(WindowsTweaksViewModel model, string id) => model.Rows.Single(row => row.Id == id);
        static void Pick(WindowsTweaksViewModel model, string id, string option) { var row = Row(model, id); row.Selected = row.Choices.Single(choice => choice.Id == option); }
        static string Option(WindowsTweaksViewModel model, string id, string name) => Row(model, id).Choices.Single(choice => WindowsTweakPresentation.PlainChoice(choice.Name) == name).Id;
        static string Lines(WindowsTweaksViewModel model) => string.Join(" | ", model.Changes.Select(change => change.Name + ": " + WindowsTweakPresentation.PlainChoice(change.Before) + " → " + WindowsTweakPresentation.PlainChoice(change.After)).Order(StringComparer.Ordinal));

        var (_, pair) = await Open([RefreshRate, WindowedGames], graphics: "VRROptimizeEnable=0;SwapEffectUpgradeEnable=0;Other=7;");
        string rate = Row(pair, RefreshRate).Name, windowed = Row(pair, WindowedGames).Name;
        Pick(pair, RefreshRate, Option(pair, RefreshRate, "On")); Pick(pair, WindowedGames, Option(pair, WindowedGames, "On"));
        await pair.ReviewCommand.ExecuteAsync(null);
        check(Lines(pair) == rate + ": Off → On | " + windowed + ": Off → On" && pair.Status == "2 changes ready to review", "Two picked settings in one registry value each get their own review line and count: " + pair.Status + " " + pair.Detail + Lines(pair));
        check(pair.Changes.All(change => !change.ToString().Contains("WindowsChangeRow") && change.ToString().StartsWith(change.Name + ": ", StringComparison.Ordinal)) && pair.Rows.All(row => row.ToString() == row.Name),
            "Screen readers read a setting and a review line by name: " + pair.Rows[0] + ", " + pair.Changes[0]);
        pair.Approved = true; await pair.ApplyCommand.ExecuteAsync(null);
        check(pair.Status == "Windows settings saved" && pair.Detail == "Reopen any open apps to finish.", "The finish note follows from the listed settings: " + pair.Status + " " + pair.Detail);
        check(pair.Profiles.Single().ToString() == "Windows settings", "The app's own profile is called Windows settings: " + pair.Profiles.Single());
        await pair.ReviewRestoreCommand.ExecuteAsync(null);
        check(Lines(pair) == rate + ": On → Off | " + windowed + ": On → Off", "The undo review lists both settings of one registry value: " + Lines(pair));
        pair.Approved = true; await pair.ApplyCommand.ExecuteAsync(null);
        check(pair.Status == "Windows settings undone", "The bar says the settings were undone: " + pair.Status);

        (_, pair) = await Open([RefreshRate, WindowedGames], graphics: "VRROptimizeEnable=1;SwapEffectUpgradeEnable=0;");
        Pick(pair, WindowedGames, Option(pair, WindowedGames, "On"));
        await pair.ReviewCommand.ExecuteAsync(null);
        check(Lines(pair) == windowed + ": Off → On", "Changing one setting of a shared value names only that one: " + Lines(pair));
        pair.Approved = true; await pair.ApplyCommand.ExecuteAsync(null);
        Pick(pair, RefreshRate, Option(pair, RefreshRate, "Off"));
        await pair.ReviewCommand.ExecuteAsync(null);
        check(Lines(pair) == rate + ": On → Off", "A setting that already matches is not listed beside its neighbor: " + Lines(pair));

        var reordered = 0; var raw = new List<string>(); var shares = catalog.Settings.Single(setting => setting.Id == RefreshRate).Options[0].Changes[0].Address;
        string[][] sets = [[RefreshRate], [WindowedGames], [RefreshRate, WindowedGames]];
        foreach (var start in new[] { null, "", "VRROptimizeEnable=0;" })
            foreach (var steps in sets.SelectMany(first => sets.SelectMany(second => sets.SelectMany(third => new[] { "Other", "Windows settings" }.Select(last => new[] { ("Other", first), ("Windows settings", second), (last, third) })))))
            {
                (var twice, pair) = await Open([RefreshRate, WindowedGames], graphics: start);
                string Text() => twice.Windows.Read(shares).Value is { } value ? System.Text.Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0') : "";
                foreach (var (profile, picks) in steps)
                {
                    pair.SelectedProfile = pair.Profiles.FirstOrDefault(item => item.ToString() == profile); pair.ProfileName = profile;
                    foreach (var id in picks) Pick(pair, id, Option(pair, id, id == RefreshRate ? "Off" : "On"));
                    await pair.ReviewCommand.ExecuteAsync(null); var (text, lines) = (Text(), Lines(pair));
                    pair.Approved = true; await pair.ApplyCommand.ExecuteAsync(null);
                    var moved = text != Text() && text.Split(';').Order().SequenceEqual(Text().Split(';').Order());
                    if (moved) reordered++;
                    if (lines.Contains('=') || (moved && lines != "")) raw.Add(lines + " for " + text + " to " + Text());
                }
            }
        check(raw.Count == 0 && reordered > 0, "A value that only gets its parts in another order has no review line: " + reordered + " reordered; " + string.Join("; ", raw.Distinct()));

        var (_, power) = await Open([FastStartup, Hibernation]);
        Pick(power, FastStartup, catalog.Settings.Single(setting => setting.Id == FastStartup).Options.Single(option => option.Name == "Disabled").Id); Pick(power, Hibernation, Option(power, Hibernation, "Full"));
        await power.ReviewCommand.ExecuteAsync(null);
        check(power.Changes.Select(change => change.Name).Order().SequenceEqual(power.Rows.Select(row => row.Name).Order()), "Two picked settings in one Windows control each get their own review line: " + power.Status + " " + power.Detail + Lines(power));

        var wrong = new List<string>(); var reviewed = 0;
        var shared = catalog.Settings.SelectMany(setting => setting.Options.SelectMany(option => option.Changes).Where(change => change.Selector is null)
            .Select(change => (setting.Id, Key: (change.Address.Hive + "\\" + change.Address.KeyPath + "\\" + change.Address.ValueName).ToUpperInvariant())).Distinct())
            .GroupBy(item => item.Key, item => item.Id).Where(group => group.Count() > 1).Select(group => group.ToArray()).ToArray();
        foreach (var group in shared)
            foreach (var build in new[] { 26200, 10586 })
                foreach (var ids in group.SelectMany((first, index) => group.Skip(index + 1).Select(second => new[] { first, second })).Concat(group.Select(id => new[] { id })))
                    foreach (var choices in ids.Aggregate(new[] { Array.Empty<string>() }, (made, id) => made.SelectMany(head => catalog.Settings.Single(setting => setting.Id == id).Options.Select(option => head.Append(option.Id).ToArray())).ToArray()))
                    {
                        var (fixture, model) = await Open(group, build, "");
                        if (ids.Where((id, index) => !Row(model, id).CanApplyChoice(choices[index])).Any()) continue;
                        Dictionary<string, string> Choices() => fixture.Engine.Detect().Settings.ToDictionary(status => status.Id, status => string.Join(",", status.ConfiguredChoices));
                        var before = Choices(); var unmatched = ids.Where((id, index) => !before[id].Split(',').Contains(choices[index])).ToArray();
                        for (var index = 0; index < ids.Length; index++) Pick(model, ids[index], choices[index]);
                        await model.ReviewCommand.ExecuteAsync(null);
                        if (model.Status == "Couldn't review Windows changes") continue;
                        if (!model.HasReview) { wrong.Add(build + " " + string.Join("+", choices) + " has no review: " + model.Status + " " + model.Detail); continue; }
                        reviewed++;
                        void Compare(string step, string lines, IEnumerable<string> changed)
                        {
                            var expected = changed.Select(id => Row(model, id).Name).Order(StringComparer.Ordinal).ToArray();
                            if (!lines.Split(" | ", StringSplitOptions.RemoveEmptyEntries).Select(line => line[..line.LastIndexOf(": ", StringComparison.Ordinal)]).SequenceEqual(expected)) wrong.Add(build + " " + string.Join("+", choices) + " " + step + " changes " + string.Join(", ", expected) + ", shows " + lines);
                        }
                        var review = Lines(model);
                        if (unmatched.Length == 0) { Compare("review", review, []); continue; }
                        model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                        if (model.Status != "Windows settings saved") { wrong.Add(build + " " + string.Join("+", choices) + " was not applied: " + model.Status + " " + model.Detail); continue; }
                        var several = unmatched.Any(id => catalog.Settings.Single(setting => setting.Id == id).Options.Single(option => option.Id == choices[Array.IndexOf(ids, id)]).Changes.Length > 1);
                        var applied = Choices(); var changed = group.Where(id => before[id] != applied[id] && (ids.Contains(id) ? unmatched.Contains(id) : several)).ToArray();
                        Compare("review", review, changed);
                        await model.ReviewRestoreCommand.ExecuteAsync(null);
                        Compare("undo", Lines(model), changed);
                    }
        check(shared.Length == 4 && reviewed > 20 && wrong.Count == 0, "Every catalog setting that shares a registry value is listed exactly when Apply changes it: " + shared.Length + " values, " + reviewed + " reviews, " + string.Join("; ", wrong.Take(12)));

        var definitions = catalog.Settings.ToDictionary(setting => setting.Id);
        var names = catalog.Settings.Select(setting => (Row: new WindowsTweakRow(setting, definitions, _ => { }), Values: setting.Options.SelectMany(option => option.Changes).Select(change => change.Address.ValueName!).ToArray())).ToArray();
        var bare = names.Where(item => item.Values.Any(value => value.Length > 6 && value.Skip(1).Any(char.IsUpper) && (item.Row.Name.Equals(value, StringComparison.OrdinalIgnoreCase) || item.Row.Name.EndsWith(": " + value, StringComparison.OrdinalIgnoreCase)))).Select(item => item.Row.Name).ToArray();
        check(bare.Length == 0, "No setting is named after its registry value: " + string.Join(", ", bare));
        var limitCatalog = new TweakCatalog(1, "restore-point-frequency-v1", [new("restore-point-frequency", "Restore-point creation frequency", "Recovery", "Fixture", 10240, null, ["*"], "none",
            [new("allow", "Allow creation", [new(new("LocalMachine", "Registry64", @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore", "value", "SystemRestorePointCreationFrequency"), 0)])], [new("Fixture", "fixture", "isolated UI validation")])], []);
        var (limitFixture, limit) = await Open([RefreshRate]); var engine = limitFixture.EngineFor(limitCatalog);
        var file = Path.Combine(root, "restore-point-plan.json"); OperationFiles.Write(file, engine.Preview("restore-point-0123456789abcdef", [new("restore-point-frequency", "allow")]));
        using (DataGeneration.BeginChange()) engine.Apply(file, OperationFiles.HashFile(file));
        await limit.RefreshCommand.ExecuteAsync(null); limit.SelectedProfile = limit.Profiles.Single(); await limit.ReviewRestoreCommand.ExecuteAsync(null);
        check(limit.Changes.Count == 1 && limit.Changes[0].Name == "Restore point time limit" && limit.Profiles.Single().ToString() == "Restore point time limit", "The restore point limit has a plain name in its undo review: " + limit.Profiles.Single() + ", " + Lines(limit));
    }
}
