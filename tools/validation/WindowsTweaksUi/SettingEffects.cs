using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.Optimizer;

sealed class SettingEffects
{
    private sealed record Proof(string Setting, string Option, string Effect, string Source);
    private readonly Dictionary<(string, string), bool> _proven;
    private readonly ILookup<(string, string), bool> _products;

    public SettingEffects(string repo)
    {
        _proven = JsonSerializer.Deserialize<Proof[]>(File.ReadAllText(Path.Combine(repo, "tools/validation/WindowsTweaksUi/setting-effects.json")), new JsonSerializerOptions(JsonSerializerDefaults.Web))!
            .ToDictionary(proof => (proof.Setting, proof.Option), proof => proof.Source.Length > 0 ? proof.Effect == "on" : throw new InvalidDataException("An effect needs its source: " + proof.Setting));
        using var coverage = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "backend/catalogs/windows-tweak-coverage.json")));
        _products = coverage.RootElement.GetProperty("records").EnumerateArray().SelectMany(record => record.GetProperty("options").EnumerateArray().SelectMany(option =>
        {
            var on = Direction(record.GetProperty("product").GetString()!, record.GetProperty("name").GetString()!, option.GetProperty("id").GetString()!);
            return on is null || option.GetProperty("selections").GetArrayLength() > 1 ? [] : option.GetProperty("selections").EnumerateArray().Select(item => (Key: (item.GetProperty("settingId").GetString()!, item.GetProperty("optionId").GetString()!), On: on.Value));
        })).ToLookup(item => item.Key, item => item.On);
    }

    private static bool? Direction(string product, string name, string option) => (product, option) switch
    {
        ("Gaming toggles", "enabled") => true,
        ("Gaming toggles", "disabled") => false,
        ("WPD", "apply") => false,
        ("WPD", "source-default") => true,
        ("O&O ShutUp10" or "Chris Titus Tech WinUtil", "apply" or "source-default") when !Regex.IsMatch(name, "Debloat|Best Performance|- Enable$|Multiplane|Dark|New Version") =>
            Regex.IsMatch(name, @"^(Disable|Deactivate|Block|Turn off|Prevent|Hide|Remove|Do not|Deny|No|Prohibit|Restrict)\b|- Disable( And Remove)?$") == (option == "source-default"),
        _ => null,
    };

    public bool? Of(TweakDefinition setting, TweakOption option)
    {
        if (_proven.TryGetValue((setting.Id, option.Id), out var proven)) return proven;
        foreach (var control in option.Controls ?? [])
        {
            if (control.Address is { Kind: "service", Property: "startup" }) return control.Value.GetInt32() != 4;
            if (control.Address is { Kind: "firewall-profile", Property: "enabled" }) return control.Value.ToString() == "True";
            if (control.Value.ValueKind is JsonValueKind.True or JsonValueKind.False) return control.Value.GetBoolean() == !Regex.IsMatch(control.Address.Property, "^(blocked|disable)");
            if (control.Address.Kind == "mitigations") return control.Value.EnumerateObject().Where(field => !field.Name.Contains("Override", StringComparison.Ordinal)).All(field => field.Value.GetString() == "ON");
            if (control.Address is { Kind: "windows-features" }) return control.Value.EnumerateObject().Select(field => field.Value.GetString()).Distinct().ToArray() is [var state] ? state == "Enabled" : null;
        }
        if (option.Changes is [{ Address.KeyPath: var key, Value: { Type: 1 } access }] && key.Contains("\\ConsentStore\\", StringComparison.OrdinalIgnoreCase)) return Text(access) switch { "Allow" => true, "Deny" => false, _ => null };
        if (option.Changes is [{ Dword: { } written, Address: { KeyPath: var path, ValueName: { } value } }] && written <= 1 && (Own(value) ?? (path.Contains("\\Explorer\\VisualEffects\\", StringComparison.OrdinalIgnoreCase) && value == "DefaultValue" ? true : null)) is { } own) return own == (written == 1);
        var directions = _products[(setting.Id, option.Id)].Distinct().ToArray();
        return directions.Length == 1 ? directions[0] : null;
    }

    private static string Text(RegistryValueData value) => System.Text.Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0');

    private static bool? Own(string value) =>
        Regex.IsMatch(value, "^(Disable|Deny|Prevent|Hide|Block|Restrict|No[A-Z]|Dont|DoNot|TurnOff|Exclude)|(Disabled|OptOut)$") ? false
        : Regex.IsMatch(value, "^(Enable|Allow|Show)|(Enabled?|Allowed)$") ? true : null;

    private static readonly (string Start, bool On)[] Verbs =
    [
        ("Turn on ", true), ("Turn off ", false), ("Allow ", true), ("Block ", false), ("Show ", true), ("Hide ", false), ("Start ", true), ("Stop ", false), ("Limit ", false),
        ("Keep the Windows kernel ", false), ("Keep drivers out of ", false), ("Send no ", false), ("Remove the Adobe network block", true), ("Require ", true), ("Send ", true), ("Let ", true), ("Put ", true), ("Check ", true),
    ];
    public static bool? Says(string title) => Verbs.Where(verb => title.StartsWith(verb.Start, StringComparison.Ordinal)).Select(verb => (bool?)verb.On).FirstOrDefault();
    public static bool Contradicts(string title, bool? effect, TweakOption option) =>
        effect is false && Regex.IsMatch(title, "^(Use (?!Windows' default)|Delay )") || Regex.Match(title, @"^Set .* to (\d+)$") is { Success: true } match && option.Changes is [var change, ..]
            && (change.Dword?.ToString() ?? (change.Value is { } text && text.Type is 1 ? Text(text) : match.Groups[1].Value)) != match.Groups[1].Value;
}
