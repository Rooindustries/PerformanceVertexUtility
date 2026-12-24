using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class SectionChecks
{
    private static readonly System.Text.RegularExpressions.Regex DeveloperWords = new(@"\b(verified|unverified|polarity|token|enum|ADMX|CSP|DWORD|REG_SZ|semantic|effective|captured|reviewed|owned|override|registry|matched policy|applies to this|live refresh|source)\b|\\", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    private static readonly System.Text.RegularExpressions.Regex MinimumEdge = new(@"Edge versions: \u2265 (\d+)");
    private static readonly (string Fact, string Words)[] Facts =
    [
        ("Pro, Enterprise, Education or IoT Enterprise", "only on the Pro, Enterprise, IoT Enterprise and Education editions."),
        ("Enterprise, Education and IoT Enterprise; not Pro/Home", "Only Enterprise, IoT Enterprise and Education editions"),
        ("Windows 11 21H2 or later", "Needs Windows 11."),
        ("personal Microsoft account", "personal Microsoft account."),
        ("parent policy", "Another policy may have to be on too."),
        ("Office version and license", "Needs a supported Office version and license."),
        ("already-open handles are unaffected", "already"),
        ("tamper protection also applies", "Tamper protection can block it too."),
        ("Requires supported OS", "Windows, the display, the graphics driver and the game must support it."),
        ("per-app exceptions also affect", "a choice made for a single app still counts."),
        ("Either one alone ran without crashing", "Either one alone ran without crashing."),
        ("not whether files are accessed or indexed", "Files still open and show up in search either way."),
        ("Windows 11.", "Needs Windows 11."),
        ("not an exact restore of the previous policy", "doesn't bring back an earlier delay."),
        ("Do not treat the deleted value as zero", "doesn't turn it off and doesn't bring back an earlier choice."),
        ("Defender for Endpoint", "Defender for Endpoint"),
        ("in our testing (the graphics driver reset)", "In our testing with both, the graphics driver reset"),
        ("Existing Explorer windows may need to be reopened", "already open may need reopening."),
        ("Restore removes an app-created folder only when", "undo removes it only if it is still empty and unchanged."),
    ];
    private static void CheckTexts(WindowsTweaksViewModel model, Action<bool, string> check)
    {
        var rows = model.Rows.ToArray();
        var technical = rows.Where(row => DeveloperWords.IsMatch(row.Help + " " + row.Refresh)).Select(row => row.Id + ": " + row.Help + " " + row.Refresh).ToArray();
        check(technical.Length == 0, "No text behind the details button reads like a developer note: " + technical.Length + " " + string.Join(" | ", technical.Take(3)));
        var paths = rows.Where(row => row.Name.Contains('\\')).Select(row => row.Name).ToArray();
        var repeated = rows.GroupBy(row => row.Name, StringComparer.OrdinalIgnoreCase).Where(group => group.Count() > 1).Select(group => group.Key).ToArray();
        check(paths.Length == 0 && repeated.Length == 0, "Every setting has its own name without a registry path: " + string.Join(" | ", paths.Take(3).Concat(repeated.Take(3))));
        check(rows.Where(row => row.Definition.Options.Any(option => option.Changes.Length > 0)).All(row => row.Location.Contains('\\')), "Every registry setting still shows its path in the details");
        var warned = rows.Where(row => row.Help.EndsWith("Not tested by Roo Industries. Check the value before you apply it.", StringComparison.Ordinal)).Select(row => row.Id).ToHashSet();
        var partly = rows.Where(row => row.Help.EndsWith("We haven't confirmed what the value itself does, so check it before you apply it.", StringComparison.Ordinal)).Select(row => row.Id).Order(StringComparer.Ordinal).ToArray();
        check(partly.SequenceEqual(["windows.afc9a1a923dc6c65", "windows.b3ed2a21f895b89b"]) && !rows.Any(row => row.Help.Contains("our testing", StringComparison.Ordinal) && row.Help.Contains("Not tested", StringComparison.Ordinal)),
            "A setting we partly tested says which part, and never that it is not tested: " + string.Join(", ", partly));
        var untested = rows.Where(row => row.Definition.Description.Contains("Value meanings have not been verified", StringComparison.Ordinal)).Select(row => row.Id).Except(partly).ToHashSet();
        check(untested.Count > 0 && warned.SetEquals(untested), "Exactly the untested settings show the caution: missing " + string.Join(", ", untested.Except(warned)) + " | extra " + string.Join(", ", warned.Except(untested)));
        check(rows.Single(row => row.Id == "windows.14ff050f1e4e53b5").Help.EndsWith("It doesn't guarantee a faster timer in games.", StringComparison.Ordinal), "The timer request says what it can't guarantee");
        const string rule = "A rule made for a single app still counts.";
        var policies = rows.Where(row => row.Help.Length > 0 && !row.Presentation.Untested && row.Definition.Options.SelectMany(option => option.Changes).Any(change => change.Address.ValueName?.StartsWith("LetApps", StringComparison.Ordinal) == true)).Select(row => row.Id).ToHashSet();
        var ruled = rows.Where(row => row.Help.Contains(rule, StringComparison.Ordinal)).Select(row => row.Id).ToHashSet();
        check(policies.Count > 0 && ruled.SetEquals(policies), "Exactly the app permission policies say a rule for a single app counts: " + string.Join(", ", ruled.Except(policies).Concat(policies.Except(ruled))));
        foreach (var (fact, words) in Facts)
        {
            var noted = rows.Where(row => row.Definition.Description.Contains(fact, StringComparison.Ordinal)).ToArray();
            var lost = noted.Where(row => !row.Help.Contains(words, StringComparison.Ordinal)).Select(row => row.Id).ToArray();
            check(noted.Length > 0 && lost.Length == 0, "Every note with \"" + fact + "\" keeps it in plain words: " + lost.Length + " " + string.Join(", ", lost.Take(3)));
        }
        var browsers = rows.Select(row => (row, Version: MinimumEdge.Match(row.Definition.Description))).Where(item => item.Version.Success).ToArray();
        var silent = browsers.Where(item => !item.row.Help.Contains("Needs Edge " + item.Version.Groups[1].Value + " or later.", StringComparison.Ordinal)).Select(item => item.row.Id).ToArray();
        check(browsers.Length > 0 && silent.Length == 0, "Every Edge setting says which version it needs: " + silent.Length + " " + string.Join(", ", silent.Take(3)));
    }

    private static void CheckTitles(WindowsTweaksViewModel model, Action<bool, string> check)
    {
        var rows = model.Rows.ToArray();
        check(rows.All(row => row.Title.Trim().Length > 0 && row.SelectionAccessibleName == row.Title), "Every setting shown has a title, and its switch is named by it");
        var repeated = rows.GroupBy(row => row.SectionId + " / " + row.Title.ToUpperInvariant()).Where(group => group.Count() > 1).Select(group => group.Key).ToArray();
        check(repeated.Length == 0, "No title repeats in its section: " + string.Join(", ", repeated));
    }
    private static void CheckEffects(WindowsTweaksViewModel model, SettingEffects effects, Action<bool, string> check)
    {
        var wrong = new[] { false, true }.SelectMany(advanced =>
        {
            model.ShowAdvanced = advanced;
            return model.Rows.SelectMany(row => row.Choices.Where(choice => choice.Id.Length > 0 && choice.Name != "Use Windows default").Select(choice =>
            {
                var option = row.Definition.Options.Single(item => item.Id == choice.Id); var title = WindowsTweakPresentation.Title(row.Presentation, row.Name, choice, false); var effect = effects.Of(row.Definition, option);
                var label = WindowsTweakPresentation.PlainChoice(choice.Name) switch { "On" or "Enabled" or "Allow" or "Allowed" or "Show" or "Shown" => true, "Off" or "Disabled" or "Block" or "Blocked" or "Hide" or "Hidden" => false, _ => (bool?)null };
                return (row.Id, Text: title + " = " + choice.Name + " (" + (effect is { } known ? known ? "turns it on" : "turns it off" : "effect not proven") + ")", Wrong: SettingEffects.Says(title) is { } says && says != effect || SettingEffects.Contradicts(title, effect, option) || label is { } named && named != effect);
            })).ToArray();
        }).Where(item => item.Wrong).Distinct().ToArray();
        check(wrong.Length == 0, "Every title and choice, simple and advanced, says what its value does, and none claims an effect the evidence doesn't prove: " + wrong.Select(item => item.Id).Distinct().Count() + " wrong" + string.Concat(wrong.Select(item => "\n" + item.Id + " " + item.Text)));
    }
    public static async Task Run(string root, string repo, Action<bool, string> check)
    {
        var catalog = OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));
        var fixture = new Fixture(Path.Combine(root, "sections"), catalog) { Missing = false };
        App.Operations = fixture; var model = new WindowsTweaksViewModel(); await model.RefreshCommand.ExecuteAsync(null);
        check(model.SelectedSection?.Id == "gaming" && model.SectionTitle == "Gaming" && model.Rows.Count > 0 && model.Rows.All(row => row.SectionId == "gaming") && model.Sections[^1].Id == "all" && model.Sections[^1].Name == "All settings",
            "The Windows page opens on Gaming and lists All settings last");
        check(model.Sections.Single(section => section.IsSelected).Id == "gaming", "Only the open category shows the selected icon");
        model.SelectedSection = model.AllSettings;
        check(model.Rows.Count == catalog.Settings.Length && model.Rows.Select(row => row.Id).Distinct().Count() == catalog.Settings.Length && model.SearchHint == "Search " + catalog.Settings.Length + " settings",
            "All catalog settings remain present exactly once under All settings, and the search box counts them");
        CheckTexts(model, check);
        model.ShowAdvanced = false;
        check(model.Rows.Count < catalog.Settings.Length && model.Rows.Count > 0 && model.SearchHint == "Search " + model.Rows.Count + " settings", "With advanced options off the search box counts only the settings the list shows: " + model.SearchHint);
        CheckTitles(model, check); CheckEffects(model, new SettingEffects(repo), check); ProtectionChecks.Run(catalog, repo, check);
        var page = File.ReadAllText(Path.Combine(repo, "docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/WindowsTweaksPage.xaml.cs"));
        var constructorStart = page.IndexOf("public WindowsTweaksPage()", StringComparison.Ordinal);
        var constructor = page[constructorStart..page.IndexOf("Loaded +=", constructorStart, StringComparison.Ordinal)];
        check(!constructor.Contains("SelectedSection", StringComparison.Ordinal), "The page does not pick another category than the one its model opens on");
        const string hypervisor = "windows.f621c6877f2af1d1";
        model.Search = "Hypervisor"; var everywhere = model.Rows.Select(row => row.Id).ToArray();
        check(model.SectionTitle == (everywhere.Length == 1 ? "1 result" : everywhere.Length + " results"), "The search heading counts the rows it lists: " + model.SectionTitle);
        check(everywhere.Contains(hypervisor), "Searching Hypervisor on first open finds the Security setting");
        model.SelectedSection = model.Sections.Single(section => section.Id == "network"); model.Category = model.Categories.First(category => category != "All groups");
        var group = model.Category; model.Search = "Hypervisor";
        check(model.Rows.Select(row => row.Id).SequenceEqual(everywhere), "Search from Network with a group chosen still matches every section: " + string.Join(", ", model.Rows.Select(row => row.Id)));
        model.Search = "  ";
        check(model.Rows.Count > 0 && model.Rows.All(row => row.SectionId == "network" && row.Topic == group), "A search of only spaces keeps the chosen section and group");
        model.Search = " Hypervisor ";
        check(model.Rows.Select(row => row.Id).SequenceEqual(everywhere), "Search ignores surrounding spaces");
        model.Search = "";
        check(model.Rows.Count > 0 && model.Rows.All(row => row.SectionId == "network" && row.Topic == group), "Clearing search returns to the chosen section and group");
        model.SelectedSection = model.AllSettings;
        foreach (var path in new[] { @"visualeffects\cursorshadow", @"Enum\USB" })
        {
            model.Search = path;
            check(model.Rows.Count > 0 && model.Rows.All(row => row.Location.Contains(path, StringComparison.OrdinalIgnoreCase)), "A search with a backslash finds settings by their registry path: " + path + " " + model.Rows.Count);
        }
        foreach (var (shown, spellings) in new[]
        {
            (@"HKEY_LOCAL_MACHINE\SOFTWARE\Policies", new[] { @"HKLM\software\policies", @"HKLM:\SOFTWARE\Policies", @"hkey_local_machine\SOFTWARE\Policies", @"Computer\HKEY_LOCAL_MACHINE\SOFTWARE\Policies", @" LocalMachine\SOFTWARE\Policies" }),
            (@"HKEY_CURRENT_USER\Software\Microsoft", new[] { @"HKCU\software\microsoft", @"HKCU:\Software\Microsoft", @"HKEY_CURRENT_USER\Software\Microsoft", @"Computer\HKEY_CURRENT_USER\Software\Microsoft", @"CurrentUser\Software\Microsoft" }),
        })
            foreach (var spelling in spellings)
            {
                model.Search = spelling;
                check(model.Rows.Count > 0 && model.Rows.All(row => row.Location.Contains(shown, StringComparison.OrdinalIgnoreCase)), "A registry path is found however it is written: " + spelling + " " + model.Rows.Count);
            }
        foreach (var hive in new[] { "HKLM", "HKCU", "HKLM:", "hkey_local_machine", "HKEY_CURRENT_USER", @"Computer\HKEY_LOCAL_MACHINE" })
        {
            model.Search = hive + "\\"; var inside = model.Rows.Select(row => row.Id).ToArray(); model.Search = hive;
            check(inside.Length > 0 && model.Rows.Select(row => row.Id).SequenceEqual(inside), "A registry root is found with and without a backslash after it: " + hive + " " + model.Rows.Count + " of " + inside.Length);
        }
        foreach (var word in new[] { "Users", "LocalMachine", "CurrentUser" })
        {
            model.Search = word;
            check(model.Rows.All(row => (row.Name + " " + row.Title + " " + row.Description + " " + row.Sources).Contains(word, StringComparison.OrdinalIgnoreCase)), "A plain word is not read as a registry root: " + word + " " + model.Rows.Count);
        }
        model.Search = "cursorshadow";
        check(model.Rows.Count == 0, "A search without a backslash leaves the registry path out: " + model.Rows.Count);
        model.Search = "";
        var seen = new HashSet<string>(); var allOptions = new Dictionary<string, string[]>();
        foreach (var section in model.Sections.SkipLast(1))
        {
            model.SelectedSection = section;
            check(model.Rows.All(row => row.SectionId == section.Id) && model.Rows.Count == catalog.Settings.Count(setting => WindowsTweakPresentation.For(setting).Section == section.Id), section.Name + " shows all of its own settings and no others");
            foreach (var row in model.Rows) { if (!seen.Add(row.Id)) throw new InvalidOperationException("A setting appears in multiple sections"); allOptions[row.Id] = row.Choices.Skip(1).Select(choice => choice.Id).ToArray(); }
        }
        check(seen.SetEquals(catalog.Settings.Select(setting => setting.Id)) && catalog.Settings.All(setting => allOptions[setting.Id].SequenceEqual(setting.Options.Where(option => option.SameAs is null).Select(option => option.Id))),
            "Section membership preserves every original setting and option identity");
        model.SelectedSection = model.Sections.Single(section => section.Id == "network");
        check(model.Rows.Any(row => row.Id == "windows.06086057572c648a") && model.Rows.Any(row => row.Id == "windows.2dbe283afcf3f9a2"),
            "Network includes traffic scheduling and usage tracking formerly filed under System and Services");
        check(model.Rows.All(row => row.Description.Length > 0 && !row.Description.Contains('\\') && !row.Description.Contains("DWORD", StringComparison.OrdinalIgnoreCase)),
            "Every network row has visible purpose copy without registry implementation text");
        var network = model.Rows.Single(row => row.Id == "windows.06086057572c648a"); network.Selected = network.Choices[1];
        model.SelectedSection = model.Sections.Single(section => section.Id == "debloat");
        var debloat = model.Rows.First(row => row.Available && row.Definition.Options[0].Changes is { Length: > 0 }); debloat.Selected = debloat.Choices[1];
        check(model.Sections.Single(section => section.Id == "network").SelectedCount == 1 && model.SelectedSection.SelectedCount == 1 && model.SelectionText == "2 changes picked",
            "Selections survive navigation and category badges distinguish selection from applied state");
        await model.ReviewCommand.ExecuteAsync(null);
        check(model.HasReview && model.Changes.Count >= 2 && model.Changes.All(change => !change.Target.Contains('\\') && !change.Target.Contains("LocalMachine", StringComparison.Ordinal)),
            "Cross-section review includes both choices while presenting scope instead of registry paths: " + model.Status + " " + model.Detail);
        model.Approved = true; model.SelectedSection = model.Sections.Single(section => section.Id == "network");
        check(model.CanApply && network.Selected.Id == network.Choices[1].Id, "Changing sections preserves an already reviewed selection");
        network.Selected = null!;
        check(model.CanApply && network.Selected.Id == network.Choices[1].Id && model.SelectionText == "2 changes picked",
            "A recycled choice control cannot clear its selection or approval through a transient null binding");
        model.FindSetting("timer");
        check(model.SelectedSection.Id == "all" && model.Rows.Any(row => row.Name.Contains("timer", StringComparison.OrdinalIgnoreCase)),
            "Existing links can still find settings across every section");
        model.Search = "camera";
        var legacy = model.Rows.Single(row => row.Id == "windows.27dceacfb5f3bad8"); legacy.Alternatives[0].OpenCommand.Execute(null);
        check(model.Rows.Count == 1 && model.Rows[0].Id == "windows.3b7506aee9968d0e" && model.SelectedSection.Id == model.Rows[0].SectionId,
            "A current-policy link selects its target section and exact existing setting");
        model.SelectedSection = model.Sections.Single(section => section.Id == "network"); model.Source = "Gaming toggles";
        check(model.Sources.Contains("Gaming toggles") && model.Rows.Count > 0 && model.Rows.All(row => row.Sources.Split(" · ").Contains("Gaming toggles")),
            "Source filters continue to work inside a section");
        check(fixture.Applies == 0 && fixture.Windows.ReadState() is null, "Navigation and review never apply settings or create a backup");
    }
}
