using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ReviewLabelChecks
{
    const string DynamicTicks = "windows.487406904cd4e971", Hypervisor = "windows.f621c6877f2af1d1", Sehop = "windows.ff7c1955e9c48cfa", Cfg = "windows.6eec44b714e4d017";
    const string BottomUp = "windows.eebc9f3fde48834c", Ipv6 = "windows.150b88b3d0534e99", DevicePower = "windows.16775bf1b44a5304", Logitech = "windows.71e22a554a5cb947";
    const string Defender = "windows.171a004ed11767da", NeverSend = "choice-abe3c9cd2753a893";

    public static async Task Run(string root, string repo, Action<bool, string> check)
    {
        var catalog = OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));
        var devices = Enumerable.Range(1, 40).Select(index => @"PCI\VEN_1022&DEV_14" + index.ToString("D2") + @"&SUBSYS_00000000&REV_00\3&2411E6FE&0&" + index.ToString("X2")).ToArray();
        var adapters = new[] { Guid.NewGuid().ToString("D"), Guid.NewGuid().ToString("D") };
        var fixture = Seeded(Path.Combine(root, "review-labels"), catalog, devices, adapters);
        App.Operations = fixture; var model = Fixture.OpenPage(); await model.RefreshCommand.ExecuteAsync(null);
        var picks = new Dictionary<string, string>
        {
            [DynamicTicks] = "Disabled", [Hypervisor] = "Off", [Sehop] = "Disabled", [Cfg] = "Disabled", [Ipv6] = "Disabled", [DevicePower] = "Disabled", [Logitech] = "Enabled", [Defender] = NeverSend,
        };
        var rows = picks.ToDictionary(pick => pick.Key, pick => model.Rows.Single(row => row.Id == pick.Key));
        foreach (var (id, option) in picks)
        {
            var row = rows[id];
            check(row.Available, row.Name + " can be selected in the review fixture: " + row.Detail);
            row.Selected = row.Choices.Single(choice => choice.Id == catalog.Settings.Single(setting => setting.Id == id).Options.Single(item => item.Name == option || item.Id == option).Id);
        }
        await model.ReviewCommand.ExecuteAsync(null);
        Print(model);
        check(model.HasReview && model.Changes.Count == picks.Count, "Each chosen native setting produces exactly one review line: " + model.Status + " " + model.Detail);
        foreach (var (id, row) in rows)
        {
            var lines = model.Changes.Where(change => change.Name == row.Name).ToArray();
            var expected = char.ToUpperInvariant(row.Selected.Name[0]) + row.Selected.Name[1..];
            check(lines.Length == 1 && lines[0].After == expected, row.Name + " shows the chosen value " + expected + ": " + string.Join(" | ", lines.Select(line => line.Before + " → " + line.After)));
        }
        check(model.Changes.All(change => Readable(change.Name) && Readable(change.Before) && Readable(change.After) && Readable(change.Target)),
            "Every review line is plain text without GUIDs, JSON or raw control identities");
        check(model.Changes.All(change => change.Before != change.After), "No review line repeats the same value on both sides");
        check(model.Changes.All(change => !ActionChecks.SourceDirection(change.Before) && !ActionChecks.SourceDirection(change.After)),
            "No review line shows a source tool's internal choice name, like apply or source-default");
        var bottomUp = model.Rows.Single(row => row.Id == BottomUp).Name;
        check(model.Changes.All(change => change.Name != bottomUp), "SEHOP and Control Flow Guard are never labelled as another mitigation");
        var line = model.Changes.Single(change => change.Name == rows[DynamicTicks].Name);
        check(line.Before == "Not set" && line.After == "Disabled", "Dynamic timer ticks shows Not set → Disabled when Disabled is chosen");
        line = model.Changes.Single(change => change.Name == rows[Hypervisor].Name);
        check(line.Before == "Automatic" && line.After == "Off", "Windows hypervisor shows Automatic → Off instead of numbers");
        line = model.Changes.Single(change => change.Name == rows[Ipv6].Name);
        check(line.Before == "Enabled" && line.After == "Disabled", "IPv6 on resolved adapters shows its setting name and Enabled → Disabled");
        line = model.Changes.Single(change => change.Name == rows[DevicePower].Name);
        check(line.Before == "Enabled" && line.After == "Disabled", "Device power saving summarizes every device as Enabled → Disabled");
        line = model.Changes.Single(change => change.Name == rows[Defender].Name);
        check(line.Before == "Windows default" && line.After == "Never send samples", "Defender sample submission shows Windows default → Never send samples: " + line.Before + " → " + line.After);

        model.Approved = true; await model.ApplyCommand.ExecuteAsync(null);
        check(fixture.Applies == 1 && model.Status == "Windows settings saved", "The reviewed native settings apply in the fixture: " + model.Status + " " + model.Detail);
        var path = Path.Combine(root, "review-labels", "windows.json");
        var current = OperationFiles.Read<TweakFixture>(path);
        var blocker = new ControlAddress("download-blocker", "logitech-downloads", "blocked");
        current.Controls[blocker.Key] = current.Controls[blocker.Key] with { Value = ControlValues.From(false), LostLease = true };
        OperationFiles.Write(path, current);
        var undo = fixture.Engine.Preview(model.ProfileId, []);
        check(undo.Controls?.Changes.Any(change => ControlValues.Equal(change.Before.Value, change.After)) == true, "The undo plan contains a value-preserving lease release");
        await model.RefreshCommand.ExecuteAsync(null);
        await model.ReviewRestoreCommand.ExecuteAsync(null);
        Print(model);
        var refresh = model.Changes.Where(change => change.Name == rows[Logitech].Name).ToArray();
        check(refresh.Length == 1 && refresh[0].After == WindowsTweaksViewModel.OwnershipRefresh && refresh[0].Before == "Allowed",
            "A same-value lease release is listed as re-taking ownership instead of being hidden: " + string.Join(" | ", refresh.Select(change => change.Before + " → " + change.After)));
        check(model.HasReview && model.Changes.Count > 0 && model.Changes.All(change => change.Before != change.After),
            "The undo review never shows a value changing to itself, like Disabled → Disabled: " + string.Join(" | ", model.Changes.Select(change => change.Name + ": " + change.Before + " → " + change.After)));
        check(model.Changes.All(change => Readable(change.Name) && Readable(change.Before) && Readable(change.After) && Readable(change.Target)
            && !ActionChecks.SourceDirection(change.Before) && !ActionChecks.SourceDirection(change.After)), "Every undo review line is plain text");
        string Undo(string id) { var found = model.Changes.SingleOrDefault(change => change.Name == rows[id].Name); return found is null ? "missing" : found.Before + " → " + found.After; }
        check(Undo(DynamicTicks) == "Disabled → Not set" && Undo(Hypervisor) == "Off → Automatic" && Undo(Ipv6) == "Disabled → Enabled" && Undo(Sehop) == "Off → Windows default" && Undo(DevicePower) == "Disabled → Enabled"
            && Undo(Defender) == "Never send samples → Windows default",
            "Undo lines show the applied choice going back to the original value: " + string.Join(" | ", new[] { DynamicTicks, Hypervisor, Ipv6, Sehop, DevicePower, Defender }.Select(Undo)));

        var timerFixture = new Fixture(Path.Combine(root, "review-labels-timer"), catalog) { Missing = false };
        var timerPath = Path.Combine(root, "review-labels-timer", "windows.json");
        var timerState = OperationFiles.Read<TweakFixture>(timerPath);
        foreach (var address in new ControlAddress[] { new("timer-startup", "system", "enabled"), new("timer", "system", "half-millisecond") })
            timerState.Controls[address.Key] = new(address, address.Key, "fixture", ControlValues.From(false));
        OperationFiles.Write(timerPath, timerState);
        App.Operations = timerFixture; var timerModel = Fixture.OpenPage(); await timerModel.RefreshCommand.ExecuteAsync(null);
        var startup = timerModel.Rows.Single(row => row.Id == "windows.e9d78835a38cf818"); var request = timerModel.Rows.Single(row => row.Id == "windows.14ff050f1e4e53b5");
        startup.Selected = startup.Choices.Single(choice => choice.Id == "choice-88665aca77848447");
        await timerModel.ReviewCommand.ExecuteAsync(null);
        Print(timerModel);
        check(timerModel.Changes.Count == 2 && timerModel.Changes.Select(change => change.Name).Distinct().Count() == 2 && timerModel.Changes.Any(change => change.Name == startup.Name) && timerModel.Changes.Any(change => change.Name == request.Name),
            "A setting that changes two controls names each line after what it changes: " + string.Join(" | ", timerModel.Changes.Select(change => change.Name + ": " + change.Before + " → " + change.After)));

        var sampleFixture = new Fixture(Path.Combine(root, "review-labels-defender"), catalog) { Missing = false };
        var samplePath = Path.Combine(root, "review-labels-defender", "windows.json");
        var sampleState = OperationFiles.Read<TweakFixture>(samplePath);
        var consent = new ControlAddress("defender", "system", "SubmitSamplesConsent");
        sampleState.Controls[consent.Key] = new(consent, consent.Key, "fixture", ControlValues.From(3));
        OperationFiles.Write(samplePath, sampleState);
        App.Operations = sampleFixture; var sampleModel = Fixture.OpenPage(); await sampleModel.RefreshCommand.ExecuteAsync(null);
        var sampling = sampleModel.Rows.Single(row => row.Id == Defender);
        check(sampling.Current == "Send all samples automatically", "The Defender row reads a sample choice the app doesn't offer in words: " + sampling.Current);
        sampling.Selected = sampling.Choices.Single(choice => choice.Id == NeverSend);
        await sampleModel.ReviewCommand.ExecuteAsync(null);
        Print(sampleModel);
        check(sampleModel.Changes.Count == 1 && sampleModel.Changes[0].Before == "Send all samples automatically" && sampleModel.Changes[0].After == "Never send samples",
            "A Defender sample choice the app doesn't offer is named in words, not its number: " + string.Join(" | ", sampleModel.Changes.Select(change => change.Before + " → " + change.After)));

        const string Shadow = "windows.25ac47d176b5aaa7";
        var typedFixture = new Fixture(Path.Combine(root, "review-labels-typed"), catalog) { Missing = false };
        var typedPath = Path.Combine(root, "review-labels-typed", "windows.json");
        var typedState = OperationFiles.Read<TweakFixture>(typedPath);
        var shadow = catalog.Settings.Single(setting => setting.Id == Shadow).Options.SelectMany(option => option.Changes).First().Address;
        Store(typedState, shadow, 1, System.Text.Encoding.Unicode.GetBytes("1\0"));
        OperationFiles.Write(typedPath, typedState);
        App.Operations = typedFixture; var typedModel = Fixture.OpenPage(); await typedModel.RefreshCommand.ExecuteAsync(null);
        var typedRow = typedModel.Rows.Single(row => row.Id == Shadow);
        typedRow.Selected = typedRow.Choices.Single(choice => choice.Name == "1");
        await typedModel.ReviewCommand.ExecuteAsync(null);
        check(typedModel.Changes.Count == 1 && typedModel.Changes[0].Before == "Text \"1\"" && typedModel.Changes[0].After == "1",
            "A number stored as text reads differently from the number that replaces it: " + string.Join(" | ", typedModel.Changes));

        foreach (var (id, number) in new[] { ("windows.079018f691b27542", 0u), ("windows.079018f691b27542", 6u), ("windows.ced5e140ccf6e55d", 0u) })
        {
            var folder = "review-labels-number-" + id[^4..] + number;
            var numberFixture = new Fixture(Path.Combine(root, folder), catalog) { Missing = false };
            var numberPath = Path.Combine(root, folder, "windows.json");
            var numberState = OperationFiles.Read<TweakFixture>(numberPath);
            var threshold = catalog.Settings.Single(setting => setting.Id == id).Options.SelectMany(option => option.Changes).First().Address;
            Store(numberState, threshold, 4, BitConverter.GetBytes(number));
            OperationFiles.Write(numberPath, numberState);
            App.Operations = numberFixture; var numberModel = Fixture.OpenPage(); await numberModel.RefreshCommand.ExecuteAsync(null);
            var numberRow = numberModel.Rows.Single(row => row.Id == id);
            numberRow.Selected = numberRow.Choices.Single(choice => choice.Name == number.ToString());
            await numberModel.ReviewCommand.ExecuteAsync(null);
            check(numberModel.Changes.Count == 1 && numberModel.Changes[0].Before == number.ToString() && numberModel.Changes[0].After == "Text \"" + number + "\"",
                "A number that text replaces reads differently from that text: " + string.Join(" | ", numberModel.Changes));
        }

        var note = new ControlAddress("file-ownership", @"selected:C:\Example\notes.txt", "permissions");
        var noteFixture = new Fixture(Path.Combine(root, "review-labels-ownership"), catalog) { Missing = false, AllowOwnership = true };
        var notePath = Path.Combine(root, "review-labels-ownership", "windows.json");
        var noteState = OperationFiles.Read<TweakFixture>(notePath);
        noteState.Controls[note.Key] = new(note, note.Key, "fixture", ControlValues.From(new { owner = "S-1-5-18", group = "S-1-5-18", flags = 4, dacl = "AgAIAAAAAAA=" }));
        OperationFiles.Write(notePath, noteState);
        noteFixture.OwnershipCatalog = CustomTweaks.Merge(catalog, [new("ownership.fixture", "File ownership: notes.txt", "File permissions", "Fixture", 10240, null, ["*"], "none",
            [new("take", "Take ownership", [], Controls: [new(note, ControlValues.From(new { takeOwnership = true }))])], [new("Built-in", "selected file", "fixture")], Advanced: true)]);
        App.Operations = noteFixture; var noteModel = Fixture.OpenPage(); await noteModel.RefreshCommand.ExecuteAsync(null);
        await noteModel.ReviewOwnershipAsync(note.Target[9..]);
        Print(noteModel);
        check(noteModel.Changes.Count == 1 && noteModel.Changes[0].Name == "File ownership: notes.txt" && noteModel.Changes[0].Target == @"C:\Example\notes.txt",
            "A file ownership review line is named after the file: " + string.Join(" | ", noteModel.Changes.Select(change => change.Name + " at " + change.Target)) + " " + noteModel.Detail);
        noteModel.Approved = true; await noteModel.ApplyCommand.ExecuteAsync(null);
        await noteModel.ReviewRestoreCommand.ExecuteAsync(null);
        Print(noteModel);
        var undone = noteModel.Changes.SingleOrDefault();
        check(undone is { Name: "File ownership: notes.txt", Place: @"…\Example", Path: @"C:\Example\notes.txt" } && undone.ToString().StartsWith(@"File ownership: notes.txt, C:\Example\notes.txt: ", StringComparison.Ordinal),
            "Undoing file ownership shows the file's folder and reads out its full path: " + undone + " at " + undone?.Place + " " + noteModel.Status + " " + noteModel.Detail);
        check(noteModel.Profiles.Any(profile => profile.Name == @"File ownership: notes.txt · …\Example"), "The saved profile names the folder too: " + string.Join(", ", noteModel.Profiles));
        string[] twins = [@"C:\notes.txt", @"C:\Work\Docs\notes.txt", @"D:\Work\Docs\notes.txt", @"C:\Home\Docs\notes.txt", @"C:\Home\Docs\other.txt"];
        var folders = twins.Select(twin => WindowsTweakPresentation.Folder(twin, twins)).ToArray();
        check(folders.SequenceEqual([@"C:\", @"C:\Work\Docs", @"D:\Work\Docs", @"…\Home\Docs", @"…\Docs"]), "Files with the same name show enough of their folder to tell them apart: " + string.Join(" | ", folders));
    }

    private static void Store(TweakFixture state, RegistryAddress address, uint type, byte[] bytes)
    {
        var root = address.Hive == "CurrentUser" ? @"\REGISTRY\USER\" + state.Context.Owner.UserSid + @"\" : @"\REGISTRY\MACHINE\";
        var parts = address.KeyPath.Split('\\');
        for (var count = 1; count <= parts.Length; count++)
        {
            var key = root + string.Join('\\', parts.Take(count));
            state.Keys.TryAdd(key.ToUpperInvariant(), new(key, "fixture", []));
        }
        state.Keys[(root + address.KeyPath).ToUpperInvariant()].Values[address.ValueName!.ToUpperInvariant()] = new(address.ValueName, type, bytes);
    }

    private static void Print(WindowsTweaksViewModel model)
    {
        foreach (var change in model.Changes) Console.WriteLine("REVIEW " + change.Name + " | " + change.Before + " → " + change.After + " | " + change.Target);
    }

    private static bool Readable(string text) => text.Length is > 0 and < 200 && !text.Contains('{') && !text.Contains("interfaces:", StringComparison.OrdinalIgnoreCase) && !text.Contains('|')
        && !text.Contains(" · system · ", StringComparison.Ordinal) && !text.Contains("current · ", StringComparison.Ordinal);

    private static Fixture Seeded(string directory, TweakCatalog catalog, string[] devices, string[] adapters)
    {
        var fixture = new Fixture(directory, catalog) { Missing = false };
        var path = Path.Combine(directory, "windows.json");
        var state = OperationFiles.Read<TweakFixture>(path);
        void Put(ControlAddress address, object? value, ControlAddress? resolved = null)
        {
            var read = new TweakControlRead(resolved ?? address, (resolved ?? address).Key, "fixture", ControlValues.From(value));
            state.Controls[address.Key] = read; state.Controls[read.Address.Key] = read;
        }
        Put(new("boot-configuration", "current", "disabledynamictick"), null);
        Put(new("boot-configuration", "current", "hypervisorlaunchtype"), 1);
        state.Controls[new ControlAddress("mitigations", "system", "policy").Key] = new(new("mitigations", "system", "policy"), "mitigations:system:policy", "fixture", MitigationControl.Snapshot(null, null, null));
        Put(new("network-adapter", "primary", "ipv6-binding"), adapters.ToDictionary(adapter => adapter, _ => true), new("network-adapter", "interfaces:" + string.Join(";", adapters), "ipv6-binding"));
        Put(new("device-power", "non-network", "enabled"), devices.ToDictionary(device => device, _ => true));
        Put(new("download-blocker", "logitech-downloads", "blocked"), false);
        Put(new("defender", "system", "SubmitSamplesConsent"), 1);
        OperationFiles.Write(path, state);
        return fixture;
    }
}
