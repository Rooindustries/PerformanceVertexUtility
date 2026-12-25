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

    public static async Task Run(string root, Action<bool, string> check)
    {
        var kept = App.Operations;
        try { await Beside(root, check); await Mixed(root, check); }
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

    static async Task Mixed(string root, Action<bool, string> check)
    {
        TweakAssignment Bit(uint mask, uint number) => new(Address("bits"), null, Bits: new(mask, number * mask, 0));
        TweakAssignment Field(string name, uint number) => new(Address("fields"), null, Token: new(name, number.ToString()));
        var catalog = Listing(Plain("one"), Plain("two"), Plain("preset"), Plain("pair", "left", "right"), Plain("same-1", "same"), Plain("same-2", "same"),
            Setting("bit-1", number => [Bit(1, number)]), Setting("bit-2", number => [Bit(2, number)]), Setting("field-1", number => [Field("A", number)]), Setting("field-2", number => [Field("B", number)]),
            Setting("service", _ => [], number => [new(Service, ControlValues.From(number == 1))]));
        var random = new Random(300); string[] names = ["one", "two", "preset", "left", "right", "same", "bits", "fields"];
        int cases = 0, released = 0, left = 0, presets = 0, unsupported = 0, unlisted = 0, sharing = 0, moved = 0;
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
            await Apply(model); var status = model.Status; var after = OperationFiles.Read<TweakFixture>(file);
            check(status is "Saved choices removed" or "Choices saved" or "Profile saved" or "Windows settings saved" or "Windows settings undone", label + "it is applied: " + status + ", " + model.Detail);
            check(Rest(after) == Rest(before), label + "every other setting keeps its value, ownership and backup");
            check(Saved(fixture, Own) == remaining && Saved(fixture, Other) == theirs, label + "the other choices stay: " + Saved(fixture, Own) + "; " + Saved(fixture, Other));

            string Undone()
            {
                foreach (var profile in new[] { Own, Other }) if (fixture.Windows.ReadState()?.Profiles.Any(item => item.Id == profile) == true) Set(fixture, catalog, folder, profile, []);
                var data = OperationFiles.Read<TweakFixture>(file);
                return string.Join(", ", names.Select(name => name + "=" + JsonSerializer.Serialize(fixture.Windows.Read(Address(name)).Value))) + ", " + data.Controls[Service.Key].Value.GetRawText() + ", " + (data.State?.Held.Length ?? 0) + (data.State?.Controls?.Length ?? 0);
            }
            if (model.CanRestore) { await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(model); }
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
        var covered = "cases " + cases + ", released " + released + ", left owned " + left + ", preset " + presets + ", unsupported " + unsupported + ", unlisted " + unlisted + ", shared " + sharing + ", changed outside " + moved;
        Console.WriteLine("Mixes covered: " + covered);
        check(cases >= 100 && new[] { released, left, presets, unsupported, unlisted, sharing, moved }.All(number => number >= 10), "Every kind of setting is in the mixes: " + covered);
    }
}
