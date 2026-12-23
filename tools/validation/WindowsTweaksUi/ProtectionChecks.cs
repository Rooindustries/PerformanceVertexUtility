using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class ProtectionChecks
{
    private sealed record Unprotected(string Reason, string[] Settings);
    private sealed record Lists(Dictionary<string, string> Families, Dictionary<string, string[]> Names, Unprotected[] NotProtections);

    private static string[] Paths(TweakDefinition setting) => setting.Options.SelectMany(option =>
        option.Changes.Select(change => change.Address.KeyPath + "\\" + change.Address.ValueName).Concat((option.Controls ?? []).SelectMany(control =>
        {
            var path = control.Address.Kind + ":" + control.Address.Target + ":" + control.Address.Property;
            return control.Address.Kind == "mitigations" ? control.Value.EnumerateObject().Where(field => !field.Name.Contains("Override", StringComparison.Ordinal)).Select(field => path + ":" + field.Name) : [path];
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

    public static void Run(TweakCatalog catalog, string repo, Action<bool, string> check)
    {
        var lists = JsonSerializer.Deserialize<Lists>(File.ReadAllText(Path.Combine(repo, "tools/validation/WindowsTweaksUi/protections.json")), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        string? Warning(TweakDefinition setting) => setting.Options.Any(option => WindowsTweakPresentation.Weakens(setting.Id, option.Id)) ? WindowsTweakPresentation.Protections([setting.Id]).Single() : null;
        var problems = Problems(catalog.Settings, lists, Warning);
        check(problems.Length == 0, "Every setting that touches a protection has a security warning with the right name, or a reason why not: " + catalog.Settings.Count(setting => Warning(setting) is not null) + " warn, "
            + lists.NotProtections.Sum(item => item.Settings.Length) + " don't" + string.Concat(problems.Select(problem => "\n" + problem)));
        check(lists.NotProtections.All(item => item.Reason.Length > 0), "Every setting without a warning has its reason");
        const string store = "windows.5d7add", edge = "windows.3c4217";
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(store, StringComparison.Ordinal) ? null : Warning(setting)) is [var missing] && missing.StartsWith(store, StringComparison.Ordinal), "A protection left out of the warning is found");
        check(Problems(catalog.Settings, lists, setting => setting.Id.StartsWith(edge, StringComparison.Ordinal) ? "SmartScreen for apps and files" : Warning(setting)) is [var misnamed] && misnamed.StartsWith(edge, StringComparison.Ordinal), "A warning that names the wrong protection is found");
    }
}
