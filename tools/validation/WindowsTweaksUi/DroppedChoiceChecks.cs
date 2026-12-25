using System.Text.Json;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class DroppedChoiceChecks
{
    const string Own = "my-settings", Other = "other", Key = @"Software\RooIndustriesUiModelFixture";
    static readonly ControlAddress Service = new("service", "wuauserv", "running");
    static RegistryAddress Address(string name) => new("CurrentUser", "Registry64", Key, "value", name);
    static TweakDefinition Setting(string id, Func<uint, TweakAssignment[]> changes, Func<uint, ControlAssignment[]>? controls = null) => new(id, id, "Apps", "Fixture", 10240, null, ["*"], "none",
        [new("on", "On", changes(1), Controls: controls?.Invoke(1)), new("off", "Off", changes(0), Controls: controls?.Invoke(0))], [new("Fixture", "fixture", "isolated UI validation")]);
    static TweakDefinition Plain(string id, params string[] values) => Setting(id, number => [.. (values.Length == 0 ? [id] : values).Select(name => new TweakAssignment(Address(name), number))]);
    static TweakCatalog Listing(params TweakDefinition[] settings) => new(1, "dropped", settings, [new(WindowsTweaksViewModel.FpsPresetId, "Fixture preset", [new("preset", "on")])]);
    static TweakCatalog Without(TweakCatalog catalog, IReadOnlySet<string> unsupported, IReadOnlySet<string> unlisted) => catalog with
    {
        Settings = [.. catalog.Settings.Where(item => !unlisted.Contains(item.Id)).Select(item => unsupported.Contains(item.Id) ? item with { MinimumBuild = 30000 } : item)],
        Presets = unlisted.Contains("preset") ? [] : catalog.Presets
    };
    static void Edit(string path, Action<TweakFixture> change) { var data = OperationFiles.Read<TweakFixture>(path); change(data); OperationFiles.Write(path, data); }
    static void Put(TweakFixture data, string name, RegistryValueData? value)
    {
        var native = @"\REGISTRY\USER\" + data.Context.Owner.UserSid + @"\" + Key;
        for (var end = native.IndexOf('\\', 1); end > 0; end = native.IndexOf('\\', end + 1)) data.Keys.TryAdd(native[..end].ToUpperInvariant(), new(native[..end], "fixture", []));
        data.Keys.TryAdd(native.ToUpperInvariant(), new(native, "fixture", []));
        var values = data.Keys[native.ToUpperInvariant()].Values;
        if (value is null) values.Remove(name.ToUpperInvariant()); else values[name.ToUpperInvariant()] = value;
    }
    static RegistryValueData Number(string name, int value) => new(name, 4, BitConverter.GetBytes(value));
    static void Set(Fixture fixture, TweakCatalog catalog, string folder, string profile, TweakSelection[] selections)
    {
        var engine = fixture.EngineFor(catalog); var plan = engine.Preview(profile, selections); var path = Path.Combine(folder, plan.OperationId + ".json");
        OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path));
    }
    static async Task<WindowsTweaksViewModel> Open(bool advanced) { var model = Fixture.OpenPage(); model.ShowAdvanced = advanced; await model.RefreshCommand.ExecuteAsync(null); return model; }
    static async Task Apply(WindowsTweaksViewModel model) { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
    static string Saved(Fixture fixture, string profile) => string.Join(",", fixture.Choices.Read().Profiles.Where(item => item.Id == profile).SelectMany(item => item.Selections).Select(item => item.SettingId + "=" + item.OptionId).Order(StringComparer.Ordinal));

    static string Shown(WindowsTweaksViewModel model) => string.Join("\n", model.Rows.Select(row => string.Join("|", row.Id, row.Current, row.ToggleOn, row.StateLabel, row.Selected.Id, row.Saved.Id, row.Action.Id))
        .Append(string.Join("|", model.SelectionText, model.AllSettings.SelectedCount, model.CanPickReview, model.CanClear, model.CanReview, model.CanRestore, model.HasPendingChanges, model.StaleNotice, model.ProfileId, string.Join(",", model.Profiles))));

    static async Task Same(WindowsTweaksViewModel model, bool advanced, string label, Action<bool, string> check)
    {
        var page = await Open(true); page.ShowAdvanced = advanced; var other = Shown(page).Split('\n');
        check(Shown(model).Split('\n').SequenceEqual(other), label + " the page shows what reopening it shows: " + string.Join(" / ", Shown(model).Split('\n').Except(other)));
    }

    public static async Task Run(string root, Action<bool, string> check)
    {
        var kept = App.Operations;
        try { await Beside(root, check); await Elsewhere(root, check); await Refused(root, check); await AtOnce(root, check); await Mixed(root, check); }
        finally { App.Operations = kept; }
    }

    static async Task Beside(string root, Action<bool, string> check)
    {
        var catalog = Listing(Plain("a"), Plain("b"), Plain("c"), Plain("d"), Plain("preset")); HashSet<string> none = [], changed = ["d"];
        foreach (var kind in new[] { "not supported here", "not listed in this version", "changed outside", "changed outside, the only owned setting" })
        foreach (var more in new[] { false, true })
        foreach (var advanced in new[] { true, false })
        {
            var label = "A dropped choice beside a setting " + kind + (more ? ", one choice left" : ", no choice left") + (advanced ? ", advanced: " : ", simple: ");
            var folder = Path.Combine(root, "beside-" + Guid.NewGuid().ToString("N")); var file = Path.Combine(folder, "windows.json"); var outside = kind.StartsWith("changed", StringComparison.Ordinal);
            var fixture = new Fixture(folder, Without(catalog, kind == "not supported here" ? changed : none, kind == "not listed in this version" ? changed : none)) { Missing = false }; App.Operations = fixture;
            Set(fixture, catalog, folder, Own, kind.EndsWith("only owned setting", StringComparison.Ordinal) ? [new("d", "on")] : [new("a", "on"), new("d", "on")]);
            fixture.Choices.Save(catalog, Own, more ? [new("b", "on"), new("c", "on")] : [new("b", "on")], null);
            if (outside) Edit(file, data => Put(data, "d", Number("d", 0)));
            var windows = OperationFiles.HashFile(file);
            var model = await Open(advanced); model.Rows.Single(row => row.Id == "b").ToggleOn = false;
            check(model.SelectionText == "1 change picked" && model.AllSettings.SelectedCount == 1 && model.CanPickReview, label + "the bar counts it: " + model.SelectionText + ", " + model.AllSettings.SelectedCount);
            await model.ReviewCommand.ExecuteAsync(null);
            check(string.Join(" | ", model.Changes) == "b: On → Removed" && model.Status == "1 change ready to review" && model.ApplyLabel == (more ? "Save profile" : "Remove saved choices"),
                label + "the review lists only that choice: " + string.Join(" | ", model.Changes) + ", " + model.Status + ", " + model.ApplyLabel);
            await Apply(model);
            check(OperationFiles.HashFile(file) == windows, label + "Windows, ownership and backups stay the same: " + model.Status);
            check(Saved(fixture, Own) == (more ? "c=on" : ""), label + "only that choice is gone: " + Saved(fixture, Own));
            model = await Open(advanced);
            check(model.SelectionText == (more ? "1 change picked" : "No changes picked") && model.CanRestore, label + "it stays gone after reopening: " + model.SelectionText + ", " + model.CanRestore);
            await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(model);
            var values = new[] { "a", "d" }.Select(id => fixture.Windows.Read(Address(id)).Value?.Bytes[0].ToString() ?? "none").ToArray();
            check(values.SequenceEqual(["none", outside ? "0" : "none"]) && fixture.Windows.ReadState()!.Profiles.Length == 0, label + "Undo still puts the originals back: " + string.Join(", ", values) + ", " + model.Status);
        }
    }

    static async Task Elsewhere(string root, Action<bool, string> check)
    {
        var catalog = Listing(Plain("a"), Plain("b"), Plain("c"), Plain("d"), Plain("preset"));
        TweakSelection[] Choices(string text) => [.. text.Split(',', StringSplitOptions.RemoveEmptyEntries).Select(item => item.Split('=')).Select(item => new TweakSelection(item[0], item[1]))];
        void Turn(WindowsTweaksViewModel model, string id, string option) { var row = model.Rows.Single(row => row.Id == id); row.Selected = row.Choices.Single(choice => choice.Id == option); }
        void Switch(WindowsTweaksViewModel model, string id, bool on) => model.Rows.Single(row => row.Id == id).ToggleOn = on;
        foreach (var (name, saved, act, elsewhere, picks, lines, left) in new (string, string, Action<WindowsTweaksViewModel>, string, string, string, string)[]
        {
            ("a choice switched off and on again was changed there", "a=on,b=on,c=on", model => { Switch(model, "c", false); Switch(model, "c", true); Switch(model, "b", false); }, "a=on,b=on,c=off", "1 change", "b: On → Removed", "a=on,c=off"),
            ("a choice loaded from the profile list was changed there", "a=on,b=on,c=on", model => { model.SelectedProfile = model.Profiles.Single(); Switch(model, "b", false); }, "a=on,b=on,c=off", "1 change", "b: On → Removed", "a=on,c=off"),
            ("a new pick was saved there too", "b=on", model => { Switch(model, "b", false); Switch(model, "d", true); }, "b=on,d=on", "2 changes", "d: Not set → On | b: On → Removed", "d=on"),
            ("the dropped choice was changed there", "b=on", model => Switch(model, "b", false), "b=off", "1 change", "b: Off → Removed", ""),
            ("the dropped choice was dropped there too", "b=on,c=on", model => Switch(model, "b", false), "c=on", "1 change", "", "c=on"),
            ("a swapped choice was left alone there", "a=on", model => Turn(model, "a", "off"), "a=on,c=on", "1 change", "a: On → Off", "a=off,c=on"),
            ("a swapped choice was swapped there too", "a=on", model => Turn(model, "a", "off"), "a=off", "1 change", "", "a=off"),
            ("a swapped choice was dropped there", "a=on", model => Turn(model, "a", "off"), "", "1 change", "", "a=off")
        })
        {
            var label = "After a save in another window, " + name + ": "; var folder = Path.Combine(root, "elsewhere-" + Guid.NewGuid().ToString("N"));
            var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture; Edit(Path.Combine(folder, "windows.json"), data => { Put(data, "a", Number("a", 0)); if (left == "a=off,c=on") Put(data, "c", Number("c", 1)); });
            fixture.Choices.Save(catalog, Own, Choices(saved), null); var model = await Open(true); act(model);
            check(model.SelectionText == picks + " picked", label + "the bar counts the edits: " + model.SelectionText);
            using (DataGeneration.BeginChange()) fixture.Choices.Save(catalog, Own, Choices(elsewhere), fixture.Choices.Read().Revision);
            await model.ReviewCommand.ExecuteAsync(null); var shown = string.Join(" | ", model.Changes);
            check(shown == lines && (lines.Length == 0 || model.Status == picks + " ready to review"), label + "the review lists what changes now: " + shown + ", " + model.Status);
            await Apply(model); var on = string.Join(",", new[] { "a", "b", "c", "d" }.Where(id => fixture.Windows.Read(Address(id)).Value?.Bytes[0] == 1));
            check(Saved(fixture, Own) == left && on == (left.StartsWith("d", StringComparison.Ordinal) ? "d" : left == "a=off,c=on" ? "c" : ""), label + "only the edits are applied: " + Saved(fixture, Own) + "; " + on + ", " + model.Status + ", " + model.Detail);
        }
    }

    static async Task Refused(string root, Action<bool, string> check)
    {
        const string note = "pair stays as it is in Windows, because turning it back could change another setting. Undo can still turn it back.";
        var catalog = Listing(Plain("a"), Plain("b"), Plain("c"), Plain("pair", "left", "right"), Plain("preset"));
        foreach (var kind in new[] { "another setting changed outside", "both changed outside", "nothing else changed", "the profile grew before the review" })
        foreach (var more in new[] { false, true })
        foreach (var advanced in new[] { true, false })
        {
            var label = "A dropped choice that is partly set, " + kind + (more ? ", one choice left" : ", no choice left") + (advanced ? ", advanced: " : ", simple: ");
            var folder = Path.Combine(root, "refused-" + Guid.NewGuid().ToString("N")); var file = Path.Combine(folder, "windows.json"); var grows = kind.StartsWith("the profile", StringComparison.Ordinal);
            var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture; Edit(file, data => Put(data, "c", Number("c", 1)));
            Set(fixture, catalog, folder, Own, grows ? [new("pair", "on")] : [new("a", "on"), new("pair", "on")]);
            fixture.Choices.Save(catalog, Own, more ? [new("b", "on"), new("pair", "on")] : [new("pair", "on")], null);
            Edit(file, data => { Put(data, "left", Number("left", 0)); if (kind.StartsWith("both", StringComparison.Ordinal)) Put(data, "right", Number("right", 0)); if (kind.EndsWith("outside", StringComparison.Ordinal)) Put(data, "a", Number("a", 0)); });
            var model = await Open(advanced); model.Rows.Single(row => row.Id == "pair").ToggleOn = false;
            if (grows) fixture.BeforePreview = () => { fixture.BeforePreview = null; Set(fixture, catalog, folder, Own, [new("c", "on"), new("pair", "on")]); return Task.CompletedTask; };
            await model.ReviewCommand.ExecuteAsync(null); var windows = OperationFiles.HashFile(file);
            if (kind.StartsWith("nothing", StringComparison.Ordinal))
            {
                check(model.Changes.Any(change => !change.SavedOnly) && !model.Detail.Contains("stays as it is", StringComparison.Ordinal), label + "it is turned back without a note: " + string.Join(" | ", model.Changes) + ", " + model.Detail);
                continue;
            }
            var detail = string.Join("\n", new[] { more ? "" : "Only this profile's saved choices will be removed.", kind.StartsWith("both", StringComparison.Ordinal) ? "" : note }.Where(line => line.Length > 0));
            check(string.Join(" | ", model.Changes) == "pair: On → Removed" && model.ApplyLabel == (more ? "Save profile" : "Remove saved choices"), label + "the review only removes the saved choice: " + string.Join(" | ", model.Changes) + ", " + model.ApplyLabel);
            check(model.Detail == detail, label + "the review says what stays: " + model.Detail);
            await Apply(model); var owned = string.Join(",", fixture.Windows.ReadState()!.Profiles.Where(profile => profile.Id == Own).SelectMany(profile => profile.Selections).Select(item => item.SettingId));
            check(OperationFiles.HashFile(file) == windows && Saved(fixture, Own) == (more ? "b=on" : "") && owned == (grows ? "c,pair" : "a,pair"), label + "Windows, ownership and backups stay the same: " + owned + ", " + Saved(fixture, Own) + ", " + model.Status);
            await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(model);
            var right = fixture.Windows.Read(Address("right")).Value?.Bytes[0].ToString() ?? "none";
            check(right == (kind.StartsWith("both", StringComparison.Ordinal) ? "0" : "none") && fixture.Windows.ReadState()!.Profiles.Length == 0, label + "Undo still turns it back: " + right + ", " + model.Status);
        }
    }

    static async Task AtOnce(string root, Action<bool, string> check)
    {
        var catalog = Listing(Plain("a"), Plain("b"), Plain("c"), Plain("d"), Plain("pair", "left", "right"), Plain("preset"));
        foreach (var kind in new[] { "turned back in Windows", "that stays in Windows", "only saved", "and everything else by Undo" })
        foreach (var elsewhere in new[] { false, true })
        foreach (var advanced in new[] { true, false })
        {
            var label = "Right after dropping a choice " + kind + (elsewhere ? ", then a save in another window" : "") + (advanced ? ", advanced: " : ", simple: "); var undo = kind.EndsWith("Undo", StringComparison.Ordinal);
            var folder = Path.Combine(root, "at-once-" + Guid.NewGuid().ToString("N")); var file = Path.Combine(folder, "windows.json");
            var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture; Set(fixture, catalog, folder, Own, [new("a", "on"), new("pair", "on")]);
            fixture.Choices.Save(catalog, Own, [new("a", "on"), new("b", "on"), new("c", "on"), new("d", "on"), new("pair", "on")], null);
            Edit(file, data => { Put(data, "left", Number("left", 0)); if (kind.StartsWith("that stays", StringComparison.Ordinal)) Put(data, "a", Number("a", 0)); });
            var model = await Open(advanced); var noticed = Task.CompletedTask; Action settled = () => noticed = model.RevalidateAsync(); DataGeneration.Settled += settled;
            try
            {
                var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); Func<Task> wait = () => gate.Task;
                async Task Matches(string when)
                {
                    fixture.BeforeStatus = null; await Same(model, advanced, label + when, check); fixture.BeforeStatus = wait;
                }
                async Task Drop(string id)
                {
                    model.Rows.Single(row => row.Id == id).ToggleOn = false; var windows = OperationFiles.HashFile(file);
                    await model.ReviewCommand.ExecuteAsync(null); var lines = string.Join(" | ", model.Changes); await Apply(model);
                    check(lines == id + ": On → Removed" && OperationFiles.HashFile(file) == windows && !Saved(fixture, Own).Contains(id + "=", StringComparison.Ordinal), label + "dropping " + id + " changes nothing else: " + lines + ", " + Saved(fixture, Own));
                }
                Edit(file, data => Put(data, "b", Number("b", 1))); fixture.BeforeStatus = wait; var reads = fixture.StatusReads;
                if (undo) { await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(model); }
                else if (kind.StartsWith("turned", StringComparison.Ordinal)) { model.Rows.Single(row => row.Id == "pair").ToggleOn = false; await model.ReviewCommand.ExecuteAsync(null); await Apply(model); }
                else await Drop(kind == "only saved" ? "b" : "pair");
                check(fixture.StatusReads == reads && model.CanEdit, label + "the page is ready before the full read: " + model.Status);
                await Matches("before the full read");
                if (undo) check(model.Rows.All(row => row.Saved.Id.Length == 0 && row.Selected.Id.Length == 0) && !model.CanRestore, label + "nothing is left marked");
                else
                {
                    Edit(file, data => Put(data, "c", Number("c", 1))); await Drop("c"); await Matches("after a second Apply");
                    model.Rows.Single(row => row.Id == "d").ToggleOn = false;
                }
                var left = Saved(fixture, Own);
                if (elsewhere)
                    using (DataGeneration.BeginChange()) fixture.Choices.Save(catalog, Own, [new("a", "off"), new("d", "on")], fixture.Choices.Read().Revision);
                gate.SetResult(); await model.WaitForLoadAsync(); await noticed;
                if (undo) { await Matches("after the full read"); continue; }
                check(model.SelectionText == "1 change picked" && model.AllSettings.SelectedCount == 1 && model.StaleNotice.Length > 0 == elsewhere, label + "the choice dropped during the full read is kept: " + model.SelectionText + ", " + model.StaleNotice);
                await Drop("d"); await Matches("after the last Apply");
                check(Saved(fixture, Own) == (elsewhere ? "a=off" : left.Replace(",d=on", "")), label + "the other choices stay: " + Saved(fixture, Own));
            }
            finally { DataGeneration.Settled -= settled; }
        }
    }

    static async Task Mixed(string root, Action<bool, string> check)
    {
        TweakAssignment Bit(uint mask, uint number) => new(Address("bits"), null, Bits: new(mask, number * mask, 0));
        TweakAssignment Field(string name, uint number) => new(Address("fields"), null, Token: new(name, number.ToString()));
        var catalog = Listing(Plain("one"), Plain("two"), Plain("preset"), Plain("pair", "left", "right"), Plain("same-1", "same"), Plain("same-2", "same"),
            Setting("bit-1", number => [Bit(1, number)]), Setting("bit-2", number => [Bit(2, number)]), Setting("field-1", number => [Field("A", number)]), Setting("field-2", number => [Field("B", number)]),
            Setting("service", _ => [], number => [new(Service, ControlValues.From(number == 1))]));
        var random = new Random(300); string[] names = ["one", "two", "preset", "left", "right", "same", "bits", "fields"];
        int cases = 0, released = 0, left = 0, presets = 0, unsupported = 0, unlisted = 0, sharing = 0, moved = 0, noted = 0;
        bool Chance(int percent) => random.Next(100) < percent;
        RegistryValueData? Any(string name) => name == "fields" ? new(name, 1, System.Text.Encoding.Unicode.GetBytes("A=" + random.Next(2) + ";B=" + random.Next(2) + ";C=" + random.Next(3) + ";\0"))
            : Chance(30) ? null : Number(name, random.Next(name == "bits" ? 8 : 3));
        var controls = new TweakControlRead(Service, "service:wuauserv", "fixture-binding", ControlValues.From(true), "Fixture service");
        for (var turn = 0; turn < 200; turn++)
        {
            var folder = Path.Combine(root, "mixed-" + turn); var file = Path.Combine(folder, "windows.json");
            HashSet<string> Some(int percent) => [.. catalog.Settings.Select(item => item.Id).Where(_ => Chance(percent))];
            var calm = Chance(60); var (lacking, gone) = calm ? ([], []) : (Some(12), Some(12)); var drift = calm ? 15 : 45; var listed = Without(catalog, lacking, gone);
            var fixture = new Fixture(folder, listed) { Missing = false }; App.Operations = fixture;
            Edit(file, data => { foreach (var name in names) Put(data, name, Any(name)); data.Controls[Service.Key] = controls with { Value = ControlValues.From(Chance(50)) }; });
            var choice = catalog.Settings.ToDictionary(item => item.Id, _ => Chance(70) ? "on" : "off"); choice["same-2"] = choice["same-1"];
            foreach (var (profile, percent) in new[] { (Own, 60), (Other, Chance(50) ? 30 : 0) })
                if (Some(percent) is { Count: > 0 } picks) Set(fixture, catalog, folder, profile, [.. picks.Select(id => new TweakSelection(id, choice[id]))]);
            TweakSelection[] stored = [.. Some(60).Where(id => !gone.Contains(id)).Select(id => new TweakSelection(id, Chance(75) ? choice[id] : Chance(50) ? "on" : "off"))];
            if (stored.Length > 0) fixture.Choices.Save(catalog, Own, stored, null);
            fixture.Choices.Save(catalog, Other, [new("one", "on")], fixture.Choices.Read().Revision);
            Edit(file, data => { foreach (var name in names) if (Chance(drift)) Put(data, name, Any(name)); if (Chance(drift)) data.Controls[Service.Key] = controls with { Value = ControlValues.From(Chance(50)) }; });

            var advanced = Chance(50); var model = await Open(true); model.ShowAdvanced = advanced; var preset = Chance(35) && model.HasFpsPreset;
            if (preset) model.SelectFpsPresetCommand.Execute(null);
            model.ShowAdvanced = true; var rows = model.Rows.ToArray(); model.ShowAdvanced = advanced;
            foreach (var row in rows.Where(row => row.Saved.Id.Length > 0 && Chance(60)))
            {
                for (var flip = 0; flip < 2 && row.Selected.Id.Length > 0; flip++) row.ToggleOn = !row.ToggleOn;
                if (row.Selected.Id.Length > 0) row.Selected = row.Saved;
            }
            string[] dropped = [.. rows.Where(row => row.Saved.Id.Length > 0 && row.Selected.Id.Length == 0).Select(row => row.Id).Order(StringComparer.Ordinal)];
            if (dropped.Length == 0 || rows.Any(row => row.Selected.Id.Length > 0 && row.Selected != row.Saved)) continue;
            cases++; var label = "Mix " + turn + ", dropping " + string.Join("+", dropped) + (preset ? " after the preset" : "") + (advanced ? ", advanced: " : ", simple: ");
            string remaining = string.Join(",", rows.Where(row => row.Selected.Id.Length > 0).Select(row => row.Id + "=" + row.Selected.Id).Order(StringComparer.Ordinal)), theirs = Saved(fixture, Other);
            var count = dropped.Length + (dropped.Length == 1 ? " change" : " changes"); var before = OperationFiles.Read<TweakFixture>(file); var state = before.State;

            bool Dropped(string profile, string setting) => profile == Own && dropped.Contains(setting);
            var claims = (state?.Profiles ?? []).SelectMany(profile => profile.Claims.Select(claim => (Profile: profile.Id, claim.SettingId, claim.Target.Id)).Concat((profile.Controls ?? []).Select(claim => (Profile: profile.Id, claim.SettingId, claim.Target.Id)))).ToArray();
            var free = claims.Where(claim => Dropped(claim.Profile, claim.SettingId)).Select(claim => claim.Id).Except(claims.Where(claim => !Dropped(claim.Profile, claim.SettingId)).Select(claim => claim.Id)).ToHashSet();
            string Rest(TweakFixture data) => JsonSerializer.Serialize(new
            {
                Values = names.Where(name => !free.Contains(fixture.Windows.Read(Address(name)).Id)).Select(name => name + "=" + JsonSerializer.Serialize(data.Keys.Values.Single(key => key.NativeKey.EndsWith(Key, StringComparison.OrdinalIgnoreCase)).Values.GetValueOrDefault(name.ToUpperInvariant()))),
                Service = free.Contains(controls.Id) ? "" : data.Controls[Service.Key].Value.GetRawText(),
                Owned = (data.State?.Profiles ?? []).SelectMany(profile => profile.Claims.Where(claim => !Dropped(profile.Id, claim.SettingId)).Select(claim => profile.Id + JsonSerializer.Serialize(new { claim.SettingId, claim.OptionId, claim.Target.Id, claim.Desired, claim.Token, claim.Bits }))
                    .Concat((profile.Controls ?? []).Where(claim => !Dropped(profile.Id, claim.SettingId)).Select(claim => profile.Id + claim.SettingId + claim.OptionId + claim.Desired.GetRawText()))).Order(StringComparer.Ordinal),
                Held = (data.State?.Held ?? []).Where(item => !free.Contains(item.Original.Id)),
                Controls = (data.State?.Controls ?? []).Where(item => !free.Contains(item.Original.Id)),
            }, OperationFiles.Json);

            check(model.SelectionText == count + " picked" && model.AllSettings.SelectedCount == dropped.Length, label + "the bar counts them: " + model.SelectionText + ", " + model.AllSettings.SelectedCount);
            await model.ReviewCommand.ExecuteAsync(null);
            var shown = model.Changes.Select(change => change.SettingId).Order(StringComparer.Ordinal).ToArray(); var writes = model.Changes.Any(change => !change.SavedOnly);
            check(shown.SequenceEqual(dropped) && model.Status == count + " ready to review", label + "the review lists only them: " + string.Join(" | ", model.Changes) + ", " + model.Status);
            check(writes ? model.ApplyLabel is "Apply changes" or "Undo changes" : model.ApplyLabel == (remaining.Length == 0 ? "Remove saved choices" : "Save profile"), label + "the button fits: " + model.ApplyLabel);
            var stays = dropped.Where(id => model.Detail.Contains(id + " stays as it is", StringComparison.Ordinal)).ToArray(); noted += stays.Length;
            int Kept(string id) => state!.Profiles.Single(profile => profile.Id == Own) is var owner
                ? owner.Claims.Count(claim => claim.SettingId == id && TweakComposition.Matches(claim, fixture.Windows.Read(claim.Target.Address).Value)) + (owner.Controls ?? []).Count(claim => claim.SettingId == id && ControlComposition.Matches(claim, fixture.Windows.ReadControl(Service).Value)) : 0;
            var kept = stays.Select(Kept).ToArray();
            var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); Func<Task> wait = () => model.Busy ? Task.CompletedTask : gate.Task; fixture.BeforeStatus = wait;
            async Task Matches(string when)
            {
                fixture.BeforeStatus = null; await Same(model, advanced, label + when, check); fixture.BeforeStatus = wait;
            }
            await Apply(model); var status = model.Status; var after = OperationFiles.Read<TweakFixture>(file); await Matches("right after Apply");
            check(status is "Saved choices removed" or "Choices saved" or "Profile saved" or "Windows settings saved" or "Windows settings undone", label + "it is applied: " + status + ", " + model.Detail);
            check(Rest(after) == Rest(before), label + "every other setting keeps its value, ownership and backup");
            check(Saved(fixture, Own) == remaining && Saved(fixture, Other) == theirs, label + "the other choices stay: " + Saved(fixture, Own) + "; " + Saved(fixture, Other));

            string Undone()
            {
                foreach (var profile in new[] { Own, Other }) if (fixture.Windows.ReadState()?.Profiles.Any(item => item.Id == profile) == true) Set(fixture, catalog, folder, profile, []);
                var data = OperationFiles.Read<TweakFixture>(file);
                return string.Join(", ", names.Select(name => name + "=" + JsonSerializer.Serialize(fixture.Windows.Read(Address(name)).Value))) + ", " + data.Controls[Service.Key].Value.GetRawText() + ", " + (data.State?.Held.Length ?? 0) + (data.State?.Controls?.Length ?? 0);
            }
            if (model.CanRestore) { await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(model); await Matches("right after Undo"); }
            gate.SetResult(); await model.WaitForLoadAsync(); await Matches("after the full read");
            check(stays.Zip(kept).All(item => !writes && item.Second > Kept(item.First)), label + "a setting the review says stays is still set, and Undo turns it back: " + string.Join(", ", stays));
            var result = Undone(); OperationFiles.Write(file, before); var expected = Undone();
            check(result == expected, label + "Undo restores the same originals: " + result + ", not " + expected);

            if (free.Count > 0 && state!.Profiles.SelectMany(profile => profile.Selections).Count() != (after.State?.Profiles ?? []).SelectMany(profile => profile.Selections).Count()) released++;
            else if (claims.Any(claim => Dropped(claim.Profile, claim.SettingId))) left++;
            if (preset) presets++;
            var others = claims.Where(claim => claim.Profile == Own && !dropped.Contains(claim.SettingId)).Select(claim => claim.SettingId).ToHashSet();
            if (others.Overlaps(lacking.Except(gone))) unsupported++;
            if (others.Overlaps(gone)) unlisted++;
            if (claims.GroupBy(claim => claim.Id).Any(group => group.Select(claim => claim.Profile + claim.SettingId).Distinct().Count() > 1)) sharing++;
            if (rows.Any(row => others.Contains(row.Id) && !row.IsApplied && row.Available)) moved++;
        }
        var covered = "cases " + cases + ", released " + released + ", left owned " + left + ", preset " + presets + ", unsupported " + unsupported + ", unlisted " + unlisted + ", shared " + sharing + ", changed outside " + moved + ", said to stay " + noted;
        Console.WriteLine("Mixes covered: " + covered);
        check(cases >= 100 && new[] { released, left, presets, unsupported, unlisted, sharing, moved }.All(number => number >= 10) && noted > 0, "Every kind of setting is in the mixes: " + covered);
    }
}
