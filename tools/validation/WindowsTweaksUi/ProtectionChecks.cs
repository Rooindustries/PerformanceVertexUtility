using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ProtectionChecks
{
    private sealed record Unprotected(string Reason, string[] Settings);
    private sealed record NormalPc(JsonElement? Reads, JsonElement? WarnsFrom);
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

    private static TweakPlan From(TweakOption option, JsonElement? before) => new()
    {
        SchemaVersion = 1, OperationId = "normal-pc", CreatedAtUtc = default, Context = null!, CatalogHash = "", BeforeRevision = null, AfterRevision = "", ProfileId = "normal-pc",
        Selections = [], Expected = [], Profiles = [], Held = [],
        Changes = option.Changes.Select(change => new TweakMutation(new TweakRead { Address = change.Address, NativeKey = "", KeyExists = true, MissingKeys = [],
            Value = before is { ValueKind: JsonValueKind.Number } number ? new(change.Address.ValueName!, 4, BitConverter.GetBytes(number.GetUInt32())) : null }, TweakEngine.Desired(change))).ToArray(),
        Controls = new([], (option.Controls ?? []).Select(control => new ControlMutation(new TweakControlRead(control.Address, "normal-pc", "normal-pc",
            control.Patch ? ControlValues.From(control.Value.EnumerateObject().ToDictionary(field => field.Name, field => field.Name.Contains("Override", StringComparison.Ordinal) ? field.Value : before!.Value)) : before!.Value), control.Value)).ToArray(), []),
    };

    public static void Run(TweakCatalog catalog, string repo, Action<bool, string> check)
    {
        var lists = JsonSerializer.Deserialize<Lists>(File.ReadAllText(Path.Combine(repo, "tools/validation/WindowsTweaksUi/protections.json")), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        string? Warning(TweakDefinition setting) => setting.Options.Any(option => WindowsTweakPresentation.Weakens(setting.Id, option.Id)) ? WindowsTweakPresentation.Protections([setting.Id]).Single() : null;
        var problems = Problems(catalog.Settings, lists, Warning);
        check(problems.Length == 0, "Every setting that touches a protection has a security warning with the right name, or a reason why not: " + catalog.Settings.Count(setting => Warning(setting) is not null) + " warn, "
            + lists.NotProtections.Sum(item => item.Settings.Length) + " don't" + string.Concat(problems.Select(problem => "\n" + problem)));
        check(lists.NotProtections.All(item => item.Reason.Length > 0), "Every setting without a warning has its reason");
        var quiet = lists.NormalPc.Count(item => item.Value.WarnsFrom is not null);
        var wrong = catalog.Settings.Where(setting => Warning(setting) is not null || lists.NormalPc.ContainsKey(setting.Id)).SelectMany(setting =>
        {
            if (!lists.NormalPc.TryGetValue(setting.Id, out var normal)) return [setting.Id + " has no value for a normal PC"];
            return setting.Options.Where(option => WindowsTweakPresentation.Weakens(setting.Id, option.Id)).SelectMany(option => new[]
            {
                WindowsTweakPresentation.Weakens(setting, From(option, normal.Reads)) == (normal.WarnsFrom is null) ? null : setting.Id + (normal.WarnsFrom is null ? " stays quiet" : " warns") + " on a normal PC: " + option.Name,
                normal.WarnsFrom is null || WindowsTweakPresentation.Weakens(setting, From(option, normal.WarnsFrom)) ? null : setting.Id + " stays quiet when the protection is on: " + option.Name,
            }).OfType<string>();
        }).ToArray();
        check(wrong.Length == 0, "The warning comes only when the protection is on: " + (lists.NormalPc.Count - quiet) + " warn on a normal PC, " + quiet + " only when it was turned on" + string.Concat(wrong.Select(problem => "\n" + problem)));
        var sample = catalog.Settings.First(setting => setting.Options[0].Changes.Length > 0); var written = sample.Options[0].Changes[0];
        var feature = catalog.Settings.SelectMany(setting => setting.Options).First(option => option.Controls?[0].Address.Kind == "windows-features");
        var missed = new[] { @"LanmanServer\Parameters\SMB1", @"mrxsmb10\Start", @"WinDefend\Start", @"MpsSvc\Start" }.Select(path => @"SYSTEM\CurrentControlSet\Services\" + path)
            .Select(path => (path, sample.Options[0] with { Controls = null, Changes = [written with { Address = written.Address with { KeyPath = path[..path.LastIndexOf('\\')], ValueName = path[(path.LastIndexOf('\\') + 1)..] } }] }))
            .Append(("SMB1Protocol", feature with { Controls = [feature.Controls![0] with { Value = ControlValues.From(new Dictionary<string, string> { ["SMB1Protocol"] = "Enabled" }) }] }))
            .Where(item => Problems([sample with { Id = "sample", Options = [item.Item2] }], lists, _ => null).Length != 1).Select(item => item.Item1).ToArray();
        check(missed.Length == 0, "A new setting for SMB1, or for how Defender or the firewall starts, needs a warning or a reason: " + string.Join(", ", missed));
        const string store = "windows.5d7add", edge = "windows.3c4217";
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(store, StringComparison.Ordinal) ? null : Warning(setting)) is [var missing] && missing.StartsWith(store, StringComparison.Ordinal), "A protection left out of the warning is found");
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(edge, StringComparison.Ordinal) ? "SmartScreen for apps and files" : Warning(setting)) is [var misnamed] && misnamed.StartsWith(edge, StringComparison.Ordinal), "A warning that names the wrong protection is found");
    }
}
