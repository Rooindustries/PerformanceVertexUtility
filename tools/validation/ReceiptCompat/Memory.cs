using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

delegate byte[] SaveState(TweakState state, Dictionary<string, byte[]> stored);
delegate TweakState LoadState(byte[] bytes, Dictionary<string, byte[]> stored);

sealed class MemoryStore(SaveState save, LoadState load) : ITweakStore
{
    public const string Sid = "S-1-5-21-111111111-222222222-333333333-1001";
    public static readonly TweakContext Fixture = new(new("FIXTURE-PC", Sid), "fixture:memory", 26100, "Professional");
    public byte[]? State { get; set; }
    public Dictionary<string, byte[]> Stored { get; set; } = [];
    public Dictionary<string, RegistryValueData> Values { get; set; } = [];
    public Dictionary<string, TweakControlRead> Controls { get; set; } = [];
    public TweakContext Context => Fixture;
    public TweakState? ReadState() => State is null ? null : load(State, Stored);
    static string Key(RegistryAddress address) =>
        (address.Hive == "CurrentUser" ? @"\REGISTRY\USER\" + Sid + @"\" : @"\REGISTRY\MACHINE\") + address.KeyPath;
    static string Name(RegistryAddress address) => (Key(address) + "|" + address.ValueName).ToUpperInvariant();
    public TweakRead Read(RegistryAddress address) => new()
    {
        Address = address, NativeKey = Key(address), KeyExists = true, MissingKeys = [],
        Value = Values.GetValueOrDefault(Name(address)),
    };
    public void Put(RegistryAddress address, RegistryValueData? value)
    {
        if (value is null) Values.Remove(Name(address));
        else Values[Name(address)] = value;
    }
    public TweakAssignment[] Resolve(TweakAssignment assignment) => [assignment];
    public void CheckRequirement(string requirement) { }
    public TweakControlRead ReadControl(ControlAddress address) => Controls[address.Key];
    public bool[] Writable((TweakRead Target, RegistryValueData?[] Values)[] changes) => changes.Select(_ => true).ToArray();
    public TweakState Commit(TweakPlan plan, string reviewHash)
    {
        var next = TweakEngine.NextState(plan, reviewHash, ReadState());
        foreach (var change in plan.Changes) Put(change.Before.Address, change.After);
        foreach (var change in plan.Controls?.Changes ?? [])
            Controls[change.Before.Address.Key] = change.Before with { Value = change.After };
        Keep(next);
        return next;
    }
    public void Keep(TweakState state)
    {
        Stored = [];
        State = save(state, Stored);
    }
    public TweakState Apply(TweakCatalog catalog, string id, params TweakSelection[] picks) =>
        Commit(new TweakEngine(catalog, this).Preview(id, picks), "review-" + id);
    public void Undo(TweakCatalog catalog)
    {
        foreach (var id in ReadState()?.Profiles.Select(profile => profile.Id).ToArray() ?? []) Apply(catalog, id);
    }
    public Saved Save(string original, Dictionary<string, RegistryValueData> before,
        Dictionary<string, TweakControlRead> controls, byte[]? journal, int outside)
    {
        var expect = Stored.Count == 0 ? "restore" : "refuse";
        return new(original, State, Stored, Values, Controls, before, controls, expect, journal, outside);
    }
}

sealed record Saved(string Original, byte[]? State, Dictionary<string, byte[]> Stored,
    Dictionary<string, RegistryValueData> Values, Dictionary<string, TweakControlRead> Controls,
    Dictionary<string, RegistryValueData> Before,
    Dictionary<string, TweakControlRead> BeforeControls, string Expect, byte[]? Journal, int Outside)
{
    public MemoryStore Open(SaveState save, LoadState load) =>
        new(save, load) { State = State, Stored = new(Stored), Values = new(Values), Controls = new(Controls) };
    public bool Restored(MemoryStore store, Func<RegistryValueData, RegistryValueData> outside)
    {
        var controls = store.Controls.Keys.Order().SequenceEqual(BeforeControls.Keys.Order())
            && store.Controls.All(item => item.Value.Same(BeforeControls[item.Key]));
        var values = store.Values.Keys.Order().SequenceEqual(Before.Keys.Order())
            && store.Values.All(item => RegistryNative.SameValue(item.Value, outside(Before[item.Key])));
        return store.ReadState()?.Profiles is null or { Length: 0 } && controls && values;
    }
}

static class Shapes
{
    public const string Windowed = "windows.2d6f1c41f1387e03";
    public const string Vrr = "windows.670228df8894e32e";
    public const string News = "windows.1685f7eddddce555";
    public const string Bits = "windows.bdee78b3d81a9425";
    public static TweakCatalog Catalog(string repo)
    {
        var full = OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));
        var rows = full.Settings.Where(setting => setting.Id is Windowed or Vrr or News or Bits).ToArray();
        return full with { Settings = rows, Presets = [], Incompatible = null };
    }
    public static TweakSelection Pick(TweakCatalog catalog, string id, string name) =>
        new(id, catalog.Settings.Single(setting => setting.Id == id).Options.Single(option => option.Name == name).Id);
    public static RegistryAddress Dx(TweakCatalog catalog) =>
        catalog.Settings.Single(setting => setting.Id == Windowed).Options[0].Changes[0].Address;
    public static RegistryValueData Text(RegistryAddress address, string text) =>
        new(address.ValueName!, 1, Encoding.Unicode.GetBytes(text + "\0"));
    public static string? Text(RegistryValueData? value) =>
        value is { Type: 1 } ? Encoding.Unicode.GetString(value.Bytes)[..^1] : null;
    public static RegistryValueData Grow(RegistryValueData value, int outside)
    {
        if (Text(value) is not { } text || !text.Contains("Outside=")) return value;
        var pieces = text.Split(';').Select(piece =>
            piece.StartsWith("Outside=", StringComparison.Ordinal) ? "Outside=" + new string('x', outside) : piece);
        return new(value.Name, 1, Encoding.Unicode.GetBytes(string.Join(';', pieces) + "\0"));
    }
    public static void GrowOutside(MemoryStore store, TweakCatalog catalog, int outside)
    {
        var dx = Dx(catalog);
        store.Put(dx, Grow(store.Read(dx).Value!, outside));
    }
    public static Dictionary<string, Saved> Write(TweakCatalog catalog, Func<MemoryStore> make,
        Func<ControlJournal, byte[]> journal)
    {
        var dx = Dx(catalog);
        var service = catalog.Settings.Single(setting => setting.Id == Bits).Options[0].Controls![0].Address;
        var on = Pick(catalog, Windowed, "On");
        var vrr = Pick(catalog, Vrr, "On");
        var off = Pick(catalog, News, "Off (0)");
        var manual = Pick(catalog, Bits, "Manual");
        var shapes = new Dictionary<string, Saved>();
        void Shape(string name, string original, Action<MemoryStore> run, Func<MemoryStore, byte[]?>? record = null,
            int outside = 3500000)
        {
            var store = make();
            store.Put(dx, Text(dx, original));
            var bits = new TweakControlRead(service, "service:fixture:bits", "fixture-binding", ControlValues.From(2));
            store.Controls[service.Key] = bits;
            var before = new Dictionary<string, RegistryValueData>(store.Values);
            var controls = new Dictionary<string, TweakControlRead>(store.Controls);
            try { run(store); }
            catch (InvalidDataException error)
            {
                Console.WriteLine("SKIP " + name + ": " + error.Message);
                return;
            }
            shapes[name] = store.Save(original, before, controls, record?.Invoke(store), outside);
        }
        const string small = "SwapEffectUpgradeEnable=0;Outside=a;";
        Shape("single", small, store => store.Apply(catalog, "profile-a", on, off));
        Shape("shared", small, store =>
        {
            store.Apply(catalog, "profile-a", on);
            store.Apply(catalog, "profile-b", vrr);
        });
        Shape("undone", small, store =>
        {
            store.Apply(catalog, "profile-a", on);
            store.Apply(catalog, "profile-b", vrr);
            store.Apply(catalog, "profile-c", manual);
            store.Apply(catalog, "profile-a");
        });
        var large = "SwapEffectUpgradeEnable=0;Outside=" + new string('a', 500000) + ";";
        Shape("large", large, store => store.Apply(catalog, "profile-a", on));
        Shape("held", small, store =>
        {
            store.Apply(catalog, "profile-a", on);
            store.Apply(catalog, "profile-b", vrr);
            GrowOutside(store, catalog, 3500000);
            store.Apply(catalog, "profile-a");
        });
        Shape("duplicates", small, store =>
        {
            store.Apply(catalog, "profile-a", on);
            store.Apply(catalog, "profile-b", vrr);
            var state = store.ReadState()!;
            state = state with { History = [state.History[^1]] };
            var parent = dx with { Kind = "key", ValueName = null };
            var key = new TweakCreatedKey(parent, store.Read(dx).NativeKey, new string('0', 64));
            TweakState Repeated(int count) => state with { CreatedKeys = [.. Enumerable.Repeat(key, count)] };
            long Size(int count) => JsonSerializer.SerializeToUtf8Bytes(Repeated(count), OperationFiles.Json).Length;
            var each = (Size(1001) - Size(1)) / 1000;
            var count = (int)((8 * 1024 * 1024 - Size(0)) / each);
            while (Size(count) > 8 * 1024 * 1024) count--;
            store.Keep(Repeated(count));
        }, outside: 400);
        Shape("journal", small, _ => { },
            store => journal(new(new TweakEngine(catalog, store).Preview("profile-j", [on, manual]), "review-j", 1)));
        return shapes;
    }
    public static void Write(string folder, Dictionary<string, Saved> shapes)
    {
        Directory.CreateDirectory(folder);
        foreach (var (name, saved) in shapes)
            File.WriteAllBytes(Path.Combine(folder, name + ".json"), JsonSerializer.SerializeToUtf8Bytes(saved));
    }
    public static IEnumerable<(string Name, Saved Saved)> Read(string folder) => Directory.GetFiles(folder, "*.json")
        .Order(StringComparer.Ordinal)
        .Select(path => (Path.GetFileNameWithoutExtension(path), Load(path)));
    static Saved Load(string path) => JsonSerializer.Deserialize<Saved>(File.ReadAllText(path))!;
}
