using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ProfileNameChecks
{
    const string Own = "Windows settings", BuiltIn = "my-settings";

    public static async Task Run(string root, TweakCatalog catalog, Action<bool, string> check)
    {
        async Task<(Fixture Fixture, WindowsTweaksViewModel Model)> Open(string name, params (string Profile, string Setting)[] active)
        {
            var fixture = new Fixture(Path.Combine(root, "profile-names-" + name), catalog) { Missing = false };
            foreach (var (profile, setting) in active)
            {
                var file = Path.Combine(root, "profile-names-" + name, "plan.json"); OperationFiles.Write(file, fixture.Engine.Preview(profile, [new(setting, "on")]));
                using (DataGeneration.BeginChange()) fixture.Engine.Apply(file, OperationFiles.HashFile(file));
            }
            App.Operations = fixture; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
            return (fixture, model);
        }
        static string Names(WindowsTweaksViewModel model) => string.Join(", ", model.Profiles.Select(profile => profile + " = " + profile.Id).Order(StringComparer.Ordinal));
        static string Active(Fixture fixture) => string.Join(", ", fixture.Engine.Detect().State!.Profiles.Select(profile => profile.Id + " " + string.Join("+", profile.Selections.Select(item => item.SettingId + ":" + item.OptionId))).Order(StringComparer.Ordinal));
        static void Pick(WindowsTweaksViewModel model, string setting, string option) { var row = model.Rows.Single(item => item.Id == setting); row.Selected = row.Choices.Single(choice => choice.Id == option); }

        foreach (var id in new[] { Own, BuiltIn })
        {
            var (fixture, model) = await Open("both-" + id.Length, (BuiltIn, "first"), (Own, "second"), ("Other", "second"));
            check(Names(model) == "Other = Other, Windows settings = Windows settings, my-settings = my-settings" && model.ProfileId == BuiltIn && model.ProfileName == BuiltIn,
                "The built-in profile shows as my-settings beside a saved profile called Windows settings: " + Names(model) + "; " + model.ProfileName);
            model.SelectedProfile = model.Profiles.Single(profile => profile.Id == "Other"); model.ProfileName = Own;
            check(model.ProfileId == Own && model.ProfileName == Own, "Typing Windows settings from another profile means the saved profile with that name: " + model.ProfileId);
            Pick(model, "first", "off"); await model.ReviewCommand.ExecuteAsync(null);
            check(model.Detail.Contains("\"my-settings\" profile"), "A clash names the built-in profile my-settings while another one is called Windows settings: " + model.Detail);
            Pick(model, "first", "on"); Pick(model, "second", "on");
            await model.ReviewCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
            var saved = string.Join(", ", fixture.Choices.Read().Profiles.Select(profile => profile.Id));
            check(Active(fixture) == "Other second:on, Windows settings first:on+second:on, my-settings first:on" && saved == Own, "Saving under Windows settings leaves the built-in profile alone: " + Active(fixture) + "; choices for " + saved + "; " + model.Status + " " + model.Detail);
            model.SelectedProfile = model.Profiles.Single(profile => profile.Id == id);
            await model.ReviewRestoreCommand.ExecuteAsync(null); model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
            check(!Active(fixture).Contains(id) && Active(fixture).Contains(id == Own ? BuiltIn : Own), "Undoing " + id + " removes that profile only: " + Active(fixture) + "; " + model.Status + " " + model.Detail);
            if (id == Own) check(Names(model) == "Other = Other, my-settings = my-settings" && model.ProfileId == Own && model.ProfileName == Own, "While Undo still lists the removed profile, Windows settings never means the built-in one: " + Names(model) + "; " + model.ProfileId);
        }

        var (choices, listed) = await Open("choices", (BuiltIn, "first"));
        check(Names(listed) == "Windows settings = my-settings", "Without such a profile the built-in one is called Windows settings: " + Names(listed));
        listed.ProfileName = "Other"; listed.ProfileName = Own + " ";
        check(listed.ProfileId == BuiltIn, "Without such a profile the typed name means the built-in one, also with a space after it: " + listed.ProfileId);
        foreach (var (name, id) in new[] { ("my-settings-2", "my-settings-2"), ("Windows settings-2", "Windows settings-2"), ("my-settings", BuiltIn), (Own, BuiltIn) })
        {
            foreach (var pasted in new[] { false, true })
            {
                listed.ProfileName = ""; var box = "";
                foreach (var next in pasted ? [name] : name.Select(letter => letter.ToString())) { listed.ProfileName = box + next; box = listed.ProfileName; }
                check(box == name && listed.ProfileId == id, (pasted ? "Pasting " : "Typing ") + name + " leaves the box as entered: " + box + " for " + listed.ProfileId);
            }
            Pick(listed, "first", "on"); await listed.ReviewCommand.ExecuteAsync(null);
            check(listed.HasReview && listed.ProfileId == id && listed.ProfileName == (id == BuiltIn ? Own : name), "The review keeps the entered name: " + listed.ProfileName + " for " + listed.ProfileId + "; " + listed.Status);
        }
        listed.ProfileName = "my-settings-2"; Pick(listed, "first", "on"); await listed.ReviewCommand.ExecuteAsync(null); listed.Approved = true; await listed.ApplyCommand.ExecuteAsync(null);
        check(Active(choices) == "my-settings first:on, my-settings-2 first:on" && choices.Choices.Read().Profiles.Single().Id == "my-settings-2" && listed.ProfileName == "my-settings-2", "The entered name is the one that gets saved: " + Active(choices) + "; " + listed.ProfileName + "; " + listed.Status + " " + listed.Detail);
        await listed.ReviewRestoreCommand.ExecuteAsync(null); listed.Approved = true; await listed.ApplyCommand.ExecuteAsync(null);
        listed.ProfileName = "Other"; Pick(listed, "first", "off"); await listed.ReviewCommand.ExecuteAsync(null);
        check(listed.Detail.Contains("\"Windows settings\" profile") && !listed.Detail.Contains(BuiltIn), "A clash names the built-in profile the way the list does: " + listed.Detail);
        choices.Choices.Save(choices.Catalog, Own, [new("second", "on")], null); await listed.RefreshCommand.ExecuteAsync(null);
        check(Names(listed) == "Windows settings · saved choices = Windows settings, my-settings = my-settings", "A profile that only has saved choices keeps its name too: " + Names(listed));

        static string Saved(Fixture fixture, string id) => string.Join("+", (fixture.Choices.Read().Profiles.SingleOrDefault(profile => profile.Id == id)?.Selections ?? []).Select(item => item.SettingId + ":" + item.OptionId));
        foreach (var (read, set) in new (string, Action<Fixture, Func<Task>?>)[] { ("recovery", (fixture, wait) => fixture.FailRead = wait is not null), ("choices", (fixture, wait) => fixture.BeforeChoices = wait) })
        {
            var (fixture, _) = await Open("failed-" + read, (BuiltIn, "first"), (Own, "second"));
            fixture.Choices.Save(catalog, Own, [new("second", "on")], fixture.Choices.Save(catalog, BuiltIn, [new("first", "on")], null).Revision);
            set(fixture, () => throw new IOException("Controlled read failure"));
            var failed = Fixture.OpenPage(); await failed.RefreshCommand.ExecuteAsync(null);
            check(failed.Status.StartsWith("Couldn't load", StringComparison.Ordinal) && failed.ProfileId == BuiltIn && failed.ProfileName == BuiltIn, "Without the " + read + " the built-in profile shows as my-settings: " + failed.ProfileName + " for " + failed.ProfileId + "; " + failed.Status);
            set(fixture, null); failed.ProfileName = Own; Pick(failed, "second", "off");
            await failed.ReviewCommand.ExecuteAsync(null); failed.Approved = true; await failed.ApplyCommand.ExecuteAsync(null);
            check(Saved(fixture, Own).Contains("second:off") && Saved(fixture, BuiltIn) == "first:on" && Active(fixture).Contains("my-settings first:on"),
                "A pick saved under Windows settings after the " + read + " couldn't be read lands in that profile: Windows settings " + Saved(fixture, Own) + ", my-settings " + Saved(fixture, BuiltIn) + "; " + Active(fixture) + "; " + failed.Status + " " + failed.Detail);
        }

        foreach (var own in new[] { true, false })
        {
            foreach (var fails in new[] { true, false })
            {
                var (fixture, _) = await Open("typed-" + own + fails, own ? [(BuiltIn, "first"), (Own, "second")] : [(BuiltIn, "first")]);
                foreach (var typed in new[] { "", Own, BuiltIn })
                {
                    var gate = new TaskCompletionSource();
                    fixture.BeforeChoices = async () => { await gate.Task; if (fails) throw new IOException("Controlled read failure"); };
                    var model = Fixture.OpenPage(); var load = model.RefreshCommand.ExecuteAsync(null);
                    if (typed.Length > 0) { model.ProfileName = "W"; model.ProfileName = typed; }
                    gate.SetResult(); await load;
                    var name = typed.Length > 0 ? typed : own || fails ? BuiltIn : Own; var id = typed == Own && (own || fails) ? Own : BuiltIn;
                    check(model.ProfileName == name && model.ProfileId == id, "The name box after " + (typed.Length > 0 ? "typing " + typed + " during " : "") + "a load that " + (fails ? "fails" : "ends") + (own ? " with" : " without") + " a profile called Windows settings: " + model.ProfileName + " for " + model.ProfileId);
                }
            }
        }

        var (_, page) = await Open("cleared", (BuiltIn, "first"), ("Other", "second"));
        page.ShowAdvanced = true; page.SelectedProfile = page.Profiles.Single(profile => profile.Id == "Other");
        page.ProfileName = "Another";
        check(page.SelectedProfile is null, "Typing another name leaves the profile list without a choice");
        page.SelectedProfile = page.Profiles.Single(profile => profile.Id == "Other");
        check(page.ProfileId == "Other" && page.ProfileName == "Other", "Picking the same profile again after typing another name loads it: " + page.ProfileName);
        page.ProfileName = "";
        await page.RefreshCommand.ExecuteAsync(null);
        check(page.ProfileName == "" && page.ProfileId == "" && !page.CanReview, "A refresh leaves an emptied name box empty: " + page.ProfileName);
        page.ShowAdvanced = false;
        check(page.ProfileId == "Other", "Turning Show advanced off brings the loaded profile's name back: " + page.ProfileId);
    }
}
