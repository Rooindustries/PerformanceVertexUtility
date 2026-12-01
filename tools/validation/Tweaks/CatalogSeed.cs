using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

static class CatalogSeed
{
    private const string Interface = "12345678-1234-1234-1234-123456789ABC";
    private static readonly string[] CapturedKinds = ["service", "scheduled-task", "file-acl", "windows-features"];
    private sealed record Captured(ControlAddress Address, TweakControlRead? Read, string? Error);
    public static TweakFixture Seed(TweakFixture fixture, TweakCatalog catalog, bool values = true, string? inventory = null)
    {
        fixture = fixture with { InstalledMemoryKiB = 33554432, PrimaryInterfaces = [Interface], MenuExecutable = @"C:\Program Files\Roo Industries\app.exe" };
        foreach (var change in catalog.Settings.SelectMany(definition => definition.Options).SelectMany(item => item.Changes).Where(change => values || change.Selector is not null)) SeedRegistry(fixture, change);
        var captured = inventory is null ? null : File.ReadLines(inventory).Skip(1)
            .Select(line => JsonSerializer.Deserialize<Captured>(line, OperationFiles.Json)!).ToDictionary(item => item.Address.Key);
        foreach (var control in catalog.Settings.SelectMany(definition => definition.Options).SelectMany(item => item.Controls ?? []).DistinctBy(item => item.Address.Key))
        {
            var key = control.Address.Key;
            if (captured is null || !CapturedKinds.Contains(control.Address.Kind)) fixture.Controls[key] = SeedControl(control, catalog);
            else if (captured.GetValueOrDefault(key) is { Read: { } read }) fixture.Controls[key] = read with { Address = control.Address };
            else fixture.ControlErrors[key] = captured.GetValueOrDefault(key)?.Error
                ?? throw new InvalidDataException(Path.GetFileName(inventory) + " has no entry for " + key + ". Capture the Windows inventory again.");
        }
        var sysMain = new ControlAddress("service", "SysMain", "startup");
        fixture.Controls.TryAdd(sysMain.Key, new(sysMain, sysMain.Key, "fixture", ControlValues.From(3)));
        return fixture;
    }
    private static string Native(TweakFixture fixture, RegistryAddress address, string path) =>
        (address.Hive == "CurrentUser" ? @"\REGISTRY\USER\" + fixture.Context.Owner.UserSid : address.Hive == "Users" ? @"\REGISTRY\USER" : @"\REGISTRY\MACHINE") + "\\" +
        (address.View == "Registry32" && address.Hive == "LocalMachine" ? path.Replace("Software\\", "Software\\WOW6432Node\\", StringComparison.OrdinalIgnoreCase) : path);
    private static void Put(TweakFixture fixture, RegistryAddress address, RegistryValueData? value)
    {
        address = address with { KeyPath = address.KeyPath.Replace("{office-major-version}", "16", StringComparison.Ordinal).Replace("{user-sid}", fixture.Context.Owner.UserSid, StringComparison.Ordinal) };
        var parts = address.KeyPath.Split('\\');
        for (var count = 1; count <= parts.Length; count++)
        {
            var key = Native(fixture, address, string.Join('\\', parts.Take(count)));
            fixture.Keys.TryAdd(key.ToUpperInvariant(), new(key, "original-metadata", []));
        }
        if (value is not null) fixture.Keys[Native(fixture, address, address.KeyPath).ToUpperInvariant()].Values[value.Name.ToUpperInvariant()] = value;
    }
    private static void SeedRegistry(TweakFixture fixture, TweakAssignment change)
    {
        var address = change.Address;
        if (change.Selector is { } selector)
        {
            var path = address.KeyPath;
            for (var depth = 0; depth < selector.Depth; depth++) path += "\\" + (selector.Filter == "primary-interfaces" ? "{" + Interface + "}" : "0000");
            Put(fixture, address with { KeyPath = path }, null);
            Put(fixture, address with { KeyPath = path }, new("NetCfgInstanceId", 1, Encoding.Unicode.GetBytes("{" + Interface + "}\0")));
            Put(fixture, address with { KeyPath = path }, new("DriverDesc", 1, Encoding.Unicode.GetBytes("Physical Ethernet device\0")));
            address = address with { KeyPath = (selector.TargetRoot is null ? path : selector.TargetRoot + "\\" + path.Split('\\')[^1]) + (selector.Suffix.Length == 0 ? "" : "\\" + selector.Suffix) };
        }
        var value = change.Token is { } token ? new RegistryValueData(address.ValueName!, 1, Encoding.Unicode.GetBytes("Unrelated=kept;" + token.Name + "=original\0"))
            : new RegistryValueData(address.ValueName!, 4, BitConverter.GetBytes(0xa5a55a5au));
        Put(fixture, address, value);
    }
    private static TweakControlRead SeedControl(ControlAssignment control, TweakCatalog catalog)
    {
        var address = control.Address; var binding = "fixture"; object? value;
        Dictionary<string, string[]>? parents = null;
        switch (address.Kind)
        {
            case "hosts": value = HostsBlock.Read(Encoding.UTF8.GetBytes("127.0.0.1 localhost\r\n# retain this line\n")); break;
            case "file-acl":
                var acl = new RawAcl(2, 1); acl.InsertAce(0, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, 0x1f01ff, new SecurityIdentifier("S-1-5-32-544"), false, null));
                var bytes = new byte[acl.BinaryLength]; acl.GetBinaryForm(bytes, 0);
                value = new { owner = "S-1-5-32-544", group = "S-1-5-18", flags = 4, dacl = Convert.ToBase64String(bytes) }; break;
            case "power-plan": binding = "98472f39-9146-5073-8c16-73ea66ded98f"; value = new { active = "381b4222-f694-41f0-9685-ff5bb260df2e", original = "381b4222-f694-41f0-9685-ff5bb260df2e", plan = (string?)null, template = new string('A', 64) }; break;
            case "hibernation": binding = "power-capabilities:s4=True"; value = new { mode = "Off", sizePercent = (uint?)null, configuredType = (uint?)null, enabled = 0, defaultEnabled = 1, fastStartup = 1 }; break;
            case "mitigations": return new(address, address.Key, binding, MitigationControl.Snapshot(null, null, null));
            case "windows-features":
                var fields = catalog.Settings.SelectMany(setting => setting.Options).SelectMany(option => option.Controls ?? []).Where(item => item.Address == address).SelectMany(item => item.Value.EnumerateObject()).DistinctBy(item => item.Name);
                value = fields.ToDictionary(item => item.Name, item => item.Value.ValueKind is JsonValueKind.True or JsonValueKind.False ? (object)false : address.Kind == "windows-features" ? "Disabled" : "NOTSET");
                if (address.Kind == "windows-features") parents = ((Dictionary<string, object>)value).Keys.ToDictionary(name => name, _ => Array.Empty<string>());
                break;
            case "network-adapter": case "device-power":
                value = new Dictionary<string, object> { [Interface] = address.Property switch { "lso" => new { ipv4v1 = true, ipv4 = true, ipv6 = true }, "rsc" => new { ipv4 = true, ipv6 = true }, _ => true } }; break;
            case "audio-endpoint": value = new Dictionary<string, uint?> { [Interface] = null }; break;
            case "service": value = address.Property == "startup" ? (object)3 : false; break;
            case "dns-over-https": case "firewall-blocklist": case "boot-configuration": value = null; break;
            case "teredo": value = "Default"; break;
            case "filesystem": value = 2; break;
            case "defender": value = 1; break;
            case "firewall-profile": value = "NotConfigured"; break;
            case "memory": case "reserved-storage": case "timer": case "timer-startup": case "scheduled-task": case "download-blocker": value = false; break;
            default: throw new InvalidOperationException("No independently specified control fixture for " + address.Kind);
        }
        return new(address, address.Key, binding, ControlValues.From(value), Parents: parents);
    }
}
