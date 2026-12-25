using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class PickReviewChecks
{
    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var fixture = new Fixture(Path.Combine(root, "pick-review"), catalog) { Missing = false }.WithProtectionControls(); App.Operations = fixture;
        var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
        WindowsTweakRow Row(string id) => model.Rows.Single(row => row.Id == id);
        async Task<string> Warning(params (string Id, string Option)[] picks)
        {
            model.ClearSelectionCommand.Execute(null);
            foreach (var (id, option) in picks) { var row = Row(id); row.Selected = row.Choices.Single(choice => choice.Id.Length > 0 && row.Definition.Options.Single(item => item.Id == choice.Id).Name == option); }
            await model.ReviewCommand.ExecuteAsync(null); var warning = model.HasReview ? model.SecurityWarning : "no review: " + model.Status + " " + model.Detail;
            model.CloseReviewCommand.Execute(null); return warning;
        }
        const string less = ". Windows is less protected. Undo puts it all back";
        const string hypervisor = "windows.f621c6877f2af1d1", guard = "windows.6eec44b714e4d017", smartScreen = "windows.2bed5dfc";
        string Full(string start) => catalog.Settings.Single(setting => setting.Id.StartsWith(start, StringComparison.Ordinal)).Id;
        foreach (var (id, option, expected) in new[]
        {
            (Full(smartScreen), "Off", "Turns off SmartScreen for apps and files" + less),
            (Full("windows.53f9e4a9"), "Off (0)", "Turns off User Account Control" + less),
            (Full("windows.209394b3"), "Off (0)", "Turns off the Vulnerable Driver Blocklist" + less),
            (guard, "Disabled", "Turns off Control Flow Guard" + less),
            (Full("windows.72fcf05d"), "On (1)", "Turns off access to Windows Update" + less),
            (Full("windows.b3078176"), "2033-01-01T00:00:00Z", "Turns off Windows updates until 2033" + less),
            (Full("windows.ca210708"), "Off (0)", "Turns off the block on remote connections to this PC" + less),
            (Full("windows.75800f"), "On (1)", "Turns off automatic maintenance, which includes malware scans" + less),
            (Full("windows.65a494ab"), "Stopped", "Turns off the Windows Update service" + less),
            (Full("windows.baef2bd5"), "Block listed addresses", "Turns off connections to the listed Windows Update addresses" + less),
            (hypervisor, "Off", "Turns off the Windows hypervisor. Windows is less protected, and Hyper-V, WSL 2, Windows Sandbox and Docker stop working. Undo puts it all back"),
        })
        {
            var warning = await Warning((id, option));
            check(warning == expected + (Row(id).NeedsRestart ? " after a restart." : "."), "One pick that lowers security says what it turns off in its review: " + warning);
        }
        var both = await Warning((Full(smartScreen), "Off"), (Full("windows.53f9e4a9"), "Off (0)"));
        check(both.StartsWith("Turns off SmartScreen for apps and files and User Account Control" + less, StringComparison.Ordinal), "Several picks that lower security share one warning: " + both);
        check(await Warning(("explorer.file-extensions", Row("explorer.file-extensions").Definition.Options[0].Name)) == "", "A pick that keeps every protection shows no warning");
        foreach (var (id, option) in new[] { ("windows.dadbb9f2", "Off (0)"), ("windows.adc94ec3", "Off (0)"), ("windows.28146ee0", "Disabled") })
        {
            var warning = await Warning((Full(id), option));
            check(warning == "", "Turning off a protection that was never on shows no warning: " + Row(Full(id)).Name + " " + warning);
        }
        var named = catalog.Settings.Where(setting => WindowsTweakPresentation.Protections([setting.Id]).Length > 0).ToArray();
        check(named.Length == 68 && named.All(setting => setting.Options.Count(option => WindowsTweakPresentation.Weakens(setting.Id, option.Id)) == (setting.Id is "windows.adc94ec3386b09e3" or "windows.dadbb9f2b31a9392" ? 2 : 1)), "Every setting named in the warning still has the choice that lowers security: " + named.Length);

        model.ClearSelectionCommand.Execute(null); var profile = model.ProfileId;
        check(model.CanShowFpsPreset, "The preset's changes can be reviewed after a clean load");
        model.ProfileId = " "; await model.ShowFpsPresetCommand.ExecuteAsync(null);
        check(!model.CanShowFpsPreset && !model.HasReview && model.SelectionText == "No changes picked", "Without a profile name the preset's changes cannot be opened or picked");
        model.ProfileId = profile; fixture.FailRead = true; await model.RefreshCommand.ExecuteAsync(null); await model.ShowFpsPresetCommand.ExecuteAsync(null);
        check(!model.CanShowFpsPreset && !model.HasReview && model.Rows.All(row => row.Selected.Id.Length == 0), "After a failed load the preset's changes cannot be opened or picked");
        fixture.FailRead = false; await model.RefreshCommand.ExecuteAsync(null);
        check(model.CanShowFpsPreset, "The preset's changes can be reviewed again after the next clean load");
        var byHand = Row("explorer.file-extensions"); byHand.Selected = byHand.Choices[^1]; var picked = byHand.Selected;
        model.ProfileId = "file-permissions-0123456789abcdef"; await model.ShowFpsPresetCommand.ExecuteAsync(null);
        check(model.HasReview && model.ProfileId == "my-settings" && fixture.LastPreviewSelections!.Length > 1, "The preset is saved under my-settings after a file ownership review: " + model.ProfileId);
        model.CloseReviewCommand.Execute(null);
        check(!model.HasReview && byHand.Selected == picked, "A setting picked by hand before the preset stays picked after Back: " + byHand.Name);
        model.ClearSelectionCommand.Execute(null); model.ProfileId = profile;

        model.SelectedSection = model.Sections.Single(section => section.Id == "devices"); model.Source = model.Rows[0].Definition.Sources[0].Product;
        model.ShowAdvanced = false;
        check(model.Source == "All sources" && model.Category == "All groups" && model.ShownSections.All(section => section.Id != "devices") && model.SelectedSection == model.ShownSections[0] && model.ShownSections[^1] == model.AllSettings && model.Rows.Count > 0,
            "Turning advanced off clears its filters and leaves a category that has nothing to show");
        foreach (var section in model.ShownSections.ToArray())
        {
            model.SelectedSection = section; var titles = model.Rows.Where(row => !row.IsNetwork).Select(row => row.Title).ToArray();
            if (model.Rows.Count == 0 || !titles.SequenceEqual(titles.Order(StringComparer.OrdinalIgnoreCase))) check(false, section.Name + " is empty or out of order: " + string.Join(", ", titles.Take(8)));
        }
        check(true, "Every category in the simple view has settings, in the order of the titles shown");
        model.ShowAdvanced = true;
        check(model.ShownSections.SequenceEqual(model.Sections), "Show advanced brings every category back in its place");

        model.SelectedSection = model.AllSettings;
        foreach (var id in new[] { "windows.8e26b01782e8e151", "windows.4712976559ce2855" })
        {
            var row = Row(id); var on = row.Definition.Options.Single(option => option.Name == "On (1)").Id;
            check(row.Action.Name == "Off (0)" && !row.ToggleOn && row.Title.StartsWith("Turn off ", StringComparison.Ordinal), row.Name + " offers to turn off what Windows does by default: " + row.Title);
            row.Observe(new(row.Id, row.Name, true, [on], [], null, row.Definition.Options.Select(option => option.Id).ToArray()));
            check(!row.ToggleOn && row.Action.Name == "Off (0)", row.Name + " stays off when Windows' default is written out");
        }

        await Outside(root, catalog, check);
        await Ownership(root, check);
        await UndoTarget(root, check);
        await NothingToReview(root, check);
        foreach (var advanced in new[] { true, false }) await DroppedPicks(root, advanced, check);
        await LastChoice(root, check);
        await DroppedChoiceChecks.Run(root, check);
        await SavedPicks(root, check);
        foreach (var clearedFirst in new[] { true, false }) await ClearedName(root, clearedFirst, check);
        await Interrupted(root, catalog, check);

        var drifted = catalog.Settings.First(setting => !setting.Advanced && setting.Options.Length == 2 && setting.Options.Any(option => ActionChecks.WindowsDefault(option.Name)));
        var drift = new WindowsTweakRow(drifted, catalog.Settings.ToDictionary(setting => setting.Id), _ => { }); drift.ShowDetails = false;
        var title = drift.Title; var applied = drift.Action; var reset = drift.ActionChoices.Single(choice => choice != applied);
        drift.Observe(new(drifted.Id, drifted.Name, true, [applied.Id], [], null, drifted.Options.Select(option => option.Id).ToArray()));
        drift.Load(reset);
        check(drift.Title == title && !drift.ToggleOn && drift.StateLabel == "Will turn off", "A setting changed outside the app after it was turned off keeps its title and shows that it will turn off: " + drift.Title + " " + drift.StateLabel);
        drift.ToggleOn = true;
        check(drift.ToggleOn && !drift.HasPendingChange && drift.Title == title, "Turning that setting back on keeps what Windows has");
    }
    private static TweakCatalog OwnershipCatalog()
    {
        TweakDefinition Setting(string id) => new(id, id, "Apps", "Fixture", 10240, 26200, ["*"], "none",
            [new("on", "On", [new(new("CurrentUser", "Registry64", @"Software\RooIndustriesUiModelFixture", "value", id), 1)]), new("off", "Off", [new(new("CurrentUser", "Registry64", @"Software\RooIndustriesUiModelFixture", "value", id), 0)])], [new("Fixture", "fixture", "isolated UI validation")]);
        return new(1, "ownership", [Setting("setting"), Setting("waiting"), Setting("picked")], [new(WindowsTweaksViewModel.FpsPresetId, "Fixture preset", [new("picked", "on")])]);
    }
    private static async Task NothingToReview(string root, Action<bool, string> check)
    {
        var kept = App.Operations; App.Operations = new Fixture(Path.Combine(root, "nothing-to-review"), OwnershipCatalog()) { Missing = false };
        WindowsTweaksViewModel model = null!;
        async Task Open() { model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null); }
        async Task Apply() { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
        void Pick() { var row = model.Rows.Single(item => item.Id == "setting"); row.Selected = row.Choices.Single(choice => choice.Id == "on"); }
        void Shows(string text, string step, string? status = null)
        {
            var on = text != "No changes picked";
            check(model.Status == (status ?? text) && model.SelectionText == text && model.CanPickReview == on && model.CanClear == on,
                "Review changes and Clear are " + (on ? "on" : "off") + " after " + step + ": " + model.Status + ", " + model.SelectionText + ", " + model.CanPickReview + ", " + model.CanClear);
        }
        try
        {
            await Open(); Shows("No changes picked", "a first load");
            Pick(); Shows("1 change picked", "a pick");
            await model.ReviewCommand.ExecuteAsync(null); await Apply(); Shows("No changes picked", "an apply", "Windows settings saved");
            await Open(); Shows("No changes picked", "reopening the app");
            model.SelectedProfile = model.Profiles.Single(); Shows("No changes picked", "choosing a saved profile that matches Windows", "Profile loaded");
            model.ProfileName = "second"; Shows("Profile not saved", "naming a new profile", "Profile name changed");
            model.ShowAdvanced = false; Shows("No changes picked", "turning Show advanced off with a new name");
            model.ShowAdvanced = true; Shows("Profile not saved", "turning Show advanced back on");
            await model.ReviewCommand.ExecuteAsync(null);
            check(model.HasReview && model.ApplyLabel == "Save profile", "Settings that match Windows can still be saved under a new name: " + model.ApplyLabel);
            model.CloseReviewCommand.Execute(null); Shows("Profile not saved", "Back");
            model.ShowAdvanced = false; Shows("No changes picked", "turning Show advanced off after Back"); model.ShowAdvanced = true;
            model.ClearSelectionCommand.Execute(null); Shows("No changes picked", "Clear with a new name");
            check(model.ProfileId == "second" && model.Rows.All(row => row.Selected.Id.Length == 0), "Clear with a new name keeps the name and starts it empty: " + model.ProfileId);
            model.SelectedProfile = model.Profiles.Single(); Shows("No changes picked", "going back to the saved profile", "Profile loaded");
            model.SelectFpsPresetCommand.Execute(null); Shows("1 change picked", "adding a preset");
            model.ClearSelectionCommand.Execute(null); Shows("No changes picked", "Clear");
            await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply(); Shows("No changes picked", "Undo", "Windows settings undone");
        }
        finally { App.Operations = kept; }
    }
    private static async Task DroppedPicks(string root, bool advanced, Action<bool, string> check)
    {
        var kept = App.Operations; var catalog = OwnershipCatalog();
        catalog = catalog with { Settings = [.. catalog.Settings.Select(setting => setting.Id == "waiting" ? setting with { Refresh = "sign-out" } : setting)] };
        try
        {
            foreach (var (kind, lines, apply) in new[]
            {
                ("beside an applied one", "waiting: On → Removed", "Save profile"),
                ("beside a new pick", "picked: Not set → On | waiting: On → Removed", "Apply changes"),
                ("beside a new pick saved for later", "waiting: On → Removed", "Save choices"),
                ("when Windows can't be reviewed", "waiting: On → Removed", "Save profile"),
                ("on its own", "waiting: On → Removed", "Remove saved choices"),
                ("applied, then changed outside", "setting: On → Not set", "Undo changes"),
                ("applied, then put back outside", "setting: On → Removed", "Remove saved choices"),
                ("applied, then no longer available", "setting: On → Removed", "Remove saved choices")
            })
            {
                var id = kind.StartsWith("applied", StringComparison.Ordinal) ? "setting" : "waiting"; var label = "A saved pick " + kind + " in " + (advanced ? "advanced" : "simple") + " mode: ";
                var fixture = new Fixture(Path.Combine(root, "dropped-" + advanced + "-" + kind.Replace(" ", "").Replace("'", "")), catalog) { Missing = false }; App.Operations = fixture;
                WindowsTweaksViewModel model = null!; WindowsTweakRow Row() => model.Rows.Single(row => row.Id == id);
                async Task Open() { model = Fixture.OpenPage(); model.ShowAdvanced = advanced; await model.RefreshCommand.ExecuteAsync(null); }
                async Task Apply() { await model.ReviewCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
                void Shows(bool picked, bool clear, string step) => check(model.Status == (picked ? "1 change picked" : "No changes picked") && model.CanPickReview == picked && model.CanClear == clear,
                    label + step + ": " + model.Status + ", " + model.CanPickReview + ", " + model.CanClear);
                if (id == "waiting") fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id == id || status.Id == "picked" && kind.EndsWith("later", StringComparison.Ordinal) ? status with { Supported = false, Error = "The fixture app is not installed", ConfiguredChoices = [], AvailableChoices = [] } : status)] };
                await Open(); model.ShowAdvanced = true;
                foreach (var row in model.Rows.Where(row => row.Id == id || row.Id == "setting" && kind is "beside an applied one" or "when Windows can't be reviewed")) row.Selected = row.Choices.Single(choice => choice.Id == "on");
                await Apply();
                if (id == "setting") fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id != id ? status
                    : kind.EndsWith("outside", StringComparison.Ordinal) ? status with { ConfiguredChoices = [] } : status with { Supported = false, Error = "The fixture app is not installed", ConfiguredChoices = [], AvailableChoices = [] })] };
                if (kind.EndsWith("put back outside", StringComparison.Ordinal))
                {
                    var path = Path.Combine(root, "dropped-" + advanced + "-" + kind.Replace(" ", ""), "windows.json"); var data = OperationFiles.Read<TweakFixture>(path);
                    foreach (var key in data.Keys.Values) key.Values.Remove("SETTING");
                    OperationFiles.Write(path, data);
                }
                await Open(); Shows(true, false, "reopened");
                Row().ToggleOn = false; Shows(true, true, "switched off");
                model.ClearSelectionCommand.Execute(null); Shows(true, false, "Clear"); check(Row().Selected.Id == "on" && Row().ToggleOn, label + "Clear brings it back");
                Row().ToggleOn = false; Row().ToggleOn = true; Shows(true, false, "switched off and on");
                Row().ToggleOn = false;
                if (kind.StartsWith("beside a new pick", StringComparison.Ordinal)) { model.ShowAdvanced = true; var picked = model.Rows.Single(row => row.Id == "picked"); picked.Selected = picked.Choices.Single(choice => choice.Id == "on"); model.ShowAdvanced = advanced; }
                if (kind == "when Windows can't be reviewed") fixture.BeforePreview = () => throw new IOException("Controlled preview failure");
                await model.ReviewCommand.ExecuteAsync(null);
                var count = lines.Split(" | ").Length; var status = count + (count == 1 ? " change" : " changes") + " ready to review";
                var shown = string.Join(" | ", model.Changes.Select(change => change.ToString()));
                check(shown == lines && model.HasValueChanges && model.Status == status && !model.Detail.Contains("will be removed:", StringComparison.Ordinal), label + "the review lists what goes: " + shown + ", " + model.Status + ", " + model.Detail);
                check(model.ApplyLabel == apply, label + "the button says what it does: " + model.ApplyLabel);
                await Apply(); check(!model.Detail.Contains("Sign out", StringComparison.Ordinal), label + "removing it asks for no sign-out: " + model.Detail);
                await Open(); Shows(kind.EndsWith("later", StringComparison.Ordinal), false, "saved and reopened");
                check(model.Rows.All(row => row.Id != id || row.Selected.Id.Length == 0) && fixture.Choices.Read().Profiles.All(profile => profile.Selections.All(item => item.SettingId != id)), label + "it stays gone");
            }
        }
        finally { App.Operations = kept; }
    }
    private static async Task LastChoice(string root, Action<bool, string> check)
    {
        const string own = "my-settings", other = "other", dropped = "waiting", applied = "picked", never = "never applied", outside = "changed outside", gone = "no longer available";
        var kept = App.Operations; var catalog = OwnershipCatalog();
        Fixture fixture = null!; WindowsTweaksViewModel model = null!; string folder = "", label = "";
        string File(string name) => Path.Combine(folder, name);
        bool On(string id) => fixture.Windows.Read(catalog.Settings.Single(item => item.Id == id).Options[0].Changes[0].Address).Value is { } value && value.Bytes[0] == 1;
        string Owned(string id) => string.Join(",", (fixture.Windows.ReadState()?.Profiles.SingleOrDefault(profile => profile.Id == id)?.Selections ?? []).Select(item => item.SettingId).Order());
        string Saved() => string.Join(";", fixture.Choices.Read().Profiles.Select(profile => profile.Id + ":" + string.Join(",", profile.Selections.Select(item => item.SettingId))));
        void Set(string profile, params string[] ids)
        {
            if (ids.Length == 0) return;
            var engine = fixture.EngineFor(catalog); var plan = engine.Preview(profile, [.. ids.Select(id => new TweakSelection(id, "on"))]);
            var path = File(plan.OperationId + ".json"); OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path));
        }
        async Task Open(bool advanced) { model = Fixture.OpenPage(); model.ShowAdvanced = advanced; await model.RefreshCommand.ExecuteAsync(null); }
        async Task Apply() { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
        async Task Start(string name, string kind, bool owns, bool shared, bool advanced, TweakCatalog? listed = null)
        {
            folder = Path.Combine(root, "last-choice-" + name.Replace(" ", "")); label = "The last saved choice, " + name + ": ";
            fixture = new(folder, listed ?? catalog) { Missing = false }; App.Operations = fixture;
            Set(own, [.. owns ? [applied] : Array.Empty<string>(), .. listed is null ? Array.Empty<string>() : ["setting"], .. kind == never ? Array.Empty<string>() : [dropped]]);
            if (shared) Set(other, applied, dropped);
            fixture.Choices.Save(catalog, own, [new(dropped, "on")], null);
            fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id != dropped ? status : kind == outside ? status with { ConfiguredChoices = [] }
                : status with { Supported = false, Error = "The fixture app is not installed", ConfiguredChoices = [], AvailableChoices = [] })] };
            await Open(advanced); model.Rows.Single(row => row.Id == dropped).ToggleOn = false;
        }
        try
        {
            foreach (var kind in new[] { never, outside, gone })
            foreach (var owns in new[] { true, false })
            foreach (var shared in new[] { true, false })
            foreach (var advanced in new[] { true, false })
            {
                await Start(kind + (owns ? ", with another applied setting" : ", on its own") + (shared ? ", shared" : "") + (advanced ? ", advanced" : ", simple"), kind, owns, shared, advanced);
                var undone = kind == outside && !shared; string[] keeps = [.. owns ? [applied] : Array.Empty<string>(), .. kind == gone ? [dropped] : Array.Empty<string>()];
                var left = string.Join(",", keeps); var both = shared ? applied + "," + dropped : "";
                await model.ReviewCommand.ExecuteAsync(null);
                var button = !undone ? "Remove saved choices" : owns ? "Apply changes" : "Undo changes";
                check(string.Join(" | ", model.Changes) == dropped + (undone ? ": On → Not set" : ": On → Removed") && model.ApplyLabel == button,
                    label + "the review lists only that choice: " + string.Join(" | ", model.Changes) + ", " + model.ApplyLabel);
                await Apply(); var status = model.Status;
                check(status == (!undone ? "Saved choices removed" : owns ? "Windows settings saved" : "Windows settings undone"), label + "the page says what it did: " + status);
                check(On(applied) == (owns || shared) && On(dropped) == (shared || kind == gone), label + "Windows keeps every other setting: " + On(applied) + ", " + On(dropped));
                check(Owned(own) == left && Owned(other) == both, label + "each profile keeps the rest: " + Owned(own) + "; " + Owned(other));
                check(Saved() == (left.Length > 0 ? own + ":" : ""), label + "the choice is removed: " + Saved());
                await Open(advanced);
                check(model.SelectionText == "No changes picked" && !model.CanPickReview && model.CanRestore == left.Length > 0, label + "it stays removed after reopening: " + model.SelectionText + ", " + model.CanRestore);
                if (left.Length > 0)
                {
                    await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply();
                    check(model.Status == (shared ? "Saved choices removed" : "Windows settings undone") && Owned(own) == "" && Saved() == "" && On(applied) == shared && On(dropped) == shared,
                        label + "Undo puts the rest back: " + model.Status + ", " + Owned(own) + ", " + Saved() + ", " + On(applied) + ", " + On(dropped));
                }
                if (!shared) continue;
                check(Owned(other) == both, label + "the other profile is untouched: " + Owned(other));
                var last = await fixture.PreviewWindowsTweaksAsync(other, []); await fixture.ApplyWindowsTweaksAsync(last, false);
                check(!On(applied) && !On(dropped), label + "undoing the other profile restores the original values: " + On(applied) + ", " + On(dropped));
            }

            foreach (var owns in new[] { true, false })
            {
                var beside = owns ? " with another applied setting" : " on its own"; string savedHash = "", windowsHash = "";
                async Task Review() { await model.ReviewCommand.ExecuteAsync(null); savedHash = OperationFiles.HashFile(File("settings/choices.json")); windowsHash = OperationFiles.HashFile(File("windows.json")); }
                bool Same(string hash, string name) => OperationFiles.HashFile(File(name)) == hash;
                await Start("stale" + beside, outside, owns, false, true); await Review();
                fixture.Choices.Save(catalog, "theirs", [new(applied, "on")], fixture.Choices.Read().Revision); savedHash = OperationFiles.HashFile(File("settings/choices.json"));
                await Apply();
                check(Same(windowsHash, "windows.json") && Same(savedHash, "settings/choices.json") && model.Detail.Contains("another window", StringComparison.Ordinal), label + "a change in another window is refused before Windows changes: " + model.Status + ", " + model.Detail);
                await Start("refused" + beside, outside, owns, false, true); await Review(); fixture.RefuseAt = "helper"; await Apply();
                check(Same(windowsHash, "windows.json") && Same(savedHash, "settings/choices.json") && model.Rows.Single(row => row.Id == dropped).Selected.Id == "on", label + "a refused apply puts the choice back: " + model.Status + ", " + Saved());
                await Start("preview failed" + beside, outside, owns, false, true); fixture.BeforePreview = () => throw new IOException("Controlled preview failure"); await Review();
                check(model.ApplyLabel == "Remove saved choices" && model.Status == "Couldn't review Windows changes" && model.Detail.StartsWith("You can still remove the saved choices", StringComparison.Ordinal), label + "it can still be removed: " + model.ApplyLabel + ", " + model.Status + ", " + model.Detail);
                await Apply(); await Open(true);
                check(Same(windowsHash, "windows.json") && Saved() == own + ":" && model.SelectionText == "No changes picked", label + "removing it leaves Windows alone: " + Saved() + ", " + model.SelectionText);
            }

            await Start("beside a setting this version no longer lists", outside, true, false, true, catalog with { Settings = [.. catalog.Settings.Where(item => item.Id != applied)], Presets = [] });
            await model.ReviewCommand.ExecuteAsync(null); var shown = model.ApplyLabel; await Apply();
            check(shown == "Remove saved choices" && On(applied) && Owned(own) == applied + ",setting," + dropped && On("setting") && Saved() == own + ":", label + "nothing in Windows is undone: " + shown + ", " + On(applied) + ", " + Owned(own) + ", " + Saved());
            await Open(true); await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply();
            check(!On(applied) && !On(dropped) && !On("setting") && Owned(own) == "" && Saved() == "", label + "Undo still restores them: " + model.Status + ", " + Owned(own) + ", " + Saved());
        }
        finally { App.Operations = kept; }
    }
    private static async Task ClearedName(string root, bool clearedFirst, Action<bool, string> check)
    {
        var kept = App.Operations; var label = "A dropped choice with the name cleared " + (clearedFirst ? "first" : "after") + ": ";
        var fixture = new Fixture(Path.Combine(root, "cleared-name-" + clearedFirst), OwnershipCatalog()) { Missing = false }; App.Operations = fixture;
        fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id == "waiting" ? status with { Supported = false, Error = "The fixture app is not installed", ConfiguredChoices = [], AvailableChoices = [] } : status)] };
        try
        {
            var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
            WindowsTweakRow Row(string id) => model.Rows.Single(row => row.Id == id);
            void Turn(string id) => Row(id).Selected = Row(id).Choices.Single(choice => choice.Id == "on");
            async Task Apply() { await model.ReviewCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
            void Shows(string status, string step) => check(model.Status == status, label + step + ": " + model.Status + ", " + model.SelectionText);
            Turn("waiting"); await Apply();
            if (clearedFirst) model.ProfileName = "";
            Row("waiting").ToggleOn = false;
            if (!clearedFirst) { Shows("1 change picked", "the choice switched off"); model.ProfileName = ""; }
            Turn("picked"); Shows("1 change picked", "another setting switched on");
            model.ShowAdvanced = false; Shows("2 changes picked", "Show advanced off");
            model.ShowAdvanced = true; Shows("2 changes picked", "Show advanced on again");
            await model.ReviewCommand.ExecuteAsync(null);
            check(model.Changes.Count == 2, label + "the review lists both: " + string.Join(" | ", model.Changes));
            model.ShowAdvanced = false; Shows("2 changes ready to review", "Show advanced off during the review"); model.CloseReviewCommand.Execute(null);
            await Apply(); model.ShowAdvanced = true; Shows("Windows settings saved", "Show advanced on after an apply");
            model.ShowAdvanced = false; Shows("Windows settings saved", "Show advanced off after an apply");
            fixture.FailRead = true; await model.RefreshCommand.ExecuteAsync(null); var error = model.Status;
            model.ShowAdvanced = true; Shows(error, "Show advanced on after an error"); model.ShowAdvanced = false; Shows(error, "Show advanced off after an error");
            check(error.StartsWith("Couldn't load", StringComparison.Ordinal), label + "the failed load says so: " + error);
        }
        finally { App.Operations = kept; }
    }
    private static async Task SavedPicks(string root, Action<bool, string> check)
    {
        const string id = "setting"; var kept = App.Operations; var cases = 0; var plain = OwnershipCatalog();
        var value = plain.Settings.Single(setting => setting.Id == id).Options[0].Changes[0].Address; string[] all = ["on", "off", "default"], some = ["off", "default"];
        var names = new Dictionary<string, string> { [""] = "Removed", ["on"] = "On", ["off"] = "Off", ["default"] = "Use Windows default" };
        string Shown(string choice) => choice == "default" ? "Not set" : names[choice];
        try
        {
            foreach (var (windows, offered) in new[] { ("default", all), ("off", all), ("default", some), ("off", some), ("", []) })
            foreach (var saved in names.Keys)
            foreach (var chosen in names.Keys)
            {
                var folder = Path.Combine(root, "saved-picks-" + windows + offered.Length + "-" + saved + "-" + chosen); string file = Path.Combine(folder, "windows.json"), choices = Path.Combine(folder, "settings", "choices.json");
                var catalog = plain with
                {
                    Settings = [.. plain.Settings.Select(setting => setting.Id != id ? setting : setting with { Options = [.. setting.Options, new("default", "Remove this override", [new(value, null)])] })],
                    Presets = [new(WindowsTweaksViewModel.FpsPresetId, "Fixture preset", [chosen.Length == 0 ? new("picked", "on") : new(id, chosen)])]
                };
                var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture;
                fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id != id ? status
                    : offered.Length == 0 ? status with { Supported = false, Error = "The fixture app is not installed", ConfiguredChoices = [], AvailableChoices = [] } : status with { AvailableChoices = offered })] };
                WindowsTweaksViewModel model = null!; WindowsTweakRow? Row() => model.Rows.SingleOrDefault(row => row.Id == id);
                async Task Open(bool advanced) { model = Fixture.OpenPage(); model.ShowAdvanced = advanced; await model.RefreshCommand.ExecuteAsync(null); }
                async Task Apply() { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
                if (saved.Length > 0) { await Open(true); Row()!.Selected = Row()!.Choices.Single(choice => choice.Id == saved); await model.ReviewCommand.ExecuteAsync(null); await Apply(); }
                var data = OperationFiles.Read<TweakFixture>(file); var native = @"\REGISTRY\USER\" + data.Context.Owner.UserSid + @"\" + value.KeyPath; var parts = native.Split('\\');
                for (var count = 4; count <= parts.Length; count++) data.Keys.TryAdd(string.Join('\\', parts.Take(count)).ToUpperInvariant(), new(string.Join('\\', parts.Take(count)), "fixture", []));
                data.Keys[native.ToUpperInvariant()].Values.Remove("SETTING");
                if (windows == "off") data.Keys[native.ToUpperInvariant()].Values["SETTING"] = new(id, 4, new byte[4]);
                OperationFiles.Write(file, data);
                var (startWindows, startChoices) = (File.ReadAllBytes(file), File.Exists(choices) ? File.ReadAllBytes(choices) : null);
                foreach (var way in new[] { "switch", "list", "preset" })
                foreach (var mixed in new[] { false, true })
                foreach (var advanced in new[] { true, false })
                {
                    if (chosen.Length == 0 && way != "switch") continue;
                    File.WriteAllBytes(file, startWindows); if (startChoices is not null) File.WriteAllBytes(choices, startChoices); else if (File.Exists(choices)) File.Delete(choices);
                    await Open(advanced);
                    if (way == "preset") model.SelectFpsPresetCommand.Execute(null);
                    if (way == "list") { model.ShowAdvanced = true; Row()!.Action = Row()!.ActionChoices.Single(choice => choice.Id == chosen); if (Row()!.Selected.Id != chosen) Row()!.ToggleOn = true; model.ShowAdvanced = advanced; }
                    for (var turn = 0; way == "switch" && turn < 2 && Row() is { } row && row.Selected.Id != chosen; turn++) row.ToggleOn = !row.ToggleOn;
                    var reached = Row()?.Selected.Id ?? "";
                    var label = (saved.Length > 0 && chosen.Length > 0 && chosen != saved ? "A replaced" : "A") + " pick, saved " + (saved.Length == 0 ? "nothing" : saved) + ", Windows " + windows + " of " + offered.Length + ", now " + (chosen.Length == 0 ? "nothing" : chosen) + " by " + way + (mixed ? " beside a new pick" : "") + (advanced ? ", advanced: " : ", simple: ");
                    if (reached != chosen)
                    {
                        if (way == "list") check(chosen == windows && (saved.Length == 0 || saved == "default"), label + "the list picks it: " + reached);
                        continue;
                    }
                    cases++;
                    if (mixed) { var other = model.Rows.Single(row => row.Id == "picked"); other.Selected = other.Choices.Single(choice => choice.Id == "on"); }
                    var target = chosen.Length == 0 ? windows : offered.Contains(chosen) ? chosen : offered.Contains(saved) ? saved : windows;
                    var resaved = saved.Length > 0 && chosen != saved; var counted = resaved || chosen.Length > 0 && chosen != windows; var total = (counted ? 1 : 0) + (mixed ? 1 : 0);
                    var text = total switch { 0 => "No changes picked", 1 => "1 change picked", _ => total + " changes picked" };
                    check(model.SelectionText == text && model.AllSettings.SelectedCount == total && model.CanPickReview == total > 0 && model.CanClear == (resaved || mixed || saved.Length == 0 && counted),
                        label + "the count and both buttons: " + model.SelectionText + ", " + model.AllSettings.SelectedCount + ", " + model.CanPickReview + ", " + model.CanClear);
                    if (total == 0) continue;
                    string[] lines = [.. mixed ? ["picked: Not set → On"] : Array.Empty<string>(), .. target != windows ? [id + ": " + Shown(windows) + " → " + Shown(target)] : resaved ? [id + ": " + names[saved] + " → " + names[chosen]] : Array.Empty<string>()];
                    var button = mixed || target != windows ? "Apply changes" : chosen.Length == 0 ? "Remove saved choices" : offered.Contains(chosen) || offered.Contains(saved) ? "Save profile" : "Save choices";
                    var status = lines.Length switch { 0 => "Save the selected choices", 1 => "1 change ready to review", _ => lines.Length + " changes ready to review" };
                    await model.ReviewCommand.ExecuteAsync(null);
                    check(model.Changes.Select(change => change.ToString()).SequenceEqual(lines) && model.Status == status && model.ApplyLabel == button,
                        label + "the review: " + string.Join(" | ", model.Changes) + ", " + model.Status + ", " + model.ApplyLabel + ", " + model.Detail + ", not " + string.Join(" | ", lines) + ", " + button);
                    await Apply(); await Open(true);
                    var stored = fixture.Choices.Read().Profiles.SelectMany(profile => profile.Selections).Where(item => item.SettingId == id).Select(item => item.OptionId).ToArray();
                    var left = chosen.Length > 0 && chosen != target || chosen.Length > 0 && offered.Length == 0;
                    check(stored.SequenceEqual(chosen.Length == 0 ? [] : [chosen]) && Row()!.Selected.Id == chosen && model.SelectionText == (left ? "1 change picked" : "No changes picked"),
                        label + "saved and reopened: " + string.Join(",", stored) + ", " + Row()!.Selected.Id + ", " + model.SelectionText);
                }
            }
            check(cases == 622, "Every saved choice, new choice and way to pick it is covered: " + cases);
        }
        finally { App.Operations = kept; }
    }
    private static async Task UndoTarget(string root, Action<bool, string> check)
    {
        var kept = App.Operations; var catalog = OwnershipCatalog(); const string own = "my-settings", file = "setting", mine = "picked";
        Fixture fixture = null!; WindowsTweaksViewModel model = null!;
        async Task Apply() { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
        async Task Pick(string id) { var row = model.Rows.Single(item => item.Id == id); row.Selected = row.Choices.Single(choice => choice.Id == "on"); await model.ReviewCommand.ExecuteAsync(null); }
        async Task Open(string name)
        {
            fixture = new(Path.Combine(root, "undo-" + name), catalog) { Missing = false, AllowOwnership = true }; App.Operations = fixture;
            model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null); await Pick(mine); await Apply();
        }
        async Task Own() { await model.ReviewOwnershipAsync(@"C:\fixture-ownership.txt"); await Apply(); }
        async Task Undoes(string expected, string label)
        {
            var shown = model.CanRestore; await model.ReviewRestoreCommand.ExecuteAsync(null);
            var opened = string.Join(",", model.Changes.Select(change => change.Name).Order());
            check(shown && model.HasReview && opened == expected, label + ", Undo opens " + expected + ": " + opened);
            model.CloseReviewCommand.Execute(null);
        }
        void Age() => typeof(WindowsTweaksViewModel).GetField("_loadedTicks", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.SetValue(model, Environment.TickCount64 - 61000);
        try
        {
            foreach (var id in new[] { "file-permissions-0123456789abcdef", "restore-point-0123456789abcdef" })
            {
                await Open("read-" + id[..4]);
                var review = await fixture.PreviewWindowsTweaksAsync(id, [new(file, "on")]); await fixture.ApplyWindowsTweaksAsync(review, false);
                await model.RefreshCommand.ExecuteAsync(null); Age();
                var reads = fixture.StatusReads; var gate = new TaskCompletionSource(); fixture.BeforeStatus = () => gate.Task;
                var read = model.ShowAsync();
                model.SelectedProfile = model.Profiles.Single(profile => profile.Id == id);
                gate.SetResult(); await read; fixture.BeforeStatus = null;
                check(fixture.StatusReads == reads + 1 && model.ProfileId == id && model.SelectedProfile?.Id == id, "A profile chosen during a background read stays chosen: " + model.ProfileId);
                await Undoes(file, "After that read of " + id);
                check(model.ProfileId == id && model.SelectedProfile?.Id == id, "Back keeps the chosen profile: " + model.ProfileId);
                await Undoes(file, "After Back from " + id);
                Age(); reads = fixture.StatusReads; await model.ShowAsync();
                check(fixture.StatusReads == reads && model.ProfileId == id, "A profile chosen before a visit stays chosen: " + model.ProfileId);
                model.ShowAdvanced = false;
                check(model.ProfileId == own, "Hiding the profiles leaves the chosen one: " + model.ProfileId);
                await Undoes(mine, "With the profiles hidden");
            }

            foreach (var (step, act) in new (string, Func<Task>)[]
            {
                ("nothing else", () => Task.CompletedTask),
                ("Refresh", () => model.RefreshCommand.ExecuteAsync(null)),
                ("a background read", () => { Age(); return model.ShowAsync(); }),
                ("Clear", () => { model.ClearSelectionCommand.Execute(null); return Task.CompletedTask; }),
                ("a search", () => { model.FindSetting("waiting"); return Task.CompletedTask; }),
                ("Show advanced off", () => { model.ShowAdvanced = false; return Task.CompletedTask; }),
                ("a closed review", async () => { await Pick("waiting"); model.CloseReviewCommand.Execute(null); }),
                ("a refused second file", async () => { fixture.OwnershipId = "file-permissions-fedcba9876543210"; fixture.FailApply = true; await Own(); fixture.FailApply = false; }),
                ("a failed reload", async () => { fixture.FailRead = true; await model.RefreshCommand.ExecuteAsync(null); fixture.FailRead = false; await model.RefreshCommand.ExecuteAsync(null); }),
            })
            {
                await Open("step-" + step.Replace(" ", "")); await Own(); await act();
                check(model.ProfileId == own && model.ShowProfileName, "The page shows my-settings after a file ownership change and " + step + ": " + model.ProfileId);
                await Undoes(file, "After a file ownership change and " + step);
                check(model.ProfileId == own, "Back shows my-settings again after " + step + ": " + model.ProfileId);
                await Undoes(file, "After Back and " + step);
            }

            foreach (var (step, name, act) in new (string, string, Func<Task>)[]
            {
                ("a setting turned on and off again", own, () => { var row = model.Rows.Single(item => item.Id == "waiting"); row.ToggleOn = true; row.ToggleOn = false; return Task.CompletedTask; }),
                ("a chosen saved profile", own, () => { model.SelectedProfile = model.Profiles.Single(profile => profile.Id == own); return Task.CompletedTask; }),
                ("a chosen saved profile and a typed name", "gaming", () => { model.SelectedProfile = model.Profiles.Single(profile => profile.Id == own); model.ProfileId = "gaming"; return Task.CompletedTask; }),
            })
            {
                await Open("old-" + step.Replace(" ", "")); await act(); Age(); var reads = fixture.StatusReads;
                fixture.TransformStatus = inspection => inspection with { Settings = [.. inspection.Settings.Select(status => status.Id == "waiting" ? status with { ConfiguredChoices = ["on"] } : status)] };
                await model.ShowAsync();
                check(fixture.StatusReads == reads + 1 && model.Rows.Single(row => row.Id == "waiting").IsApplied && model.ProfileId == name, "After " + step + " the next visit shows what Windows has now, under " + name + ": " + (fixture.StatusReads - reads) + " reads, " + model.ProfileId);
            }

            await Open("named"); model.ProfileId = "gaming"; var typed = model.Rows.Single(row => row.Id == "waiting"); typed.Selected = typed.Choices.Single(choice => choice.Id == "on");
            model.ShowAdvanced = false;
            check(model.ProfileId == "gaming" && typed.HasPendingChange, "Turning Show advanced off keeps the typed name and the picks: " + model.ProfileId);
            await model.ReviewCommand.ExecuteAsync(null); await Apply();
            var named = fixture.Choices.Read().Profiles;
            check(named.Single(profile => profile.Id == own).Selections is [{ SettingId: mine }] && named.SingleOrDefault(profile => profile.Id == "gaming")?.Selections.Any(item => item.SettingId == "waiting") == true, "The picks are saved under the typed name only: " + string.Join("; ", named.Select(profile => profile.Id + " " + string.Join(",", profile.Selections.Select(item => item.SettingId)))));

            await Open("empty-name"); model.ProfileId = " "; model.ShowAdvanced = false;
            check(model.ProfileId == own, "Turning Show advanced off with an empty name goes back to my-settings: " + model.ProfileId);

            foreach (var chosen in new[] { false, true })
            {
                var when = chosen ? " for a chosen file" : " right after a file change";
                await Open("failed-undo-" + chosen); await Own();
                if (chosen) model.SelectedProfile = model.Profiles.Single(profile => profile.Id == fixture.OwnershipId);
                fixture.BeforePreview = () => Task.FromException(new IOException("Controlled preview failure")); await model.ReviewRestoreCommand.ExecuteAsync(null); fixture.BeforePreview = null;
                check(!model.HasReview && model.Status.StartsWith("Couldn't prepare", StringComparison.Ordinal) && model.ProfileId == (chosen ? fixture.OwnershipId : own), "A failed undo review" + when + " leaves the page where it was: " + model.ProfileId);
                await Undoes(file, "After a failed undo review" + when);
            }

            await Open("undone"); await Own(); await model.ReviewRestoreCommand.ExecuteAsync(null); await Apply();
            check(fixture.Choices.Read().Profiles is [{ Id: own, Selections: [{ SettingId: mine }] }] && fixture.Windows.ReadState()!.Profiles is [{ Id: own }], "Undoing the file change keeps my-settings and its choices");
            await Undoes(mine, "After the file change is undone");

            await Open("chosen"); await Own(); model.SelectedProfile = model.Profiles.Single(profile => profile.Id == own);
            await Undoes(mine, "After choosing my-settings");

            await Open("typed"); await Own(); model.ProfileId = "other"; model.ProfileId = own;
            await Undoes(mine, "After typing my-settings");

            await Open("own-later"); await Own(); await Pick("waiting"); await Apply();
            await Undoes("picked,waiting", "After my-settings is changed last");
        }
        finally { App.Operations = kept; }
    }
    private static async Task Ownership(string root, Action<bool, string> check)
    {
        var kept = App.Operations; const string owned = "file-permissions-0123456789abcdef", waiting = "waiting";
        var catalog = OwnershipCatalog();
        try
        {
            foreach (var end in new[] { "applied", "closed", "chosen for undo", "undone" })
                foreach (var way in new[] { "hand picks", "Add a preset", "the preset button" })
                {
                    var label = "File ownership " + end + ", then " + way + ": ";
                    var fixture = new Fixture(Path.Combine(root, "pick-owned-" + (end + way).Replace(" ", "")), catalog) { Missing = false, AllowOwnership = true }; App.Operations = fixture;
                    fixture.Choices.Save(catalog, "my-settings", [new(waiting, "on")], null);
                    var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
                    WindowsTweakRow Row(string id) => model.Rows.Single(row => row.Id == id);
                    async Task Apply() { model.Approved = true; await model.ApplyCommand.ExecuteAsync(null); }
                    await model.ReviewOwnershipAsync(@"C:\fixture-ownership.txt");
                    check(model.HasReview && model.ProfileId == owned, label + "the review has its own name: " + model.ProfileId);
                    if (end == "closed") model.CloseReviewCommand.Execute(null); else await Apply();
                    if (end is "chosen for undo" or "undone")
                    {
                        model.SelectedProfile = model.Profiles.Single(profile => profile.Id == owned);
                        await model.ReviewRestoreCommand.ExecuteAsync(null);
                        check(model.HasReview && model.ProfileId == owned && model.ApplyLabel == "Undo changes", label + "choosing it opens its undo: " + model.ProfileId + ", " + model.ApplyLabel);
                        if (end == "undone") await Apply();
                        else { model.CloseReviewCommand.Execute(null); model.SelectedProfile = model.Profiles.Single(profile => profile.Id == owned); }
                    }
                    if (end != "chosen for undo") check(model.ProfileId == "my-settings" && model.ShowProfileName, label + "the page is back on my-settings: " + model.ProfileId);
                    check(Row(waiting).Selected.Id == "on", label + "the choices saved earlier are on the page: " + Row(waiting).Selected.Id);

                    if (way == "the preset button") await model.ShowFpsPresetCommand.ExecuteAsync(null);
                    else
                    {
                        if (way == "hand picks") Row("picked").Selected = Row("picked").Choices.Single(choice => choice.Id == "on");
                        else model.SelectedPreset = new(WindowsTweaksViewModel.FpsPresetId, "Fixture preset");
                        await model.ReviewCommand.ExecuteAsync(null);
                    }
                    check(model.HasReview && model.ProfileId == "my-settings", label + "the review is for my-settings: " + model.ProfileId);
                    await Apply();
                    var saved = fixture.Choices.Read().Profiles;
                    check(saved is [{ Id: "my-settings" }] && saved[0].Selections.Select(item => item.SettingId).Order().SequenceEqual(["picked", waiting]), label + "both choices are saved, only under my-settings: " + string.Join("; ", saved.Select(profile => profile.Id + " " + string.Join(",", profile.Selections.Select(item => item.SettingId)))));
                    var state = fixture.Windows.ReadState()!.Profiles.Select(profile => profile.Id).Order().ToArray();
                    check(state.SequenceEqual(end is "applied" or "chosen for undo" ? [owned, "my-settings"] : ["my-settings"]) && state.All(id => model.Profiles.Any(profile => profile.Id == id)), label + "undo lists each change under its own name: " + string.Join(", ", state));
                }
        }
        finally { App.Operations = kept; }
    }
    private static async Task Interrupted(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var kept = App.Operations; var fixture = new Fixture(Path.Combine(root, "pick-interrupted"), catalog) { Missing = false }; App.Operations = fixture;
        var setting = catalog.Settings.Single(item => item.Id.StartsWith("windows.7d8fcb29", StringComparison.Ordinal));
        var registry = catalog.Settings.Single(item => item.Id.StartsWith("windows.53f9e4a9", StringComparison.Ordinal));
        async Task<string> Warning(string before, string after, int attempted)
        {
            var from = setting.Options.Single(option => option.Name == before).Controls!.Single(); var to = setting.Options.Single(option => option.Name == after).Controls!.Single();
            var plan = fixture.Engine.Preview("interrupted", [new(registry.Id, registry.Options[0].Id)]) with
            {
                Controls = new ControlPlan([], [new(new TweakControlRead(from.Address, "interrupted", "interrupted", from.Value), to.Value)], []),
            };
            fixture.Recovery = new(null, new ControlJournal(plan, "interrupted", attempted), "interrupted");
            var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null); model.ReviewRecoveryCommand.Execute(null);
            check(model.HasReview && model.Status == "Review the interrupted change", "The interrupted change can be reviewed: " + model.Status);
            return model.SecurityWarning;
        }
        var lowered = await Warning("Stopped", "Running", 1);
        check(lowered == "Turns off the Update Orchestrator service. Windows is less protected.", "Undoing an interrupted change warns when it writes back a value that lowers security: " + lowered);
        check(await Warning("Running", "Stopped", 1) == "", "Undoing an interrupted change that lowered security doesn't warn");
        check(await Warning("Stopped", "Running", 0) == "", "A change that never started isn't part of the warning");
        App.Operations = kept;
    }
    private static async Task Outside(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        var kept = App.Operations; var folder = Path.Combine(root, "pick-outside"); var fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture;
        var control = catalog.Settings.Single(setting => setting.Id.StartsWith("windows.53f9e4a9", StringComparison.Ordinal)); var address = control.Options[0].Changes[0].Address;
        void Set(uint value)
        {
            var path = Path.Combine(folder, "windows.json"); var data = OperationFiles.Read<TweakFixture>(path); var parts = address.KeyPath.Split('\\');
            for (var count = 1; count <= parts.Length; count++) { var key = @"\REGISTRY\MACHINE\" + string.Join('\\', parts.Take(count)); data.Keys.TryAdd(key.ToUpperInvariant(), new(key, "fixture", [])); }
            data.Keys[(@"\REGISTRY\MACHINE\" + address.KeyPath).ToUpperInvariant()].Values[address.ValueName!.ToUpperInvariant()] = new(address.ValueName, 4, BitConverter.GetBytes(value)); OperationFiles.Write(path, data);
        }
        async Task<WindowsTweaksViewModel> Open() { var opened = Fixture.OpenPage(); await opened.RefreshCommand.ExecuteAsync(null); return opened; }
        void Pick(WindowsTweaksViewModel page, string id, string option) { var row = page.Rows.Single(item => item.Id == id); row.Selected = row.Choices.Single(choice => row.Definition.Options.Any(item => item.Id == choice.Id && item.Name == option)); }
        async Task Apply(WindowsTweaksViewModel page) { var before = fixture.Applies; page.Approved = true; await page.ApplyCommand.ExecuteAsync(null); if (fixture.Applies != before + 1) check(false, "The fixture change was applied: " + page.Status + " " + page.Detail); }
        Set(1); var model = await Open(); Pick(model, control.Id, "Off (0)"); await model.ReviewCommand.ExecuteAsync(null); await Apply(model);
        Set(1); Pick(model, "explorer.file-extensions", "Show"); await model.ReviewCommand.ExecuteAsync(null);
        check(model.SecurityWarning.StartsWith("Turns off User Account Control. ", StringComparison.Ordinal), "A protection turned back on outside the app is named when another change turns it off again: " + model.SecurityWarning);
        model.CloseReviewCommand.Execute(null); await model.ReviewRestoreCommand.ExecuteAsync(null);
        check(model.HasReview && model.SecurityWarning == "", "Undoing a choice that lowered security shows no warning: " + model.SecurityWarning);
        model.CloseReviewCommand.Execute(null);

        folder = Path.Combine(root, "pick-outside-off"); fixture = new Fixture(folder, catalog) { Missing = false }; App.Operations = fixture;
        Set(0); model = await Open(); Pick(model, control.Id, "On (1)"); await model.ReviewCommand.ExecuteAsync(null);
        check(model.HasReview && model.SecurityWarning == "", "Turning a protection on shows no warning: " + model.SecurityWarning);
        await Apply(model); await model.ReviewRestoreCommand.ExecuteAsync(null);
        check(model.SecurityWarning == "Turns off User Account Control. Windows is less protected.", "Undoing a choice that raised security names what goes off again and offers no undo of its own: " + model.SecurityWarning);
        App.Operations = kept;
    }
}
