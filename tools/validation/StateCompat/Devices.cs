using System.Text.Json;
using RooIndustries.Optimizer;

sealed class Devices(Dictionary<string, bool> live) : IControlStore
{
    private string? _refuse;
    private bool _late;
    private Action<Devices>? _during;
    public Dictionary<string, bool> Live { get; } = live;
    public Dictionary<string, bool> Flags { get; } = [];
    public Dictionary<string, string> Versions { get; } = [];
    public HashSet<string> Seen { get; } = [];
    public HashSet<string> Written { get; } = [];
    public bool Blocked { get; set; }
    public Dictionary<string, uint?> Audio { get; } = [];
    public Func<ControlAddress, TweakControlRead>? Native { get; set; }
    public void Refuse(string device, Action<Devices> during, bool late = false) { _refuse = device; _during = during; _late = late; }
    public string Show() => string.Join(",", Live.OrderBy(item => item.Key, StringComparer.Ordinal).Select(item => item.Key + "=" + item.Value));
    public TweakControlRead Read(ControlAddress address)
    {
        if (address.Kind == "audio-endpoint")
        {
            var endpoints = Audio.Where(item => item.Key.StartsWith(address.Target == "render" ? "{0.0.0." : "{0.0.1.", StringComparison.Ordinal)).ToDictionary();
            return Native?.Invoke(address) ?? new(address, address.Kind + ":" + address.Target + ":" + address.Property,
                address.Kind + ":" + address.Target + ":" + address.Property + ":" + string.Join('|', endpoints.Keys.Order(StringComparer.Ordinal)), ControlValues.From(endpoints));
        }
        if (address.Kind is not ("device-power" or "network-adapter")) return new(address, address.Key, address.Key, ControlValues.From(Flags.GetValueOrDefault(address.Key, true)));
        Seen.UnionWith(Live.Keys);
        var prefix = address.Kind + ":" + address.Target + ":";
        return new(address, prefix + address.Property, prefix + string.Join('|', Live.Keys.Order(StringComparer.Ordinal).Select(name => Versions.TryGetValue(name, out var version) ? name + ":" + version : name)),
            ControlValues.From(Live.OrderBy(item => item.Key, StringComparer.Ordinal).ToDictionary(item => item.Key, item => item.Value)));
    }
    public void Write(TweakControlRead before, JsonElement after)
    {
        if (!Read(before.Address).Same(before)) throw Unwritten(new InvalidDataException("Windows control changed before execution: " + before.Address.Target));
        if (Blocked) throw Unwritten(new IOException("Controlled write block"));
        if (before.Address.Kind == "audio-endpoint")
        {
            foreach (var device in after.EnumerateObject().Where(device => Audio.ContainsKey(device.Name))) Audio[device.Name] = device.Value.ValueKind == JsonValueKind.Null ? null : device.Value.GetUInt32();
            return;
        }
        if (before.Address.Kind is not ("device-power" or "network-adapter")) { Flags[before.Address.Key] = after.GetBoolean(); return; }
        foreach (var device in after.EnumerateObject().OrderBy(item => item.Name, StringComparer.Ordinal))
        {
            if (device.Name == _refuse && !_late) { _refuse = null; _during?.Invoke(this); throw Unwritten(new IOException("Controlled refusal at " + device.Name)); }
            if (Live.ContainsKey(device.Name)) { Live[device.Name] = device.Value.GetBoolean(); Written.Add(device.Name); }
            if (device.Name == _refuse) { _refuse = null; _during?.Invoke(this); throw new IOException("Controlled failure after writing " + device.Name); }
        }
    }

    private static Exception Unwritten(Exception error) { error.Data["RooIndustriesControlUnwritten"] = true; return error; }
}

sealed class MemoryStore(Devices controls, Func<TweakPlan, string, MemoryStore, TweakState>? commit = null) : ITweakStore
{
    public byte[]? State { get; set; }
    public Dictionary<string, byte[]> Values { get; } = [];
    public HashSet<string> Stored { get; } = [];
    public Func<byte[], TweakState> Decode { get; set; } = OperationFiles.Deserialize<TweakState>;
    public byte[]? Value(string name) { Stored.Add(name); return Values.GetValueOrDefault(name); }
    public void Save(Func<Dictionary<string, byte[]>, byte[]> serialize)
    {
        var values = new Dictionary<string, byte[]>();
        State = serialize(values);
        foreach (var name in Stored.Except(values.Keys)) Values.Remove(name);
        foreach (var (name, value) in values) Values[name] = value;
        Stored.Clear();
    }
    public TweakContext Context { get; } = new(new("FIXTURE-PC", "S-1-5-21-111111111-222222222-333333333-1001"), "fixture:memory", 26100, "Professional");
    public Devices Controls => controls;
    public TweakState? ReadState() => State is null ? null : Decode(State);
    public TweakRead Read(RegistryAddress address) => throw new InvalidOperationException("The device row reads no registry values.");
    public TweakAssignment[] Resolve(TweakAssignment assignment) => [assignment];
    public bool[] Writable((TweakRead Target, RegistryValueData?[] Values)[] changes) => changes.Select(_ => true).ToArray();
    public void CheckRequirement(string requirement) { }
    public TweakControlRead ReadControl(ControlAddress address) => controls.Read(address);
    public TweakState Commit(TweakPlan plan, string reviewHash) => (commit ?? throw new InvalidOperationException("Read only."))(plan, reviewHash, this);
}

static class Row
{
    public static (TweakCatalog Catalog, TweakSelection Off) Load(string repo)
    {
        var full = OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));
        var row = full.Settings.Single(item => item.Id == "windows.16775bf1b44a5304");
        var adapter = full.Settings.Single(item => item.Id == "windows.150b88b3d0534e99");
        return (full with { Settings = [row, adapter], Presets = [], Incompatible = null }, new(row.Id, row.Options.Single(option => option.Name == "Disabled").Id));
    }
    public static ControlAddress Flag(string name) => new("scheduled-task", @"\RooIndustriesCompatFixture" + (name == "flag" ? "" : "-" + name), "enabled");
    public static TweakCatalog Flags(TweakCatalog catalog, params string[] names) => catalog with { Settings = [.. catalog.Settings, .. names.Select(name => catalog.Settings[0] with { Id = name, Name = name,
        Options = [new("off", "Off", [], Controls: [new(Flag(name), ControlValues.From(false))])] })] };
    public static TweakSelection Adapter(TweakCatalog catalog) => new("windows.150b88b3d0534e99", catalog.Settings.Single(item => item.Id == "windows.150b88b3d0534e99").Options.Single(option => option.Name == "Disabled").Id);
}
