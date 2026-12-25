using System.Text;
using System.Text.Json;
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
                App.Operations = fixture; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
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
                fixture.WriteRefused = (target, _) => target == address;
                var status = await Undo(applied);
                check(fixture.Windows.Read(address).Value is null && fixture.Windows.ReadState()!.Profiles.Length == 0,
                    "Undo is never blocked by the way-back check: it removes the 0 after Windows starts refusing writes to the value (" + status + ")");
                continue;
            }
            fixture.WriteRefused = (target, _) => target == address;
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
        await HeldChecks(root, catalog, news, address, check);
    }
    static async Task HeldChecks(string root, TweakCatalog catalog, TweakDefinition news, RegistryAddress address, Action<bool, string> check)
    {
        var other = address with { ValueName = "Other" };
        TweakDefinition Row(string id, RegistryAddress target, params (string Id, uint Value)[] options) => new(id, id, "System", "Fixture", 10240, 26200, ["*"], "none",
            options.Select(option => new TweakOption(option.Id, option.Id, [new(target, option.Value)])).ToArray(), [new("Fixture", "fixture", "isolated UI validation")]);
        var edit = Row("edit", address, ("one", 1), ("two", 2));
        var soft = catalog.Settings.Single(setting => setting.Id == "windows.d09ccd0fee309f49");
        var softOff = soft.Options.Single(option => option.Changes.Length == 3).Id;
        var softOn = soft.Options.Single(option => option.Name == "On for this user").Id;
        var subscribed = soft.Options.Single(option => option.Id == softOn).Changes.Single(change => change.Address.ValueName == "SubscribedContent-338389Enabled").Address;
        var landing = subscribed with { ValueName = "SoftLandingEnabled" };
        var customOld = address with { ValueName = "CustomOld" };
        var windowed = catalog.Settings.Single(setting => setting.Id == "windows.2d6f1c41f1387e03");
        var vrr = catalog.Settings.Single(setting => setting.Id == "windows.670228df8894e32e");
        var bits = catalog.Settings.Single(setting => setting.Id == "windows.bdee78b3d81a9425");
        var manual = bits.Options.Single(option => option.Name == "Manual");
        var longName = new string('L', 12000);
        var longTarget = address with { ValueName = "LongName" };
        var longRow = new TweakDefinition("custom.long", longName, "System", "Fixture", 10240, 26200, ["*"], "none", [new("on", "On", [new(longTarget, 1)])], [new("Fixture", "fixture", "isolated UI validation")]);
        var companion = catalog.Settings.Single(setting => setting.Id == "windows.8e26b01782e8e151");
        var sleOn = companion.Options.Single(option => option.Name == "On (1)").Id;
        var policy = soft.Options.Single(option => option.Id == softOff).Changes.Single(change => change.Address.ValueName == "DisableSoftLanding").Address;
        var custom = Row("custom.old", customOld, ("on", 1));
        var extra = Row("extra", other, ("on", 1), ("off", 0));
        var off = news.Options.Single(option => option.Changes.Single().Dword == 0).Id;
        var remove = news.Options.Single(option => option.Changes.Single().Dword is null).Id;
        var subset = catalog with { Settings = [news, edit, extra, soft, custom, windowed, companion, vrr, bits, longRow], Presets = [new("drift", "Drift", [new(news.Id, remove), new(companion.Id, sleOn)]), new("held-off", "Held off", [new(news.Id, off), new("extra", "on")]),
            new("held-remove", "Held remove", [new(news.Id, remove), new("extra", "on")]), new("soft-on", "Soft on", [new(soft.Id, softOn), new("extra", "on")])], Incompatible = null };
        RegistryValueData Dword(uint value) => new(address.ValueName!, 4, BitConverter.GetBytes(value));
        Fixture Seed(string name, uint? value)
        {
            var directory = Path.Combine(root, "no-way-back-" + name);
            var fixture = new Fixture(directory, subset, 26100) { Missing = false };
            var path = Path.Combine(directory, "windows.json"); var data = OperationFiles.Read<TweakFixture>(path);
            var parts = address.KeyPath.Split('\\');
            for (var count = 1; count <= parts.Length; count++)
            {
                var key = @"\REGISTRY\MACHINE\" + string.Join('\\', parts.Take(count)); data.Keys.TryAdd(key.ToUpperInvariant(), new(key, "fixture", []));
            }
            if (value is { } seeded) data.Keys[(@"\REGISTRY\MACHINE\" + address.KeyPath).ToUpperInvariant()].Values[address.ValueName!.ToUpperInvariant()] = Dword(seeded);
            OperationFiles.Write(path, data);
            return fixture;
        }
        void Put(Fixture fixture, RegistryAddress target, uint? value) => PutRaw(fixture, target, value is { } set ? new(target.ValueName!, 4, BitConverter.GetBytes(set)) : null);
        void PutRaw(Fixture fixture, RegistryAddress target, RegistryValueData? value)
        {
            var path = fixture.Windows.Context.StoreId["fixture:".Length..]; var data = OperationFiles.Read<TweakFixture>(path);
            var hive = target.Hive == "CurrentUser" ? @"\REGISTRY\USER\" + fixture.Windows.Context.Owner.UserSid : @"\REGISTRY\MACHINE";
            var parts = target.KeyPath.Split('\\');
            for (var count = 1; count <= parts.Length; count++) { var key = hive + "\\" + string.Join('\\', parts.Take(count)); data.Keys.TryAdd(key.ToUpperInvariant(), new(key, "fixture", [])); }
            var values = data.Keys[(hive + "\\" + target.KeyPath).ToUpperInvariant()].Values;
            if (value is not null) values[target.ValueName!.ToUpperInvariant()] = value; else values.Remove(target.ValueName!.ToUpperInvariant());
            OperationFiles.Write(path, data);
        }
        void Apply(Fixture fixture, TweakPlan plan) { var file = Path.Combine(Path.GetDirectoryName(fixture.Windows.Context.StoreId["fixture:".Length..])!, plan.OperationId + ".json"); OperationFiles.Write(file, plan); fixture.Engine.Apply(file, OperationFiles.HashFile(file)); }
        RegistryValueData? Now(Fixture fixture, RegistryAddress target) => fixture.Windows.Read(target).Value;
        string Refusal(Action review) { try { review(); return ""; } catch (InvalidDataException error) { return error.Message; } }

        TweakPlan plan;
        const long Cap = 8 * 1024 * 1024;
        (string Name, Func<Task> Run)[] scenarios =
        [
            ("edit", () =>
            {
                var active = Seed("held-edit", 0);
                Apply(active, active.Engine.Preview("my-settings", [new("edit", "two")]));
                active.WriteRefused = (target, value) => target == address && value.Bytes.SequenceEqual(BitConverter.GetBytes(0u));
                var refused = Refusal(() => active.Engine.Preview("my-settings", [new("edit", "one")]));
                check(refused == "edit is not supported on this Windows build or edition." && TweakRead.SameValue(Now(active, address), Dword(2)),
                    "Editing an active profile is refused when its Undo would have to write a saved value Windows refuses: " + refused);
                return Task.CompletedTask;
            }),
            ("missing", () =>
            {
                var missing = Seed("held-missing", 0);
                Apply(missing, missing.Engine.Preview("my-settings", [new("edit", "two")]));
                var data = OperationFiles.Read<TweakFixture>(Path.Combine(root, "no-way-back-held-missing", "windows.json"));
                data.Keys.Remove((@"\REGISTRY\MACHINE\" + address.KeyPath).ToUpperInvariant()); OperationFiles.Write(Path.Combine(root, "no-way-back-held-missing", "windows.json"), data);
                missing.WriteRefused = (target, value) => target == address && value.Bytes.SequenceEqual(BitConverter.GetBytes(0u));
                var refused = Refusal(() => missing.Engine.Preview("my-settings", [new("edit", "one")]));
                check(refused.Length > 0 && !missing.Windows.Read(address).KeyExists, "An edit into a key that went missing is refused when its Undo would have to write a saved value back: " + refused);
                return Task.CompletedTask;
            }),
            ("safe", () =>
            {
                var safe = Seed("held-safe", null);
                Apply(safe, safe.Engine.Preview("my-settings", [new(news.Id, off)]));
                safe.WriteRefused = (target, _) => target == address;
                plan = safe.Engine.Preview("my-settings", [new(news.Id, remove)]);
                Apply(safe, plan);
                Apply(safe, safe.Engine.Preview("my-settings", []));
                check(Now(safe, address) is null && safe.Windows.ReadState()!.Profiles.Length == 0,
                    "With every write refused, switching the profile to Remove this override is allowed because its Undo only deletes, and that Undo works");
                return Task.CompletedTask;
            }),
            ("preset", () =>
            {
                var held = Seed("held-preset", 0);
                Apply(held, held.Engine.Preview("my-settings", [new(news.Id, remove)]));
                held.WriteRefused = (target, _) => target == address;
                plan = held.Engine.PreviewPreset("my-settings", "held-off");
                check(plan.Skipped.Contains(news.Name) && plan.Changes.All(change => change.Before.Address == other) && plan.Profiles.Single(profile => profile.Id == "my-settings").Selections.Contains(new(news.Id, remove)),
                    "A preset skips the refused pick, leaves its target and the profile's earlier claim alone, and changes only the other pick");
                Apply(held, plan);
                check(Now(held, address) is null && TweakRead.SameValue(Now(held, other), Dword(1) with { Name = "Other" }), "That preset applies its writable pick and nothing for the skipped one");
                plan = held.Engine.Preview("my-settings", [new("extra", "off")]);
                check(plan.Skipped.Contains(news.Name) && plan.Changes is [{ Before.Address: var changed }] && changed == other && plan.Profiles.Single(profile => profile.Id == "my-settings").Selections.Contains(new(news.Id, remove)),
                    "Dropping a pick whose release would write a value Windows refuses keeps that claim and its target as they are");
                return Task.CompletedTask;
            }),
            ("desktop", async () =>
            {
                foreach (var route in new[] { "preset", "rows" })
                {
                    var desk = Seed("desk-" + route, 0);
                    desk.WriteRefused = (target, _) => target == address;
                    App.Operations = desk; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
                    if (route == "preset") model.SelectedPreset = model.Presets.Single(choice => choice.Id == "held-remove");
                    else
                    {
                        var row = model.Rows.Single(item => item.Id == news.Id); row.Selected = row.Choices.Single(choice => choice.Id == remove);
                        var second = model.Rows.Single(item => item.Id == "extra"); second.Selected = second.Choices.Single(choice => choice.Id == "on");
                    }
                    await model.ReviewCommand.ExecuteAsync(null);
                    check(model.Changes.Count == 1 && model.Detail.Contains(news.Name + " is not supported on this Windows build or edition.", StringComparison.Ordinal),
                        "The desktop " + route + " review lists the refused pick as not supported and keeps the writable one: " + model.Status + " " + model.Detail);
                    model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                    check(desk.Applies == 1 && TweakRead.SameValue(Now(desk, address), Dword(0)) && TweakRead.SameValue(Now(desk, other), Dword(1) with { Name = "Other" }),
                        "Applying the desktop " + route + " writes the writable pick and leaves the refused one's value as it was: " + model.Status);
                    await model.ReviewRestoreCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                    check(Now(desk, other) is null && TweakRead.SameValue(Now(desk, address), Dword(0)), "Undo of the desktop " + route + " removes the writable pick: " + model.Status);
                }
            }),
            ("ownership", () =>
            {
                var owner = Seed("held-ownership", 0);
                owner.WriteRefused = (target, _) => target == address;
                Apply(owner, owner.Engine.Preview("my-settings", [new(news.Id, off)]));
                Put(owner, address, null);
                var refused = Refusal(() => owner.Engine.Preview("my-settings", [new(news.Id, remove)]));
                check(refused.Length > 0 && Now(owner, address) is null, "Taking ownership of an absent value whose saved original Windows won't write back is refused: " + refused);
                return Task.CompletedTask;
            }),
            ("overlap", () =>
            {
                var shared = Seed("held-overlap", 0);
                Apply(shared, shared.Engine.Preview("profile-a", [new(news.Id, remove)]));
                shared.WriteRefused = (target, _) => target == address;
                Put(shared, address, 0);
                var refused = Refusal(() => shared.Engine.Preview("profile-b", [new(news.Id, remove)]));
                check(refused.Length > 0 && TweakRead.SameValue(Now(shared, address), Dword(0)),
                    "A second profile can't delete a value another profile holds when the last Undo couldn't write it back: " + refused);
                return Task.CompletedTask;
            }),
            ("reimport", () =>
            {
                var import = Seed("held-reimport", null);
                Put(import, customOld, 0);
                Apply(import, import.Engine.Preview("my-settings", [new("custom.old", "on")]));
                import.WriteRefused = (target, _) => target == customOld;
                var replaced = import.EngineFor(subset with { Settings = [news, edit, extra, soft, windowed, companion, vrr, bits, longRow, Row("custom.new", address with { ValueName = "CustomNew" }, ("on", 1))] });
                plan = replaced.Preview("my-settings", [new("extra", "on")]);
                check(plan.Changes is [{ Before.Address: var changed }] && changed == other && plan.Skipped.Contains("CustomOld"),
                    "A re-imported custom setting whose release is refused keeps its saved claim while the other pick proceeds");
                var file = Path.Combine(root, "no-way-back-held-reimport", plan.OperationId + ".json"); OperationFiles.Write(file, plan); replaced.Apply(file, OperationFiles.HashFile(file));
                check(TweakRead.SameValue(Now(import, customOld), Dword(1) with { Name = "CustomOld" }) && TweakRead.SameValue(Now(import, other), Dword(1) with { Name = "Other" }),
                    "Applying it writes the other pick and leaves the old custom value as it was");
                return Task.CompletedTask;
            }),
            ("soft", async () =>
            {
                foreach (var route in new[] { "preset", "explicit", "desktop", "omitted" })
                {
                    var land = Seed("soft-" + route, null);
                    Put(land, landing, 0);
                    if (route == "omitted") Put(land, subscribed, 1);
                    Apply(land, land.Engine.Preview("my-settings", [new(soft.Id, softOff)]));
                    Put(land, landing, 0);
                    land.WriteRefused = (target, _) => target == subscribed;
                    TweakPlan? reviewed = null;
                    if (route == "preset") reviewed = land.Engine.PreviewPreset("my-settings", "soft-on");
                    else if (route == "explicit") reviewed = land.Engine.Preview("my-settings", [new(soft.Id, softOn), new("extra", "on")]);
                    else if (route == "omitted") reviewed = land.Engine.Preview("my-settings", [new("extra", "on")]);
                    if (reviewed is not null)
                    {
                        check(reviewed.Skipped.Contains(soft.Name) && reviewed.Changes is [{ Before.Address: var changed }] && changed == other,
                            "Soft Landing " + route + ": the refused setting keeps its claims and only the other pick changes");
                        Apply(land, reviewed);
                    }
                    else
                    {
                        App.Operations = land; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
                        model.SelectedPreset = model.Presets.Single(choice => choice.Id == "soft-on");
                        await model.ReviewCommand.ExecuteAsync(null);
                        check(model.Changes.Count(change => !change.SavedOnly) == 1 && model.Changes.Single(change => change.SavedOnly).SettingId == soft.Id && model.Detail.Contains(soft.Name + " is not supported on this Windows build or edition.", StringComparison.Ordinal),
                            "Soft Landing desktop: the review shows one Windows change, the replaced saved choice and that it is not supported: " + model.Detail);
                        model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                        check(land.Choices.Read().Profiles.Single().Selections.Contains(new(soft.Id, softOn)), "Soft Landing desktop: the replaced choice the review listed is saved");
                    }
                    check(TweakRead.SameValue(Now(land, landing), Dword(0) with { Name = "SoftLandingEnabled" }) && TweakRead.SameValue(Now(land, other), Dword(1) with { Name = "Other" }),
                        "Soft Landing " + route + ": applying leaves SoftLandingEnabled as read and writes the other pick");
                }
            }),
            ("capture", () =>
            {
                var big = Seed("capture", null);
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var original = new RegistryValueData(dx.ValueName!, 1, Encoding.Unicode.GetBytes("Outside=" + new string('x', 32758) + ";\0"));
                PutRaw(big, dx, original);
                Apply(big, big.Engine.Preview("my-settings", [new(windowed.Id, windowed.Options.Single(option => option.Name == "On").Id)]));
                var grown = Now(big, dx)!.Bytes.Length;
                Apply(big, big.Engine.Preview("my-settings", []));
                check(grown > 65536 && TweakRead.SameValue(Now(big, dx), original), "A choice that grows a value past 64 KiB applies, and Undo reads it back and restores the exact original bytes");
                return Task.CompletedTask;
            }),
            ("receipt", () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var on = windowed.Options.Single(option => option.Name == "On").Id;
                var huge = Seed("receipt-huge", null);
                var large = new RegistryValueData(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', 1000000) + ";\0"));
                PutRaw(huge, dx, large);
                var refused = Refusal(() => huge.Engine.Preview("my-settings", [new(windowed.Id, on)]));
                check(large.Bytes.Length == 2000052 && refused == windowed.Name + " is not supported on this Windows build or edition." && TweakRead.SameValue(Now(huge, dx), large) && huge.Windows.ReadState() is null,
                    "A choice whose recovery receipt would pass the 8 MiB state limit is refused at review, before anything is written: " + refused);
                var near = Seed("receipt-near", null);
                var original = new RegistryValueData(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', 774974) + ";\0"));
                PutRaw(near, dx, original);
                var reviewed = near.Engine.Preview("my-settings", [new(windowed.Id, on)]);
                var receipt = TweakEngine.SerializeState(TweakEngine.NextState(reviewed, new string('0', 64), near.Windows.ReadState())).Length;
                Apply(near, reviewed);
                Apply(near, near.Engine.Preview("my-settings", []));
                check(receipt > 8000000 && receipt <= 8 * 1024 * 1024 && TweakRead.SameValue(Now(near, dx), original) && near.Windows.ReadState()!.Profiles.Length == 0,
                    "A choice whose receipt is just under the limit (" + receipt + " bytes) applies, and Undo restores the exact original");
                return Task.CompletedTask;
            }),
            ("journal", () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var mixed = Seed("journal", null);
                PutRaw(mixed, dx, new(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', 774974) + ";\0")));
                var path = mixed.Windows.Context.StoreId["fixture:".Length..]; var data = OperationFiles.Read<TweakFixture>(path);
                var service = manual.Controls!.Single().Address;
                data.Controls[service.Key] = new(service, "service:fixture:bits", "fixture-binding", ControlValues.From(2), "Fixture BITS");
                OperationFiles.Write(path, data);
                plan = mixed.Engine.Preview("my-settings", [new(windowed.Id, windowed.Options.Single(option => option.Name == "On").Id), new(bits.Id, manual.Id)]);
                check(plan.Skipped.Contains(windowed.Name) && plan.Changes.Length == 0 && plan.Controls?.Changes.Length == 1,
                    "A mixed registry and control plan whose control recovery journal wouldn't fit refuses the large choice at review and keeps the control change");
                return Task.CompletedTask;
            }),
            ("headroom", () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var on = windowed.Options.Single(option => option.Name == "On").Id;
                long Receipt(int length)
                {
                    var probe = Seed("headroom-" + length, null);
                    PutRaw(probe, dx, new(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', length) + ";\0")));
                    return TweakEngine.SerializeState(TweakEngine.NextState(probe.Engine.Preview("my-settings", [new(windowed.Id, on)]), new string('0', 64), null)).Length;
                }
                var (first, second) = (Receipt(500000), Receipt(510000));
                var length = 500000 + (int)((Cap - 2048 - first) * 10000 / (second - first));
                var expected = first + (second - first) * (length - 500000) / 10000;
                var close = Seed("headroom-close", null);
                PutRaw(close, dx, new(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', length) + ";\0")));
                var refused = Refusal(() => close.Engine.Preview("my-settings", [new(windowed.Id, on)]));
                check(expected > Cap - 4096 && expected < Cap && refused == windowed.Name + " is not supported on this Windows build or edition.",
                    "A receipt inside the review headroom (about " + expected + " bytes, under the cap) is refused at review, so Apply can't meet a larger one: " + refused);
                return Task.CompletedTask;
            }),
            ("control-cap", () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var on = windowed.Options.Single(option => option.Name == "On").Id;
                var service = manual.Controls!.Single().Address;
                (Fixture Store, long Bytes) Full(int length)
                {
                    var full = Seed("control-cap-" + length, null);
                    PutRaw(full, dx, new(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', length) + ";\0")));
                    Apply(full, full.Engine.Preview("p1", [new(windowed.Id, on)]));
                    var path = full.Windows.Context.StoreId["fixture:".Length..]; var data = OperationFiles.Read<TweakFixture>(path);
                    var held = data.State!.Profiles.Single();
                    data.State = data.State with { Profiles = [held, held with { Id = "p2" }, held with { Id = "p3" }, held with { Id = "p4" }], History = [] };
                    data.Controls[service.Key] = new(service, "service:fixture:bits", "fixture-binding", ControlValues.From(2), "Fixture BITS");
                    OperationFiles.Write(path, data);
                    return (full, TweakEngine.SerializeState(full.Windows.ReadState()!).Length);
                }
                var (_, first) = Full(500000);
                var (_, second) = Full(501000);
                var (store, bytes) = Full(500000 + (int)((Cap - 300 - first) * 1000 / (second - first)));
                var refused = Refusal(() => store.Engine.Preview("p5", [new(bits.Id, manual.Id)]));
                check(bytes < Cap && refused == bits.Name + " is not supported on this Windows build or edition.",
                    "A control-only choice that would push a " + bytes + "-byte saved state past the cap is refused by name at review: " + refused);
                Apply(store, store.Engine.Preview("p1", []));
                check(store.Windows.ReadState()!.Profiles.All(profile => profile.Id != "p1"), "Undo of a profile is never refused for its receipt size, even from a state inside the review headroom");
                return Task.CompletedTask;
            }),
            ("long-name", () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var on = new TweakSelection(windowed.Id, windowed.Options.Single(option => option.Name == "On").Id);
                var service = manual.Controls!.Single().Address;
                Fixture Make(string name, int length)
                {
                    var made = Seed(name, null);
                    PutRaw(made, dx, new(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=0;Outside=" + new string('x', length) + ";\0")));
                    var path = made.Windows.Context.StoreId["fixture:".Length..]; var data = OperationFiles.Read<TweakFixture>(path);
                    data.Controls[service.Key] = new(service, "service:fixture:bits", "fixture-binding", ControlValues.From(2), "Fixture BITS");
                    OperationFiles.Write(path, data);
                    return made;
                }
                long Journal(TweakPlan reviewed) => JsonSerializer.SerializeToUtf8Bytes(new ControlJournal(reviewed, new string('0', 64), reviewed.Controls!.Changes.Length, "awaiting-restart", "boot:" + new string('0', 32)), OperationFiles.Json).Length;
                var first = Journal(Make("long-a", 400000).Engine.Preview("my-settings", [on, new(bits.Id, manual.Id)]));
                var second = Journal(Make("long-b", 401000).Engine.Preview("my-settings", [on, new(bits.Id, manual.Id)]));
                var full = Make("long-full", 400000 + (int)((Cap - 6000 - first) * 1000 / (second - first)));
                full.WriteRefused = (target, _) => target == longTarget;
                plan = full.Engine.Preview("my-settings", [new("custom.long", "on"), on, new(bits.Id, manual.Id)]);
                check(plan.Skipped.Contains(longName) && plan.Skipped.Contains(windowed.Name) && plan.Changes.Length == 0 && plan.Controls?.Changes.Length == 1 && Journal(plan) <= Cap - 4096,
                    "The size check runs on the final plan with its skipped names, so a long skipped name can't push the recovery journal past the cap at Apply (journal " + Journal(plan) + " bytes)");
                return Task.CompletedTask;
            }),
            ("shared", () =>
            {
                var both = Seed("shared-value", null);
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var original = new RegistryValueData(dx.ValueName!, 1, Encoding.Unicode.GetBytes("SwapEffectUpgradeEnable=" + new string('x', 32734) + ";\0"));
                PutRaw(both, dx, original);
                Apply(both, both.Engine.Preview("profile-a", [new(windowed.Id, windowed.Options.Single(option => option.Name == "On").Id)]));
                Apply(both, both.Engine.Preview("profile-b", [new(vrr.Id, vrr.Options.Single(option => option.Name == "On").Id)]));
                Apply(both, both.Engine.Preview("profile-a", []));
                var between = Now(both, dx)!.Bytes.Length;
                Apply(both, both.Engine.Preview("profile-b", []));
                check(original.Bytes.Length == 65520 && between > 65536 && TweakRead.SameValue(Now(both, dx), original) && both.Windows.ReadState()!.Profiles.Length == 0,
                    "Two profiles sharing a 65,520-byte value both undo: the first Undo leaves " + between + " bytes and the second still restores the exact original");
                return Task.CompletedTask;
            }),
            ("outside", async () =>
            {
                var dx = windowed.Options.Single(option => option.Name == "On").Changes.Single().Address;
                var swapOn = windowed.Options.Single(option => option.Name == "On").Id;
                var vrrOn = vrr.Options.Single(option => option.Name == "On").Id;
                RegistryValueData Text(string text) => new(dx.ValueName!, 1, Encoding.Unicode.GetBytes(text + "\0"));
                string Grown(Fixture fixture)
                {
                    var text = Encoding.Unicode.GetString(Now(fixture, dx)!.Bytes)[..^1];
                    return text.Replace("Outside=a;", "Outside=" + new string('x', 3500000) + ";");
                }
                string Undone(string text) => text.Replace("SwapEffectUpgradeEnable=1", "SwapEffectUpgradeEnable=0");
                var page = Seed("outside-page", null);
                PutRaw(page, dx, Text("SwapEffectUpgradeEnable=0;Outside=a;"));
                App.Operations = page;
                var model = Fixture.OpenPage();
                await model.RefreshCommand.ExecuteAsync(null);
                var row = model.Rows.Single(item => item.Id == windowed.Id);
                row.Selected = row.Choices.Single(choice => choice.Id == swapOn);
                await model.ReviewCommand.ExecuteAsync(null);
                model.Approved = true;
                await model.ApplyCommand.ExecuteAsync(null);
                var grown = Grown(page);
                PutRaw(page, dx, Text(grown));
                await model.ReviewRestoreCommand.ExecuteAsync(null);
                model.Approved = true;
                await model.ApplyCommand.ExecuteAsync(null);
                var restored = Now(page, dx)!.Bytes.Length > 7000000;
                restored &= TweakRead.SameValue(Now(page, dx), Text(Undone(grown)));
                check(restored && page.Windows.ReadState()!.Profiles.Length == 0,
                    "After another program grows Windowed game optimizations' value to 7 MB, Undo on the page commits,"
                    + " puts PVU's field back and keeps the outside field: " + model.Status);
                var both = Seed("outside-shared", null);
                PutRaw(both, dx, Text("SwapEffectUpgradeEnable=0;Outside=a;"));
                Apply(both, both.Engine.Preview("profile-a", [new(windowed.Id, swapOn)]));
                Apply(both, both.Engine.Preview("profile-b", [new(vrr.Id, vrrOn)]));
                grown = Grown(both);
                PutRaw(both, dx, Text(grown));
                Apply(both, both.Engine.Preview("profile-a", []));
                var first = TweakRead.SameValue(Now(both, dx), Text(Undone(grown)));
                first &= both.Windows.ReadState()!.Profiles.Single().Id == "profile-b";
                Apply(both, both.Engine.Preview("profile-b", []));
                var last = TweakRead.SameValue(Now(both, dx), Text(Undone(grown).Replace("VRROptimizeEnable=1;", "")));
                check(first && last && both.Windows.ReadState()!.Profiles.Length == 0,
                    "With two profiles holding that value and the same 7 MB outside edit,"
                    + " both Undos commit and each puts back only its own field");
            }),
            ("deep", () =>
            {
                var nested = string.Concat(Enumerable.Repeat(@"\" + new string('k', 200), 200));
                var deep = address with { KeyPath = address.KeyPath + nested, ValueName = "Deep" };
                var store = Seed("deep", null);
                Put(store, deep, 0);
                var custom = subset with { Settings = [.. subset.Settings, Row("custom.deep", deep, ("on", 1))] };
                var engine = store.EngineFor(custom);
                var refused = Refusal(() => engine.Preview("my-settings", [new("custom.deep", "on")]));
                var untouched = TweakRead.SameValue(Now(store, deep), Dword(0) with { Name = "Deep" });
                check(refused == "custom.deep is not supported on this Windows build or edition." && untouched,
                    "A choice whose later Undo could outgrow the receipt, here a value under 200 nested keys"
                    + " whose re-created path would need megabytes, is refused at review: " + refused);
                return Task.CompletedTask;
            }),
            ("companion", () =>
            {
                foreach (var choice in new[] { "On (1)", "Off (0)" })
                {
                    var pair = Seed("companion-" + choice[^2], null);
                    Put(pair, policy, 1); Put(pair, landing, 0);
                    Apply(pair, pair.Engine.Preview("my-settings", [new(soft.Id, softOff)]));
                    Put(pair, landing, 0);
                    pair.WriteRefused = (target, _) => target == policy;
                    plan = pair.Engine.Preview("my-settings", [new(companion.Id, companion.Options.Single(option => option.Name == choice).Id), new("extra", "on")]);
                    check(plan.Skipped.Contains(soft.Name) && plan.Skipped.Contains(companion.Name) && plan.Changes is [{ Before.Address: var changed }] && changed == other,
                        "A companion " + choice + " that would touch a kept setting's value is refused and listed, and the independent row proceeds");
                    Apply(pair, plan);
                    check(TweakRead.SameValue(Now(pair, landing), Dword(0) with { Name = "SoftLandingEnabled" }) && TweakRead.SameValue(Now(pair, other), Dword(1) with { Name = "Other" }),
                        "Applying it leaves SoftLandingEnabled as read and writes the independent row (" + choice + ")");
                }
                return Task.CompletedTask;
            }),
            ("drift", async () =>
            {
                foreach (var route in new[] { "explicit", "preset", "desktop" })
                {
                    var drift = Seed("drift-" + route, 0);
                    Put(drift, landing, 0);
                    Apply(drift, drift.Engine.Preview("my-settings", [new(news.Id, off), new(companion.Id, sleOn)]));
                    Put(drift, landing, 0);
                    drift.WriteRefused = (target, _) => target == address;
                    if (route == "desktop")
                    {
                        App.Operations = drift; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
                        model.SelectedPreset = model.Presets.Single(choice => choice.Id == "drift");
                        await model.ReviewCommand.ExecuteAsync(null);
                        check(model.Changes.Count(change => !change.SavedOnly) == 1 && model.Changes.Single(change => change.SavedOnly).SettingId == news.Id && model.Detail.Contains(news.Name + " is not supported on this Windows build or edition.", StringComparison.Ordinal),
                            "Drift desktop: the same-choice row whose value drifted is reviewed beside the refused pick: " + model.Status + " " + model.Detail);
                        model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
                    }
                    else
                    {
                        plan = route == "preset" ? drift.Engine.PreviewPreset("my-settings", "drift") : drift.Engine.Preview("my-settings", [new(news.Id, remove), new(companion.Id, sleOn)]);
                        check(plan.Skipped.Contains(news.Name) && plan.Changes is [{ Before.Address: var changed }] && changed == landing,
                            "Drift " + route + ": the same-choice row whose value drifted is reviewed beside the refused pick");
                        Apply(drift, plan);
                    }
                    check(TweakRead.SameValue(Now(drift, landing), Dword(1) with { Name = "SoftLandingEnabled" }) && TweakRead.SameValue(Now(drift, address), Dword(0)),
                        "Drift " + route + ": applying puts SoftLandingEnabled back to 1 and leaves the refused value alone");
                }
            }),
            ("shape", () =>
            {
                var shape = Seed("shape", 0);
                Apply(shape, shape.Engine.Preview("my-settings", [new(news.Id, off), new("extra", "on")]));
                shape.WriteRefused = (target, _) => target == address;
                plan = shape.Engine.Preview("my-settings", [new(news.Id, remove)]);
                check(plan.Skipped.Contains(news.Name) && plan.Selections.Length == 0 && plan.Kept.Contains(news.Id) && plan.Changes is [{ Before.Address: var changed, After: null }] && changed == other,
                    "When the only requested choice is refused, the dropped row's safe release is still planned and the refused setting keeps its claim");
                Apply(shape, plan);
                check(Now(shape, other) is null && TweakRead.SameValue(Now(shape, address), Dword(0)) && shape.Windows.ReadState()!.Profiles.Single().Selections.SequenceEqual(new[] { new TweakSelection(news.Id, off) }),
                    "Applying it releases the dropped row and leaves the refused setting held as it was");
                return Task.CompletedTask;
            }),
        ];
        foreach (var (_, run) in scenarios) await run();
    }
}
