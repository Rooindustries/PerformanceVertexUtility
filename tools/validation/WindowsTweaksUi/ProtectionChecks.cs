using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ProtectionChecks
{
    private sealed record Unprotected(string Reason, string[] Settings);
    private sealed record NormalPc(JsonElement Reads, JsonElement WarnsFrom, JsonElement[] Off);
    private sealed record Lists(Dictionary<string, string> Families, Dictionary<string, string[]> Names, Unprotected[] NotProtections, Dictionary<string, NormalPc> NormalPc);

    private static string[] Paths(TweakDefinition setting) => setting.Options.SelectMany(option =>
        option.Changes.Select(change => change.Address.KeyPath + "\\" + change.Address.ValueName).Concat((option.Controls ?? []).SelectMany(control =>
        {
            var path = control.Address.Kind + ":" + control.Address.Target + ":" + control.Address.Property;
            return control.Address.Kind is "mitigations" or "windows-features" ? control.Value.EnumerateObject().Where(field => !field.Name.Contains("Override", StringComparison.Ordinal)).Select(field => path + ":" + field.Name) : [path];
        }))).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();

    private static string[] Problems(IEnumerable<TweakDefinition> settings, Lists lists, Func<TweakDefinition, string?> warning)
    {
        var reasons = lists.NotProtections.SelectMany(item => item.Settings).ToHashSet(StringComparer.Ordinal);
        return settings.SelectMany(setting =>
        {
            var paths = Paths(setting); var name = warning(setting); var excused = reasons.Contains(setting.Id);
            var touches = lists.Families.Any(family => paths.Any(path => Regex.IsMatch(path, family.Value, RegexOptions.IgnoreCase)));
            var problem = name is not null && excused ? "is on both lists"
                : name is null ? touches == excused ? null : touches ? "touches a protection but has no warning and no reason" : "has a reason but touches no protection"
                : lists.Names.TryGetValue(name, out var expected) && paths.All(path => expected.Any(tail => path.EndsWith("\\" + tail, StringComparison.OrdinalIgnoreCase) || path.Equals(tail, StringComparison.OrdinalIgnoreCase))) ? null
                : "warns about " + name + ", which isn't what it changes";
            return problem is null ? Array.Empty<string>() : [setting.Id + " " + problem + ": " + string.Join(", ", paths)];
        }).ToArray();
    }

    private static bool Is(JsonElement state, JsonElement value) => value.ValueKind == JsonValueKind.Object
        ? value.EnumerateObject().All(field => state.GetProperty(field.Name).GetRawText() == field.Value.GetRawText()) : state.GetRawText() == value.GetRawText();

    private static JsonElement After(TweakOption option) => option.Changes is [var change]
        ? JsonSerializer.SerializeToElement<object?>(TweakEngine.Desired(change) is not { } value ? null : value.Type == 4 ? BitConverter.ToUInt32(value.Bytes) : Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0'))
        : option.Controls is [{ Patch: true } patch] ? patch.Value.EnumerateObject().Single(field => !field.Name.Contains("Override", StringComparison.Ordinal)).Value : option.Controls!.Single().Value;

    private static RegistryValueData? Stored(string name, JsonElement state) => state.ValueKind switch
    {
        JsonValueKind.Null => null,
        JsonValueKind.Number => new(name, 4, BitConverter.GetBytes(state.GetUInt32())),
        _ => new(name, 1, Encoding.Unicode.GetBytes(state.GetString() + "\0")),
    };

    private static TweakPlan From(TweakOption option, JsonElement before) => new()
    {
        SchemaVersion = 1, OperationId = "protection", CreatedAtUtc = default, Context = null!, CatalogHash = "", BeforeRevision = null, AfterRevision = "", ProfileId = "protection",
        Selections = [], Expected = [], Profiles = [], Held = [],
        Changes = option.Changes.Select(change => new TweakMutation(new TweakRead { Address = change.Address, NativeKey = "", KeyExists = true, MissingKeys = [], Value = Stored(change.Address.ValueName!, before) }, TweakEngine.Desired(change))).ToArray(),
        Controls = new([], (option.Controls ?? []).Select(control => new ControlMutation(new TweakControlRead(control.Address, "protection", "protection",
            control.Patch ? ControlValues.From(control.Value.EnumerateObject().ToDictionary(field => field.Name, field => field.Name.Contains("Override", StringComparison.Ordinal) ? field.Value : before)) : before), control.Value)).ToArray(), []),
    };

    private static string[] WrongWarnings(TweakDefinition setting, NormalPc normal)
    {
        bool Off(JsonElement state) => normal.Off.Any(value => Is(state, value));
        var known = normal.WarnsFrom.ValueKind != JsonValueKind.Undefined;
        if (Off(normal.Reads) != known || known && Off(normal.WarnsFrom)) return [setting.Id + " has no value with the protection on"];
        var unset = setting.Options[0].Changes.Length > 0 ? "null" : setting.Options[0].Controls![0].Address.Kind == "mitigations" ? "\"NOTSET\"" : normal.Reads.GetRawText();
        var states = setting.Options.Select(After).Concat(normal.Off.Where(value => value.ValueKind != JsonValueKind.Object)).Append(normal.Reads).Append(known ? normal.WarnsFrom : normal.Reads)
            .Append(JsonDocument.Parse(unset).RootElement).DistinctBy(state => state.GetRawText()).ToArray();
        return states.SelectMany(before => setting.Options.Where(option => After(option).GetRawText() != before.GetRawText())
            .Where(option => WindowsTweakPresentation.Weakens(setting, From(option, before)) != (!Off(before) && Off(After(option))))
            .Select(option => setting.Id + (Off(After(option)) && !Off(before) ? " stays quiet" : " warns") + " from " + before.GetRawText() + ": " + option.Name + " " + option.Id)).ToArray();
    }

    public static void Run(TweakCatalog catalog, string repo, Action<bool, string> check)
    {
        var lists = JsonSerializer.Deserialize<Lists>(File.ReadAllText(Path.Combine(repo, "tools/validation/WindowsTweaksUi/protections.json")), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        string? Warning(TweakDefinition setting) => setting.Options.Any(option => WindowsTweakPresentation.Weakens(setting.Id, option.Id)) ? WindowsTweakPresentation.Protections([setting.Id]).Single() : null;
        var problems = Problems(catalog.Settings, lists, Warning);
        check(problems.Length == 0, "Every setting that touches a protection has a security warning with the right name, or a reason why not: " + catalog.Settings.Count(setting => Warning(setting) is not null) + " warn, "
            + lists.NotProtections.Sum(item => item.Settings.Length) + " don't" + string.Concat(problems.Select(problem => "\n" + problem)));
        check(lists.NotProtections.All(item => item.Reason.Length > 0), "Every setting without a warning has its reason");
        var quiet = lists.NormalPc.Count(item => item.Value.WarnsFrom.ValueKind != JsonValueKind.Undefined);
        var wrong = catalog.Settings.Where(setting => Warning(setting) is not null || lists.NormalPc.ContainsKey(setting.Id))
            .SelectMany(setting => lists.NormalPc.TryGetValue(setting.Id, out var normal) ? WrongWarnings(setting, normal) : [setting.Id + " has no value for a normal PC"]).ToArray();
        check(wrong.Length == 0, "Every choice that takes away a protection that was on warns, and no other choice does: " + (lists.NormalPc.Count - quiet) + " warn on a normal PC, " + quiet + " only when it was turned on" + string.Concat(wrong.Select(problem => "\n" + problem)));
        using var known = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "tools/validation/TweakReads/known-states.json")));
        var readings = known.RootElement.GetProperty("registry").EnumerateArray().ToLookup(item => item.GetProperty("settingId").GetString(), item => item.GetProperty("values").EnumerateArray().Select(value => value.GetProperty("data").GetRawText()).FirstOrDefault("null"));
        var missing = known.RootElement.GetProperty("missingKeys").EnumerateArray().Select(item => item.GetProperty("key")).Select(key => key.GetProperty("hive").GetString() + "\\" + key.GetProperty("keyPath").GetString() + "\\").ToArray();
        var unread = catalog.Settings.Where(setting => setting.Options[0].Changes.Length > 0 && lists.NormalPc.TryGetValue(setting.Id, out var normal) && !readings[setting.Id].Contains(normal.Reads.GetRawText())
            && !(normal.Reads.ValueKind == JsonValueKind.Null && missing.Any(key => (setting.Options[0].Changes[0].Address.Hive + "\\" + setting.Options[0].Changes[0].Address.KeyPath + "\\").StartsWith(key, StringComparison.OrdinalIgnoreCase)))).Select(setting => setting.Id).ToArray();
        check(unread.Length == 0, "Every registry value for a normal PC was read on a real Windows: " + string.Join(", ", unread));
        var sample = catalog.Settings.First(setting => setting.Options[0].Changes.Length > 0); var written = sample.Options[0].Changes[0];
        var feature = catalog.Settings.SelectMany(setting => setting.Options).First(option => option.Controls?[0].Address.Kind == "windows-features");
        var missed = new[] { @"LanmanServer\Parameters\SMB1", @"mrxsmb10\Start", @"WinDefend\Start", @"MpsSvc\Start" }.Select(path => @"SYSTEM\CurrentControlSet\Services\" + path)
            .Select(path => (path, sample.Options[0] with { Controls = null, Changes = [written with { Address = written.Address with { KeyPath = path[..path.LastIndexOf('\\')], ValueName = path[(path.LastIndexOf('\\') + 1)..] } }] }))
            .Append(("SMB1Protocol", feature with { Controls = [feature.Controls![0] with { Value = ControlValues.From(new Dictionary<string, string> { ["SMB1Protocol"] = "Enabled" }) }] }))
            .Where(item => Problems([sample with { Id = "sample", Options = [item.Item2] }], lists, _ => null).Length != 1).Select(item => item.Item1).ToArray();
        check(missed.Length == 0, "A new setting for SMB1, or for how Defender or the firewall starts, needs a warning or a reason: " + string.Join(", ", missed));
        const string store = "windows.5d7add", edge = "windows.3c4217";
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(store, StringComparison.Ordinal) ? null : Warning(setting)) is [var forgotten] && forgotten.StartsWith(store, StringComparison.Ordinal), "A protection left out of the warning is found");
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(edge, StringComparison.Ordinal) ? "SmartScreen for apps and files" : Warning(setting)) is [var misnamed] && misnamed.StartsWith(edge, StringComparison.Ordinal), "A warning that names the wrong protection is found");
    }
}
