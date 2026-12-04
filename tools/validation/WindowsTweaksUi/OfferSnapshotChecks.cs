using System.Globalization;
using System.Text;
using System.Text.Json;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class OfferSnapshotChecks
{
    public const string PinnedPath = "tools/validation/WindowsTweaksUi/offer-snapshot.txt";
    public const string ServerInventory = "tools/validation/WindowsTweaksUi/windows-inventory-server.jsonl";
    public const string ClientInventory = "tools/validation/WindowsTweaksUi/windows-inventory-client.jsonl";
    static readonly DateTimeOffset BaseClock = new(2026, 1, 1, 0, 0, 0, TimeSpan.Zero);
    sealed class PinnedClock(DateTimeOffset now) : TimeProvider { public override DateTimeOffset GetUtcNow() => now; }
    sealed record Inputs(int Build, string Edition, bool Remote, int? Edge, int? Profile, int? Office, bool OfficeUser, bool Word16,
        bool S4, DateTimeOffset Clock);
    sealed record Seen(string Line, string[] Offered);

    public static TweakCatalog Catalog(string repo) =>
        OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));

    public static async Task Run(string root, string repo, Action<bool, string> check)
    {
        var actual = await Record(root, repo, Catalog(repo));
        var expected = File.ReadAllText(Path.Combine(repo, PinnedPath)).ReplaceLineEndings("\n");
        if (actual != expected)
            foreach (var line in Differences(expected, actual)) Console.WriteLine(line);
        check(actual == expected, "Each build, edition, product and clock offers the Windows settings listed in " + PinnedPath);
    }

    public static async Task<string> Record(string root, string repo, TweakCatalog catalog)
    {
        var owner = OperationOwner.Current();
        var top = new Inputs(catalog.CheckedThroughBuild ?? throw new InvalidDataException("The catalog names no checked build."),
            "Professional", false, 150, 150, 16, true, true, true, BaseClock);
        using var editionFile = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "backend/catalogs/windows-policy-editions.json")));
        var editions = editionFile.RootElement.GetProperty("knownEditions").EnumerateArray().Select(edition => edition.GetString()!).Prepend(top.Edition).ToArray();
        var combos = catalog.Settings.ToDictionary(row => row.Id, row => Combos(row, top, owner, editions));
        var inputs = combos.Values.SelectMany(list => list).Distinct().ToArray();
        var owners = combos.SelectMany(item => item.Value.Select(input => (input, item.Key))).ToLookup(item => item.input, item => item.Key);
        Directory.CreateDirectory(root);
        var seedPath = Path.Combine(root, "offer-seed.json");
        FileTweakStore.Create(seedPath);
        var (serverHeader, serverBuild, server) = Inventory(ServerInventory, "server");
        var (clientHeader, _, client) = Inventory(ClientInventory, "client above " + InventoryCapture.ClientBand);
        var fixtures = new Dictionary<(int, string), Fixture>();
        var seen = new Dictionary<Inputs, Dictionary<string, Seen>>();
        var effects = new Dictionary<(string, string), string>();
        try
        {
            foreach (var input in inputs) seen[input] = await Offer(input, owners[input].ToHashSet());
            var first = catalog.Settings.SelectMany(row => row.Options.Select(option =>
                (Row: row.Id, Option: option.Id, At: combos[row.Id].FirstOrDefault(input => Find(input, row.Id).Offered.Contains(option.Id)))));
            foreach (var group in first.Where(item => item.At is not null).GroupBy(item => item.At!))
            {
                var fixture = Use(group.Key);
                foreach (var item in group)
                {
                    fixture.Held = Held(fixture, group.Key);
                    effects[(item.Row, item.Option)] = Effect(fixture, item.Row, item.Option, owner.UserSid);
                }
            }
        }
        finally
        {
            TweakEngine.Clock = TimeProvider.System;
            foreach (var fixture in fixtures.Values) fixture.Held = null;
        }
        var output = new List<string>
        {
            "== offer · " + catalog.Settings.Length + " rows · " + combos.Values.Sum(list => list.Count) + " combinations · "
                + inputs.Length + " input sets",
            "inventory server · " + serverHeader + " · read by Server editions other than ServerRdsh, which is a client edition, and borrowed by Server editions"
                + " at any other build, which say so on each row's inputs line",
            "inventory client above " + InventoryCapture.ClientBand + " · " + clientHeader + " · read by client editions above build " + InventoryCapture.ClientBand
                + " and borrowed by client editions at or below it, which say so on each row's inputs line",
            "editions · each row gets one known edition per group its edition lists and inventories split apart, and an edition ending in *"
                + " stands for any other edition ID that starts that way",
            "base · build " + top.Build + " · edition " + top.Edition + " · local session · Edge " + top.Edge + " · Edge profile " + top.Profile
                + " · Office " + top.Office + " with user settings · Word Office16 path · hibernation with S4 · clock " + Stamp(top.Clock)
                + " · " + Source(top, serverBuild),
        };
        foreach (var row in catalog.Settings.OrderBy(row => row.Id, StringComparer.Ordinal))
        {
            var list = combos[row.Id];
            output.Add("== " + row.Id + " · " + row.Name + " · " + list.Count + " combinations");
            output.Add("inputs · " + Dimensions(list, serverBuild));
            var baseline = Find(top, row.Id).Line;
            output.Add("base | " + baseline);
            output.AddRange(list.Skip(1).Where(input => Find(input, row.Id).Line != baseline)
                .Select(input => Label(input, top) + " | " + Find(input, row.Id).Line));
            output.AddRange(row.Options.Select(option => "effect " + option.Name + " (" + option.Id + ") | "
                + effects.GetValueOrDefault((row.Id, option.Id), "never offered")));
        }
        return (string.Join("\n", output) + "\n").ReplaceLineEndings("\n");

        (string, int, byte[]) Inventory(string relative, string band)
        {
            var path = Path.Combine(repo, relative);
            var header = JsonDocument.Parse(File.ReadLines(path).First()).RootElement;
            if (header.GetProperty("band").GetString() != band) throw new InvalidDataException(relative + " is not the " + band + " inventory.");
            var build = header.GetProperty("build").GetString()!;
            return (header.GetProperty("edition").GetString() + " · build " + build, int.Parse(build.Split('.')[0], CultureInfo.InvariantCulture),
                JsonSerializer.SerializeToUtf8Bytes(CatalogSeed.Seed(OperationFiles.Read<TweakFixture>(seedPath), catalog, values: false, path),
                    OperationFiles.Json));
        }
        Seen Find(Inputs input, string id) => seen[input].GetValueOrDefault(id) ?? new("not listed", []);
        Fixture Use(Inputs input)
        {
            if (!fixtures.TryGetValue((input.Build, input.Edition), out var fixture))
                fixtures[(input.Build, input.Edition)] = fixture =
                    new Fixture(Path.Combine(root, "offer-" + fixtures.Count), catalog, input.Build, input.Edition) { Missing = false };
            fixture.Held = Held(fixture, input);
            TweakEngine.Clock = new PinnedClock(input.Clock);
            return fixture;
        }
        TweakFixture Held(Fixture fixture, Inputs input)
        {
            var data = JsonSerializer.Deserialize<TweakFixture>(InventoryCapture.Server(input.Edition) ? server : client, OperationFiles.Json)!;
            return data with
            {
                Context = fixture.Windows.Context, RemoteSession = input.Remote, EdgeMajor = input.Edge, EdgeProfileMajor = input.Profile,
                OfficeMajor = input.Office, OfficeUserSettings = input.OfficeUser, Office16 = input.Word16,
                Controls = data.Controls.ToDictionary(item => item.Key, item => item.Value.Address.Kind == "hibernation"
                    ? item.Value with { Binding = "power-capabilities:s4=" + input.S4 } : item.Value),
            };
        }
        async Task<Dictionary<string, Seen>> Offer(Inputs input, HashSet<string> rows)
        {
            App.Operations = Use(input);
            var model = new WindowsTweaksViewModel();
            await model.RefreshCommand.ExecuteAsync(null);
            model.ShowAdvanced = false;
            var basic = model.Rows.ToArray().ToDictionary(row => row.Id, row => rows.Contains(row.Id) ? Toggle(row) : null);
            model.ShowAdvanced = true;
            return model.Rows.Where(row => rows.Contains(row.Id)).ToArray().ToDictionary(row => row.Id, row => new Seen(
                Line(row, basic.ContainsKey(row.Id), basic.GetValueOrDefault(row.Id), Toggle(row)),
                row.PickerChoices.Where(choice => row.CanApplyChoice(choice.Id)).Select(choice => choice.Id).ToArray()));
        }
    }

    static List<Inputs> Combos(TweakDefinition row, Inputs top, OperationOwner owner, string[] known)
    {
        var gates = row.Options.SelectMany(option => option.Availability ?? []).ToArray();
        var builds = new SortedSet<int> { top.Build + 1 };
        foreach (var (minimum, maximum) in gates.Select(gate => (gate.MinimumBuild, gate.MaximumBuild)).Prepend((row.MinimumBuild, row.MaximumBuild)))
        {
            builds.Add(minimum - 1); builds.Add(minimum);
            if (maximum is { } last) { builds.Add(last); builds.Add(last + 1); }
        }
        string[][] lists = [row.Editions, .. gates.Select(gate => gate.Editions)];
        var editions = known.Concat(lists.SelectMany(list => list)).Concat(["*", "Server*"])
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .GroupBy(edition => string.Concat(lists.Select(list => TweakEngine.WindowsRange(0, null, list, new(owner, "", 0, edition)) ? '1' : '0'))
                + (InventoryCapture.Server(edition) ? 's' : 'c'))
            .Select(group => group.First()).ToArray();
        var requirements = (row.Requirements ?? []).Concat(gates.SelectMany(gate => gate.Requirements ?? [])).ToArray();
        int?[] Versions(int? current, string kind) => requirements.Select(text => text.Split(':'))
            .Where(parts => parts.Length == 3 && parts[0] == kind)
            .SelectMany(parts => int.TryParse(parts[1], out var low) && int.TryParse(parts[2], out var high)
                ? new int?[] { null, low - 1, low, high, high + 1 } : [null])
            .Concat(kind == "edge" && requirements.Contains("legacy-edge") ? new int?[] { null, 76, 77 } : []).Prepend(current).Distinct().ToArray();
        var office = requirements.Contains("office") || row.Options.SelectMany(option => option.Changes)
            .Any(change => change.Address.KeyPath.Contains("{office-major-version}", StringComparison.Ordinal));
        (int? Major, bool User)[] offices = office ? [(top.Office, true), (top.Office, false), (15, true), (null, true)] : [(top.Office, true)];
        bool[] words = requirements.Contains("office16") ? [true, false] : [true];
        bool[] remotes = requirements.Contains("local-session") ? [false, true] : [false];
        bool[] s4 = row.Options.SelectMany(option => option.Controls ?? []).Any(control => control.Address.Kind == "hibernation")
            ? [true, false] : [true];
        var clocks = row.Options.Select(option => option.ValidUntilUtc).OfType<DateTime>()
            .Select(until => new DateTimeOffset(until.Kind == DateTimeKind.Local
                ? until.ToUniversalTime() : DateTime.SpecifyKind(until, DateTimeKind.Utc)))
            .SelectMany(until => new[] { until.AddTicks(-1), until }).Prepend(top.Clock).Distinct().ToArray();
        return (from build in builds.Where(build => build > 0).Prepend(top.Build).Distinct()
                from edition in editions
                from edge in Versions(top.Edge, "edge")
                from profile in Versions(top.Profile, "edge-profile")
                from remote in remotes
                from item in offices
                from word in words
                from capable in s4
                from clock in clocks
                select new Inputs(build, edition, remote, edge, profile, item.Major, item.User, word, capable, clock)).ToList();
    }

    static string? Toggle(WindowsTweakRow row)
    {
        if (!row.HasToggle) return null;
        var on = row.ToggleOn;
        row.ToggleOn = !on;
        var text = "toggle " + (on ? "off" : "on") + " → " + (row.Selected.Id.Length == 0 ? "no change" : Name(row, row.Selected))
            + (row.ChoiceStatus.Length == 0 ? "" : " (" + row.ChoiceStatus + ")");
        row.Selected = row.Choices[0];
        if (row.HasPendingChange || row.ToggleOn != on)
            throw new InvalidOperationException("The toggle did not return to its loaded state: " + row.Id);
        return text;
    }

    static string Name(WindowsTweakRow row, TweakChoice choice) =>
        row.ActionChoices.Count(other => other.Name == choice.Name) > 1 ? choice.Name + " (" + choice.Id + ")" : choice.Name;

    static string Line(WindowsTweakRow row, bool basic, string? basicToggle, string? advancedToggle)
    {
        var picker = string.Join(" · ", row.PickerChoices
            .Select(choice => Name(row, choice) + (row.CanApplyChoice(choice.Id) ? "" : " (save for later)")));
        var state = row.UnavailableHere ? "not available here" : row.CouldNotCheck ? "could not check" : picker.Length == 0 ? "no choice" : picker;
        return (basic ? "basic" : "advanced") + " | " + state + (basicToggle is null ? "" : " | basic " + basicToggle)
            + (advancedToggle is null ? "" : " | advanced " + advancedToggle);
    }

    static string Effect(Fixture fixture, string row, string option, string sid)
    {
        TweakPlan plan;
        try { plan = fixture.Engine.Preview("offer", [new(row, option)]); }
        catch (Exception error) { return "preview refused: " + error.Message; }
        var profile = plan.Profiles.SingleOrDefault(item => item.Id == "offer");
        var registry = (profile?.Claims ?? []).Select(claim => claim.Target.Address.Hive + (claim.Target.Address.View == "Registry32" ? " 32-bit" : "") + "\\"
            + claim.Target.Address.KeyPath + "\\" + claim.Target.Address.ValueName + " = " + Value(claim.Desired)
            + (claim.Token is { } token ? " token " + token.Name + "=" + (token.Value ?? "removed") : "")
            + (claim.Bits is { } bits ? $" bits {bits.Mask:x}={bits.Value:x} absent {bits.AbsentDefault:x}" : ""));
        var controls = (profile?.Controls ?? []).Select(claim => claim.Target.Address.Kind + " " + claim.Target.Address.Target + " "
            + claim.Target.Address.Property + " = " + claim.Desired.GetRawText() + (claim.Patch ? " patch" : ""));
        var text = string.Join(" · ", registry.Concat(controls));
        return text.Length == 0 ? "no change" : text.Replace(sid, "{user-sid}", StringComparison.OrdinalIgnoreCase);
    }

    static string Value(RegistryValueData? value) => value switch
    {
        null => "removed",
        { Type: 4, Bytes.Length: 4 } => "dword " + BitConverter.ToUInt32(value.Bytes),
        { Type: 11, Bytes.Length: 8 } => "qword " + BitConverter.ToUInt64(value.Bytes),
        { Type: 1 or 2 } => (value.Type == 2 ? "expand " : "") + "\"" + Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0') + "\"",
        { Type: 7 } => "multi \"" + string.Join("\" \"", Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0').Split('\0')) + "\"",
        _ => "type " + value.Type + " " + Convert.ToHexString(value.Bytes),
    };

    static string Dimensions(List<Inputs> list, int serverBuild)
    {
        string Values<T>(Func<Inputs, T> pick, Func<T, string> text) => string.Join(" ", list.Select(pick).Distinct().Select(text));
        return string.Join(" · ",
            "builds " + string.Join(" ", list.Select(input => input.Build).Distinct().Order()),
            "editions " + Values(input => input.Edition, edition => edition),
            "Edge " + Values(input => input.Edge, edge => edge?.ToString(CultureInfo.InvariantCulture) ?? "none"),
            "Edge profile " + Values(input => input.Profile, profile => profile?.ToString(CultureInfo.InvariantCulture) ?? "none"),
            "sessions " + Values(input => input.Remote, remote => remote ? "remote" : "local"),
            "Office " + Values(input => (input.Office, input.OfficeUser), office => (office.Office?.ToString(CultureInfo.InvariantCulture) ?? "none")
                + (office.OfficeUser ? "" : "-without-user-settings")),
            "Word Office16 path " + Values(input => input.Word16, word => word ? "yes" : "no"),
            "S4 " + Values(input => input.S4, capable => capable ? "yes" : "no"),
            "clocks " + Values(input => input.Clock, Stamp),
            "inventories " + string.Join(", ", list.Select(input => Source(input, serverBuild)).Distinct()));
    }

    static string Label(Inputs input, Inputs top)
    {
        var parts = new List<string>();
        if (input.Build != top.Build) parts.Add("build " + input.Build);
        if (input.Edition != top.Edition) parts.Add("edition " + input.Edition);
        if (input.Remote) parts.Add("remote session");
        if (input.Edge != top.Edge) parts.Add(input.Edge is { } edge ? "Edge " + edge : "no Edge");
        if (input.Profile != top.Profile) parts.Add(input.Profile is { } profile ? "Edge profile " + profile : "no Edge profile");
        if (input.Office != top.Office) parts.Add(input.Office is { } office ? "Office " + office : "no Office");
        if (!input.OfficeUser) parts.Add("no Office user settings");
        if (!input.Word16) parts.Add("no Word Office16 path");
        if (!input.S4) parts.Add("hibernation without S4");
        if (input.Clock != top.Clock) parts.Add("clock " + Stamp(input.Clock));
        return string.Join(" · ", parts);
    }

    static string Source(Inputs input, int serverBuild) => InventoryCapture.Server(input.Edition)
        ? input.Build == serverBuild ? "server" : "server borrowed for build " + input.Build
        : input.Build > InventoryCapture.ClientBand ? "client above " + InventoryCapture.ClientBand
        : "client above " + InventoryCapture.ClientBand + " borrowed for build " + input.Build;

    static string Stamp(DateTimeOffset value) => value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", CultureInfo.InvariantCulture);

    static IEnumerable<string> Differences(string expected, string actual)
    {
        var was = expected.Split('\n');
        var now = actual.Split('\n');
        var start = 0;
        while (start < was.Length && start < now.Length && was[start] == now[start]) start++;
        var end = 0;
        while (end < was.Length - start && end < now.Length - start && was[^(end + 1)] == now[^(end + 1)]) end++;
        yield return "First difference at line " + (start + 1) + " under " + (was.Take(start).LastOrDefault(line => line.StartsWith("== ", StringComparison.Ordinal)) ?? "the top");
        foreach (var line in was[start..^end].Take(30)) yield return "- " + line;
        foreach (var line in now[start..^end].Take(30)) yield return "+ " + line;
    }
}
