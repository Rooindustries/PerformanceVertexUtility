using System.Diagnostics;
using System.Globalization;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class OfferSnapshotChecks
{
    public const string PinnedPath = "tools/validation/WindowsTweaksUi/offer-snapshot.txt";
    const int Newest = 26200;
    static readonly int[] Bands = [Newest, 19045, 22631, 26300, 30000];
    static readonly DateTimeOffset BaseClock = new(2026, 1, 1, 0, 0, 0, TimeSpan.Zero);
    static readonly string[] WindowsEditions =
    [
        "Core", "CoreN", "CoreCountrySpecific", "CoreSingleLanguage", "Professional", "ProfessionalN",
        "ProfessionalEducation", "ProfessionalEducationN", "ProfessionalWorkstation", "ProfessionalWorkstationN",
        "Education", "EducationN", "Enterprise", "EnterpriseN", "EnterpriseG", "EnterpriseGN", "EnterpriseS",
        "EnterpriseSN", "IoTEnterprise", "IoTEnterpriseS", "ServerStandard", "ServerDatacenter", "ServerRdsh",
        "CloudEdition", "CloudEditionN",
    ];
    sealed class PinnedClock(DateTimeOffset now) : TimeProvider { public override DateTimeOffset GetUtcNow() => now; }
    sealed record Inputs(string Name, string Edition = "Professional", bool Remote = false, int? Edge = 150,
        int? Profile = 150, int? Office = 16, bool Word16 = true, bool S4 = true, DateTimeOffset? Clock = null);

    public static TweakCatalog Catalog(string repo) =>
        OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));

    public static async Task Run(string root, string repo, Action<bool, string> check)
    {
        var actual = await Record(root, repo);
        var expected = File.ReadAllText(Path.Combine(repo, PinnedPath)).ReplaceLineEndings("\n");
        if (actual != expected)
            foreach (var line in Differences(expected, actual).Take(60)) Console.WriteLine(line);
        check(actual == expected, "Each build, edition, product and clock offers the Windows settings listed in " + PinnedPath);
    }

    public static async Task<string> Record(string root, string repo)
    {
        Directory.CreateDirectory(root);
        var app = Environment.ProcessPath!;
        string[] host = Path.GetFileNameWithoutExtension(app).Equals("dotnet", StringComparison.OrdinalIgnoreCase)
            ? [typeof(OfferSnapshotChecks).Assembly.Location] : [];
        var parts = await Task.WhenAll(Bands.Select(async band =>
        {
            var output = Path.Combine(root, "offer-band-" + band + ".txt");
            var start = new ProcessStartInfo(app, [.. host, "--offer-band", repo, band.ToString(CultureInfo.InvariantCulture), output]);
            using var child = Process.Start(start)!;
            await child.WaitForExitAsync();
            if (child.ExitCode != 0) throw new InvalidOperationException("Recording build " + band + " exited with " + child.ExitCode);
            return File.ReadAllText(output);
        }));
        return string.Concat(parts);
    }

    public static async Task<string> Band(string root, TweakCatalog catalog, int band)
    {
        var options = catalog.Settings.SelectMany(setting => setting.Options).ToArray();
        var deadlines = options.Select(option => option.ValidUntilUtc).OfType<DateTime>()
            .Select(until => new DateTimeOffset(until.Kind == DateTimeKind.Local ? until.ToUniversalTime() : DateTime.SpecifyKind(until, DateTimeKind.Utc)))
            .Distinct().Order().ToArray();
        var requirements = options.SelectMany(option => option.Availability ?? []).SelectMany(gate => gate.Requirements ?? []).ToArray();
        int[] Bounds(string kind) => requirements.Select(text => text.Split(':')).Where(parts => parts.Length == 3 && parts[0] == kind)
            .SelectMany(parts => int.TryParse(parts[1], out var low) && int.TryParse(parts[2], out var high) ? new[] { low - 1, low, high, high + 1 } : [])
            .Append(76).Append(77).Where(value => value != 150).Distinct().Order().ToArray();
        var listed = catalog.Settings.SelectMany(setting => setting.Editions.Concat(setting.Options.SelectMany(option => option.Availability ?? []).SelectMany(gate => gate.Editions)));
        var editions = WindowsEditions.Concat(listed).Where(edition => !edition.EndsWith('*') && edition != "Professional")
            .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        var inputs = new List<Inputs>();
        inputs.AddRange(editions.Select(edition => new Inputs("edition " + edition, Edition: edition)));
        inputs.Add(new("remote session", Remote: true));
        inputs.Add(new("no Edge", Edge: null));
        inputs.AddRange(Bounds("edge").Select(major => new Inputs("Edge " + major, Edge: major)));
        inputs.Add(new("no Edge profile", Profile: null));
        inputs.AddRange(Bounds("edge-profile").Select(major => new Inputs("Edge profile " + major, Profile: major)));
        inputs.Add(new("no Office", Office: null, Word16: false));
        inputs.Add(new("Office 15 without the Word Office16 path", Office: 15, Word16: false));
        inputs.Add(new("Word Office16 path without an Office identity", Office: null));
        inputs.Add(new("hibernation without S4", S4: false));
        foreach (var deadline in deadlines)
        {
            inputs.Add(new("clock " + Stamp(deadline.AddSeconds(-1)), Clock: deadline.AddSeconds(-1)));
            inputs.Add(new("clock " + Stamp(deadline), Clock: deadline));
        }
        Directory.CreateDirectory(root);
        var seedPath = Path.Combine(root, "offer-seed.json");
        FileTweakStore.Create(seedPath);
        var seeded = CatalogSeed.Seed(OperationFiles.Read<TweakFixture>(seedPath), catalog, values: false);
        var output = new List<string>();
        var count = 0;
        try
        {
            var bandBase = await Offer(new("base"), band);
            if (band == Newest)
            {
                output.Add("== build " + Newest + " · Professional · local session · Edge 150 · Edge profile 150 · Office 16 · Word Office16 path"
                    + " · hibernation with S4 · clock " + Stamp(BaseClock));
                output.AddRange(bandBase.Values);
            }
            else Section("build " + band + " · rows that differ from build " + Newest, await Offer(new("base"), Newest), bandBase);
            foreach (var input in inputs)
                Section("build " + band + " · " + input.Name + " · rows that differ from build " + band, bandBase, await Offer(input, band));
        }
        finally { TweakEngine.Clock = TimeProvider.System; }
        return string.Join("\n", output) + "\n";

        void Section(string title, Dictionary<string, string> before, Dictionary<string, string> after)
        {
            output.Add("== " + title);
            output.AddRange(after.Where(row => !before.TryGetValue(row.Key, out var line) || line != row.Value).Select(row => row.Value));
            output.AddRange(before.Keys.Where(id => !after.ContainsKey(id)).Select(id => id + " | not listed"));
        }
        async Task<Dictionary<string, string>> Offer(Inputs input, int build)
        {
            var directory = Path.Combine(root, "offer-" + ++count);
            var fixture = new Fixture(directory, catalog, build, input.Edition) { Missing = false };
            var path = Path.Combine(directory, "windows.json");
            var controls = seeded.Controls.ToDictionary(item => item.Key, item => item.Value.Address.Kind == "hibernation"
                ? item.Value with { Binding = "power-capabilities:s4=" + input.S4 } : item.Value);
            OperationFiles.Write(path, seeded with
            {
                Context = OperationFiles.Read<TweakFixture>(path).Context, Controls = controls, RemoteSession = input.Remote,
                EdgeMajor = input.Edge, EdgeProfileMajor = input.Profile, OfficeMajor = input.Office, Office16 = input.Word16,
            });
            TweakEngine.Clock = new PinnedClock(input.Clock ?? BaseClock);
            App.Operations = fixture;
            var model = new WindowsTweaksViewModel();
            await model.RefreshCommand.ExecuteAsync(null);
            model.ShowAdvanced = false;
            var basic = model.Rows.Select(row => row.Id).ToHashSet();
            model.ShowAdvanced = true;
            var rows = model.Rows.OrderBy(row => row.Id, StringComparer.Ordinal).ToDictionary(row => row.Id, row => Line(row, basic.Contains(row.Id)));
            Directory.Delete(directory, true);
            return rows;
        }
    }

    static string Line(WindowsTweakRow row, bool basic)
    {
        var offered = row.PickerChoices.Where(choice => row.CanApplyChoice(choice.Id)).ToArray();
        var named = offered.Select(choice => offered.Count(other => other.Name == choice.Name) > 1 ? choice.Name + " (" + choice.Id + ")" : choice.Name);
        var state = row.UnavailableHere ? "not available here" : row.CouldNotCheck ? "could not check" : string.Join(" · ", named);
        return row.Id + " | " + (basic ? "basic" : "advanced") + " | " + row.Name + " | " + (state.Length == 0 ? "no choice" : state);
    }

    static string Stamp(DateTimeOffset value) => value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    static IEnumerable<string> Differences(string expected, string actual)
    {
        static Dictionary<string, List<string>> Sections(string text)
        {
            var current = new List<string>();
            var sections = new Dictionary<string, List<string>> { [""] = current };
            foreach (var line in text.Split('\n', StringSplitOptions.RemoveEmptyEntries))
                if (line.StartsWith("== ", StringComparison.Ordinal)) sections[line] = current = [];
                else current.Add(line);
            return sections;
        }
        var before = Sections(expected);
        var after = Sections(actual);
        foreach (var title in before.Keys.Union(after.Keys))
        {
            if (!before.TryGetValue(title, out var was)) { yield return "+ " + title; continue; }
            if (!after.TryGetValue(title, out var now)) { yield return "- " + title; continue; }
            var gone = was.Except(now).ToArray();
            var added = now.Except(was).ToArray();
            if (gone.Length + added.Length == 0) continue;
            yield return title;
            foreach (var line in gone) yield return "- " + line;
            foreach (var line in added) yield return "+ " + line;
        }
    }
}
