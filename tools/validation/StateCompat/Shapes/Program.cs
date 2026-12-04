using System.Collections.Concurrent;
using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, off) = Row.Load(args[0]);
var on = off with { OptionId = catalog.Settings[0].Options.Single(option => option.Name == "Enabled").Id };
catalog = Row.Flags(catalog, "flag");
var windows = OperationFiles.Read<TweakCatalog>(Path.Combine(args[0], "backend/catalogs/windows-tweaks.json")).Settings;
TweakSelection Disabled(string id) => new(id, windows.Single(item => item.Id == id).Options.Single(option => option.Name == "Disabled").Id);
TweakSelection speakers = Disabled("windows.aaa540980436f504"), microphones = Disabled("windows.09f86440438b2b8e");
var audible = Row.Flags(catalog with { Settings = [.. catalog.Settings, .. windows.Where(item => item.Id == speakers.SettingId || item.Id == microphones.SettingId)] }, "flag2", "fresh");
string Json<T>(IEnumerable<T> items, Func<T, string> key) => JsonSerializer.Serialize(items.OrderBy(key, StringComparer.Ordinal), OperationFiles.Json);
TweakPlan? landed = null;
MemoryStore Newer(Devices controls)
{
    var store = new MemoryStore(controls, (plan, hash, memory) =>
    {
        var intended = plan.Controls!;
        ControlExecution.Apply(intended, memory.Controls, _ => { },
            (index, devices) => intended = ControlExecution.Intended(intended, index, devices));
        landed = plan with { Controls = intended };
        var next = TweakEngine.NextState(plan, hash, memory.ReadState());
        memory.Save(values => TweakReceipts.Store(next, values));
        return next;
    });
    store.Decode = bytes => TweakReceipts.Read(bytes, store.Value);
    return store;
}
bool Sound(ControlClaim claim) => claim.Target.Address.Kind == "audio-endpoint";
string? Back(MemoryStore store, string[] saved, string? again, bool reverse, string? unplug)
{
    var problems = new List<string>();
    try
    {
        uint? was = null;
        var unplugged = unplug is not null && store.Controls.Audio.Remove(unplug, out was);
        while (TweakReceipts.Pending(store.Values.GetValueOrDefault("Pending"),
            store.Values.GetValueOrDefault(TweakReceipts.PendingAudio), store.ReadState()) is { } journal)
        {
            var state = store.ReadState();
            var waiting = journal.Phase == "awaiting-restart" &&
                state?.History.Any(item => item.OperationId == journal.Plan.OperationId) == true;
            if (!waiting)
            {
                var undone = ControlExecution.Rollback(journal.Plan.Controls!, journal.Attempted, store.Controls);
                var owed = ControlPlanning.Owe(state, journal.Plan, undone);
                if (owed is not null) store.Save(values => TweakReceipts.Store(owed, values));
            }
            foreach (var name in new[] { "Pending", TweakReceipts.PendingAudio })
            {
                var same = store.Values.TryGetValue(name, out var bytes) &&
                    TweakReceipts.Operation(name, bytes) == journal.Plan.OperationId;
                if (same) store.Values.Remove(name);
            }
        }
        var listed = store.ReadState()!.Profiles;
        if (listed.FirstOrDefault(profile => profile.Id == again) is { } remade && remade.Controls?.Any(Sound) == true)
            problems.Add("merged the old audio into the profile the older PVU made again under the same name");
        if (unplugged) store.Controls.Audio[unplug!] = was;
        uint? Wanted(JsonElement value) => value.ValueKind == JsonValueKind.Null ? null : value.GetUInt32();
        var undid = listed.SelectMany(profile => profile.Controls ?? []).Where(Sound)
            .SelectMany(claim => claim.Desired.EnumerateObject())
            .Where(device => store.Controls.Audio.TryGetValue(device.Name, out var now) && now != Wanted(device.Value))
            .Select(device => device.Name).Distinct().ToArray();
        if (undid.Length > 0) problems.Add("recovery put back the saved audio of " + string.Join(", ", undid));
        var ids = listed.Select(profile => profile.Id).ToArray();
        foreach (var id in reverse ? ids.Reverse() : ids)
        {
            try
            {
                var plan = new TweakEngine(audible, store).Preview(id, []);
                if (plan.Controls is { Changes.Length: > 0 }) ControlExecution.Apply(plan.Controls, store.Controls, _ => { });
                var next = TweakEngine.NextState(plan, "back", store.ReadState());
                store.Save(values => TweakReceipts.Store(next, values));
            }
            catch (Exception error) { problems.Add("Undo " + id + ": " + error.Message); }
        }
        if (ids.Except(saved).ToArray() is { Length: > 0 } unknown)
            problems.Add("lists a profile nobody saved: " + string.Join(", ", unknown));
        var left = store.ReadState()!;
        if (left.Profiles.Length > 0 || left.Controls?.Length > 0 || store.Values.Count > 0 ||
            store.Controls.Flags.Values.Any(value => !value) || store.Controls.Live.Values.Any(value => !value) ||
            store.Controls.Audio.Values.Any(value => value is not null))
        {
            var audio = string.Join(",", store.Controls.Audio.Values.Select(value => value?.ToString() ?? "unset"));
            problems.Add("Undo of every listed profile left " + left.Profiles.Length + " profiles, " + (left.Controls?.Length ?? 0) +
                " held controls, values " + string.Join(",", store.Values.Keys) + ", flags " +
                string.Join(",", store.Controls.Flags.Values) + ", audio " + audio + ", adapters " +
                string.Join(",", store.Controls.Live.Values));
        }
    }
    catch (Exception error) { problems.Add(error.Message); }
    return problems.Count == 0 ? null : string.Join("; ", problems);
}
MemoryStore Loaded(byte[] state, Dictionary<string, byte[]> values, Dictionary<string, bool> flags,
    Dictionary<string, uint?> sound, Dictionary<string, bool> devices)
{
    var store = Newer(new(new(devices)));
    store.State = state;
    foreach (var (key, value) in values) store.Values[key] = value;
    foreach (var (key, value) in flags) store.Controls.Flags[key] = value;
    foreach (var (key, value) in sound) store.Controls.Audio[key] = value;
    return store;
}
if (args.Length > 2 && args[2] == "back")
{
    var wrong = 0;
    for (string? line; (line = Console.In.ReadLine()) is not null;)
    {
        if (line.Length == 0) continue;
        var item = JsonDocument.Parse(line).RootElement;
        T Get<T>(string key) => item.GetProperty(key).Deserialize<T>()!;
        var store = Loaded(item.GetProperty("state").GetBytesFromBase64(), Get<Dictionary<string, byte[]>>("values"),
            Get<Dictionary<string, bool>>("flags"), Get<Dictionary<string, uint?>>("sound"),
            Get<Dictionary<string, bool>>("devices"));
        var problem = Back(store, Get<string[]>("profiles"), Get<string?>("again"), false, Get<string?>("unplug"));
        if (problem is not null) wrong++;
        Console.WriteLine((problem is null ? "PASS " : "FAIL ") + Get<string>("file") + " back from " + Get<string>("reader") + ": " +
            (problem ?? "this build undoes everything the older PVU left"));
    }
    Console.WriteLine("Back in this build: " + wrong + " failures.");
    return wrong == 0 ? 0 : 1;
}
var output = Directory.CreateDirectory(args[1]).FullName;
var broken = new List<string>();
var manifest = new List<object>();
var journals = new List<byte[]>();
void Save(string name, byte[] bytes, Dictionary<string, bool> devices, Dictionary<string, bool>? expected, string older)
{
    if (!File.Exists(Path.Combine(output, name))) File.WriteAllBytes(Path.Combine(output, name), bytes);
    manifest.Add(new { file = name, devices, expected, older });
}
TweakState Commit(TweakPlan plan, string reviewHash, MemoryStore store)
{
    var previous = store.ReadState();
    if (plan.Controls is not { Changes.Length: > 0 }) return Keep(store, TweakEngine.NextState(plan, reviewHash, previous));
    var journal = new ControlJournal(plan, reviewHash, 0);
    void Write() => journals.Add(JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json));
    Write();
    try
    {
        ControlExecution.Apply(plan.Controls, store.Controls, attempted => { journal = journal with { Attempted = attempted }; Write(); },
            (index, devices) => { journal = journal with { Plan = journal.Plan with { Controls = ControlExecution.Intended(journal.Plan.Controls!, index, devices) } }; Write(); });
    }
    catch
    {
        Keep(store, ControlPlanning.Owe(previous, journal.Plan, ControlExecution.Rollback(journal.Plan.Controls!, journal.Attempted, store.Controls)));
        throw;
    }
    journal = journal with { Phase = "awaiting-restart", Boot = "boot:" + Guid.Empty.ToString("N") }; Write();
    return Keep(store, TweakEngine.NextState(plan, reviewHash, previous));
}
var step = 0;
TweakState Keep(MemoryStore store, TweakState? state)
{
    store.State = state is null ? null : TweakReceipts.Store(state, []);
    if (state is null) return state!;
    var gone = store.Controls.Seen.Except(store.Controls.Live.Keys).Order(StringComparer.Ordinal).ToArray();
    var identity = store.Controls.Versions.Count > 0;
    var devices = store.Controls.Live.Concat(gone.Select(device => KeyValuePair.Create(device, false))).ToDictionary();
    var versions = new Dictionary<string, string>(store.Controls.Versions);
    foreach (var device in identity ? gone : []) versions[device] = "rebound";
    var kept = identity && state.Profiles.SelectMany(profile => profile.Controls ?? []).Any(claim => gone.Any(device => claim.Desired.TryGetProperty(device, out _)));
    var name = "step-" + ++step + ".state";
    File.WriteAllBytes(Path.Combine(output, name), store.State!);
    manifest.Add(new { file = name, devices, expected = kept ? null : new Dictionary<string, bool>(), older = kept ? "refuses a saved state that keeps a gone device with an identity" : "never writes a rebound device",
        versions, untouched = identity ? gone : [], step = true });
    return state;
}
(MemoryStore Store, TweakEngine Engine) Fixture(Dictionary<string, bool> devices) { var store = new MemoryStore(new(devices), Commit); return (store, new(catalog, store)); }
void Attempt(Action action) { try { action(); } catch (IOException) { } catch (InvalidOperationException) { } }
Dictionary<string, bool> All(bool value, params string[] names) => names.ToDictionary(name => name, _ => value);

{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Commit(engine.Preview("p", [off]), "apply");
    store.Controls.Live.Remove("D2");
    var undo = engine.Preview("p", []);
    store.Commit(undo, "undo");
    Save("undo-kept.state", store.State!, new() { ["D1"] = true, ["D2"] = false }, All(true, "D1", "D2"), "restores the device once it is back");
    Save("undo-kept.state", store.State!, All(true, "D1"), All(true, "D1"), "releases a device that is still gone, as main does");
    Save("undo-kept.plan", JsonSerializer.SerializeToUtf8Bytes(undo, OperationFiles.Json), [], [], "reads the review");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2", "D3"));
    store.Controls.Refuse("D2", live => live.Live.Remove("D1"));
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    Save("rollback-owed.state", store.State!, new() { ["D1"] = false, ["D2"] = true, ["D3"] = true }, All(true, "D1", "D2", "D3"), "restores the device once it is back");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Controls.Versions["D1"] = "v1"; store.Controls.Versions["D2"] = "v1";
    store.Controls.Refuse("D2", live => live.Live.Remove("D1"));
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    Save("owed-identity.state", store.State!, new() { ["D1"] = false, ["D2"] = true }, null, "refuses an owed device that carries an identity, so it can't write a rebound device");
}
{
    var (store, engine) = Fixture(All(false, "D1", "D2", "D3"));
    store.Commit(engine.Preview("p", [off]), "apply");
    store.Controls.Refuse("D2", live => live.Live.Remove("D1"));
    Attempt(() => store.Commit(engine.Preview("p", [on]), "change"));
    Save("owned-change.state", store.State!, new() { ["D1"] = true, ["D2"] = false, ["D3"] = false }, All(false, "D1", "D2", "D3"), "restores the owned device's original");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Commit(engine.Preview("p", [off, new("flag", "off")]), "apply");
    Save("mixed.state", store.State!, All(false, "D1", "D2"), All(true, "D1", "D2"), "restores both rows");
}
string[] nics = ["{44444444-4444-4444-4444-444444444444}", "{55555555-5555-5555-5555-555555555555}"];
void Audible(string name, string older, Action<Func<string, TweakSelection[], TweakState>, MemoryStore> script,
    string? again = null, string[]? also = null, string? unplug = null, bool owed = false, int saves = 0)
{
    var controls = new Devices([]);
    controls.Audio["{0.0.0.00000000}.{11111111-2222-3333-4444-555555555555}"] = null;
    controls.Audio["{0.0.1.00000000}.{11111111-2222-3333-4444-666666666666}"] = null;
    var store = Newer(controls);
    var engine = new TweakEngine(audible, store);
    var saved = new List<string>();
    TweakState applied = null!;
    script((id, rows) => { saved.Add(id); return applied = store.Commit(engine.Preview(id, rows), "apply"); }, store);
    if (unplug is not null)
        saved.Add(OperationFiles.Deserialize<ControlJournal>(store.Values["Pending"]).Plan.ProfileId);
    var read = store.ReadState()!;
    string? Again(bool reverse) =>
        Back(Loaded(store.State!, store.Values, controls.Flags, controls.Audio, controls.Live), [.. saved], null,
            reverse, unplug);
    var problem = Json(read.Profiles, profile => profile.Id) != Json(applied.Profiles, profile => profile.Id) ||
        Json(read.Controls ?? [], held => held.Original.Id) != Json(applied.Controls ?? [], held => held.Original.Id)
        ? "the saved profiles don't read back as the ones that were applied" : Again(false) ?? Again(true);
    if (problem is not null) { broken.Add(name + " (this build): " + problem); Console.WriteLine("FAIL " + name + " in this build: " + problem); }
    File.WriteAllBytes(Path.Combine(output, name), store.State!);
    var profiles = saved.Append("fresh").Concat(also ?? []).Distinct();
    var journal = store.Values.ContainsKey("Pending");
    var devices = owed ? nics.ToDictionary(nic => nic, _ => true) : new Dictionary<string, bool>();
    manifest.Add(new { file = name, devices, expected = new Dictionary<string, bool>(), older,
        audio = true, values = store.Values, flags = controls.Flags, sound = controls.Audio, profiles, again, journal,
        unplug, owed, saves });
}
Audible("audio-mixed.state", "undoes the other setting; the audio left behind stays listed under p",
    (apply, _) => apply("p", [speakers, new("flag", "off")]));
Audible("namesake-plain.state", "undoes p and keeps the audio of the profile named p~audio", (apply, _) => { apply("p", [new("flag", "off")]); apply("p~audio", [speakers]); });
foreach (var (kind, rows) in new[] { ("audio", new[] { microphones }), ("flag", [new("flag2", "off")]) })
{
    Audible("namesake-" + kind + "-before.state", "undoes p and a " + kind + " profile named p~audio saved before it", (apply, _) => { apply("p~audio", rows); apply("p", [speakers, new("flag", "off")]); });
    Audible("namesake-" + kind + "-after.state", "undoes p and a " + kind + " profile named p~audio saved after it", (apply, _) => { apply("p", [speakers, new("flag", "off")]); apply("p~audio", rows); });
}
Audible("long-name.state", "undoes the rest of a profile with a 100-character name", (apply, _) => apply(new string('n', 100), [speakers, new("flag", "off")]));
Audible("recreated.state", "undoes p, then saves a different profile under the same name p",
    (apply, _) => apply("p", [speakers, new("flag", "off")]), "p", ["p (audio)"]);
var headphones = new string('n', 91) + "\U0001F3A7 final";
Audible("recreated-emoji.state", "undoes a profile whose 99-unit name ends in an emoji, then saves another under it",
    (apply, _) => apply(headphones, [speakers, new("flag", "off")]), headphones, [new string('n', 91) + " (audio)"]);
Audible("history-only.state", "loads audio that is only in history and never acts on it", (apply, _) =>
{
    apply("p", [speakers, new("flag", "off")]);
    apply("p", [new("flag", "off")]);
});
void Interrupted(Func<string, TweakSelection[], TweakState> apply, MemoryStore store)
{
    apply("q", [new("flag2", "off")]);
    var plan = new TweakEngine(audible, store).Preview("p", [speakers, new("flag", "off")]);
    var journal = new ControlJournal(plan, "apply", 0);
    var after = store.ReadState()!.History.Last().OperationId;
    void Write()
    {
        var values = new Dictionary<string, byte[]>();
        store.Values["Pending"] = TweakReceipts.Journal(journal, values, after);
        if (values.TryGetValue(TweakReceipts.PendingAudio, out var sound)) store.Values[TweakReceipts.PendingAudio] = sound;
        else store.Values.Remove(TweakReceipts.PendingAudio);
    }
    Write();
    ControlExecution.Apply(plan.Controls!, store.Controls, attempted =>
    {
        journal = journal with { Attempted = attempted };
        Write();
    }, (index, devices) =>
    {
        var intended = ControlExecution.Intended(journal.Plan.Controls!, index, devices);
        journal = journal with { Plan = journal.Plan with { Controls = intended } };
        Write();
    });
}
Audible("interrupted.state", "puts back the other setting of an apply cut short and keeps its audio journal",
    Interrupted);
Audible("interrupted-again.state", "recovers an apply cut short, then saves a different profile under the same name p",
    Interrupted, "p", ["p (audio)"], "{0.0.0.00000000}.{11111111-2222-3333-4444-555555555555}");
Audible("owed-pending.state", "recovers p cut short, then recovers an adapter apply under p whose adapter is gone",
    Interrupted, "p", ["p (audio)"], "{0.0.0.00000000}.{11111111-2222-3333-4444-555555555555}", owed: true);
Audible("owed-saved.state", "keeps an audio-only p, then recovers an adapter apply under p whose adapter is gone",
    (apply, _) => apply("p", [speakers]), "p", ["p (audio)"], owed: true);
Audible("restarted.state", "finishes the restart check of p, then saves 128 times so p's apply leaves history",
    (apply, store) =>
    {
        var after = store.ReadState()?.History.LastOrDefault()?.OperationId;
        apply("p", [speakers, new("flag", "off")]);
        var boot = "boot:" + Guid.Empty.ToString("N");
        var journal = new ControlJournal(landed!, "apply", landed!.Controls!.Changes.Length, "awaiting-restart", boot);
        var values = new Dictionary<string, byte[]>();
        store.Values["Pending"] = TweakReceipts.Journal(journal, values, after);
        foreach (var (key, bytes) in values) store.Values[key] = bytes;
    }, saves: 128);
Audible("shared-endpoints.state", "restores p and applies a fresh profile when p and q disabled speakers over different endpoints", (apply, store) =>
{
    apply("p", [speakers, new("flag", "off")]);
    store.Controls.Audio["{0.0.0.00000000}.{11111111-2222-3333-4444-777777777777}"] = null;
    apply("q", [speakers, new("flag2", "off")]);
});
{
    var controls = new Devices([]);
    controls.Audio["{0.0.0.00000000}.{11111111-2222-3333-4444-555555555555}"] = null;
    controls.Audio["{0.0.1.00000000}.{11111111-2222-3333-4444-666666666666}"] = null;
    var store = Newer(controls);
    var engine = new TweakEngine(audible, store);
    (Dictionary<string, byte[]>, string) Saved(string id, TweakSelection[] rows)
    {
        store.Commit(engine.Preview(id, rows), "apply");
        return (new(store.Values) { ["State"] = store.State! }, Json(store.ReadState()!.Profiles, profile => profile.Id));
    }
    var (first, firstRead) = Saved("p", [speakers, new("flag", "off")]);
    var (second, secondRead) = Saved("q", [microphones]);
    var orders = 0;
    string? torn = null;
    for (var at = 1; torn is null; at++)
    {
        var registry = first;
        var reads = 0;
        byte[]? Read(string name)
        {
            if (++reads == at) registry = second;
            return registry.GetValueOrDefault(name);
        }
        var read = TweakReceipts.Settled(() => Read("State") is { } bytes ? new("State", 3, bytes) : null,
            value => TweakReceipts.Read(value!.Bytes, Read));
        var profiles = Json(read!.Profiles, profile => profile.Id);
        if (profiles != firstRead && profiles != secondRead)
            torn = "a save before read " + at + " gave profiles " + string.Join(", ", read.Profiles.Select(profile => profile.Id));
        if (reads < at) break;
        orders++;
    }
    if (torn is not null) broken.Add("audio-order.state (this build): " + torn);
    Console.WriteLine(torn is null
        ? "PASS a save before any of the reader's " + orders + " reads leaves it reading one receipt with its own audio"
        : "FAIL audio-order in this build: one receipt was read with another's audio: " + torn);
    var spins = 0;
    var flip = false;
    byte[]? Flip(string name)
    {
        if (++spins > 100000) throw new TimeoutException("it was still reading after 100000 reads");
        if (name == "State") flip = !flip;
        return (flip ? first : second).GetValueOrDefault(name);
    }
    string endless;
    try
    {
        TweakReceipts.Settled(() => Flip("State") is { } bytes ? new("State", 3, bytes) : null,
            value => TweakReceipts.Read(value!.Bytes, Flip));
        endless = "it returned a read";
    }
    catch (Exception error) { endless = error.GetType().Name + ": " + error.Message; }
    var busy = endless == "IOException: Another Windows settings operation is in progress.";
    if (!busy) broken.Add("audio-endless.state (this build): " + endless);
    Console.WriteLine(busy
        ? "PASS a writer that never stops ends the read after " + spins + " reads with the busy message"
        : "FAIL audio-endless in this build: with a writer that never stops, " + endless);
}
{
    journals.Clear();
    var (store, engine) = Fixture(All(true, "D1", "D2", "D3"));
    store.Controls.Refuse("D2", live => live.Blocked = true);
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    for (var index = 0; index < journals.Count; index++)
    {
        var journal = OperationFiles.Deserialize<ControlJournal>(journals[index]);
        var name = "interrupted-" + index + ".pending";
        if (journal.Attempted == 0) { Save(name, journals[index], All(true, "D1", "D2", "D3"), All(true, "D1", "D2", "D3"), "writes nothing"); continue; }
        Save(name, journals[index], new() { ["D1"] = false, ["D2"] = true, ["D3"] = false }, new() { ["D1"] = true, ["D2"] = true, ["D3"] = false }, "puts back the named device and keeps another program's value");
        Save(name, journals[index], new() { ["D1"] = true, ["D2"] = true, ["D3"] = false }, new() { ["D1"] = true, ["D2"] = true, ["D3"] = false }, "keeps another program's value before the setter ran");
        Save(name, journals[index], new() { ["D1"] = false, ["D2"] = true, ["D3"] = true, ["D4"] = true }, null, "stays pending when devices appeared, as main does");
    }
}
{
    journals.Clear();
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Commit(engine.Preview("p", [off]), "apply");
    Save("awaiting-restart.pending", journals[^1], All(false, "D1", "D2"), All(false, "D1", "D2"), "waits for the restart check and writes no device");
}
var failures = new ConcurrentBag<string>();
var readers = new ConcurrentDictionary<string, byte>();
var address = catalog.Settings.Single(item => item.Id == Row.Adapter(catalog).SettingId).Options[0].Controls![0].Address;
var depth = args.Length > 2 ? int.Parse(args[2]) : 7;
string[] adapters = ["{11111111-1111-1111-1111-111111111111}", "{22222222-2222-2222-2222-222222222222}", "{33333333-3333-3333-3333-333333333333}"];
Explore("adapter", Row.Adapter(catalog), adapters, true);
Explore("power", off, ["D1", "D2", "D3"], false);
void Explore(string label, TweakSelection choice, string[] names, bool identity)
{
    var start = new Node(null, names[..2].ToDictionary(name => name, _ => true), new() { [names[2]] = true }, identity ? names.ToDictionary(name => name, _ => "v1") : [], [], "", false);
    var known = new ConcurrentDictionary<string, byte> { [Key(start)] = 0 }; var level = new List<Node> { start }; var states = 0;
    for (var round = 0; round < depth; round++)
    {
        var next = new ConcurrentBag<Node>();
        Parallel.ForEach(level, node =>
        {
            foreach (var op in Ops(node, identity))
                if (Step(node, op, choice) is { } child && known.TryAdd(Key(child), 0))
                {
                    next.Add(child);
                    if (child.State is not null) Verify(child, label + "-" + Interlocked.Increment(ref states) + ".state", identity);
                }
        });
        level = [.. next];
    }
    Console.WriteLine("Every order, " + label + ": depth " + depth + ", " + known.Count + " distinct device and record states, " + states + " saved states checked.");
}
IEnumerable<string> Ops(Node node, bool identity) => ["apply p", "apply q", "undo p", "undo q",
    .. node.Away.Keys.Select(device => "attach " + device), .. node.Live.Keys.Select(device => "remove " + device),
    .. identity ? node.Live.Keys.Select(device => "rebind " + device).Concat(node.Away.Keys.Select(device => "return " + device)) : []];
Node? Step(Node node, string op, TweakSelection choice)
{
    Dictionary<string, bool> live = new(node.Live), away = new(node.Away); Dictionary<string, string> versions = new(node.Versions), pvu = new(node.Pvu);
    var device = op.Split(' ')[1];
    switch (op.Split(' ')[0])
    {
        case "attach": live[device] = away[device]; away.Remove(device); return node with { Live = live, Away = away, Trail = node.Trail + op + "; " };
        case "remove": away[device] = live[device]; live.Remove(device); return node with { Live = live, Away = away, Trail = node.Trail + op + "; " };
        case "rebind": versions[device] = versions[device] == "v1" ? "v2" : "v1"; return node with { Versions = versions, Trail = node.Trail + op + "; " };
        case "return": versions[device] = versions[device] == "v1" ? "v2" : "v1"; live[device] = away[device]; away.Remove(device);
            return node with { Live = live, Away = away, Versions = versions, Trail = node.Trail + op + "; " };
    }
    var store = Store(node.State, live, versions);
    var undo = op.StartsWith("undo", StringComparison.Ordinal);
    if (undo && store.ReadState()?.Profiles.Any(profile => profile.Id == device) != true) return null;
    TweakPlan plan;
    try
    {
        plan = new TweakEngine(catalog, store).Preview(device, undo ? [] : [choice]);
        if (plan.Controls is { Changes.Length: > 0 }) ControlExecution.Apply(plan.Controls, store.Controls, _ => { });
    }
    catch (Exception error) when (error is InvalidDataException or InvalidOperationException) { return null; }
    catch (Exception error) { failures.Add(error.GetType().Name + " " + error.Message + " after: " + node.Trail + op); return null; }
    foreach (var written in store.Controls.Written)
    {
        if (undo && (!node.Pvu.TryGetValue(written, out var at) || at != (versions.GetValueOrDefault(written) ?? "")))
            failures.Add("Undo wrote " + written + " (identity " + versions.GetValueOrDefault(written) + ") after: " + node.Trail + op);
        if (store.Controls.Live[written]) pvu.Remove(written); else pvu[written] = versions.GetValueOrDefault(written) ?? "";
    }
    var saved = TweakReceipts.Store(TweakEngine.NextState(plan, "order", store.ReadState()), []);
    return new(saved, new(store.Controls.Live), away, versions, pvu, node.Trail + op + "; ", Keeps(saved, store.Controls.Live, away, versions) && node.Versions.Count > 0);
}
bool Keeps(byte[] state, Dictionary<string, bool> live, Dictionary<string, bool> away, Dictionary<string, string> versions)
{
    var claims = OperationFiles.Deserialize<TweakState>(state).Profiles.SelectMany(profile => profile.Controls ?? []).ToArray();
    var read = Store(null, live, versions).Controls.Read(address);
    bool Covers(ControlClaim claim, string device) => claim.Desired.ValueKind == JsonValueKind.Object && claim.Desired.TryGetProperty(device, out _);
    var moved = live.Keys.Where(device => claims.Any(claim => Covers(claim, device)) &&
        claims.Where(claim => Covers(claim, device)).Select(claim => ControlValues.Segment(claim.Target.Binding, device)).FirstOrDefault(found => found is not null) != ControlValues.Segment(read.Binding, device));
    var gone = away.Keys.Concat(moved).ToArray();
    return claims.Any(claim => gone.Any(device => Covers(claim, device)));
}
void Verify(Node node, string name, bool identity)
{
    var refuse = node.Kept;
    var all = node.Live.Concat(node.Away).ToDictionary();
    var versions = new Dictionary<string, string>(node.Versions);
    foreach (var device in node.Away.Keys.Where(_ => identity)) versions[device] = versions[device] == "v1" ? "v2" : "v1";
    var untouched = node.Pvu.Where(item => versions.GetValueOrDefault(item.Key) is { } now && now != item.Value).Select(item => item.Key).Order(StringComparer.Ordinal).ToArray();
    if (readers.TryAdd(Key(node with { Live = all, Away = [], Versions = versions, Pvu = untouched.ToDictionary(device => device, device => "") }), 0))
        Console.WriteLine("CASE " + JsonSerializer.Serialize(new { file = name, state = JsonDocument.Parse(node.State!).RootElement, devices = all, expected = refuse ? null : new Dictionary<string, bool>(), older = refuse ? "refuses a saved state that keeps a gone or rebound device with an identity" : "never writes a rebound device",
        versions, untouched = refuse ? untouched : [], since = refuse ? [] : untouched, step = true, trail = node.Trail }));
    var back = Store(node.State, all, node.Versions.ToDictionary(item => item.Key, item => node.Pvu.GetValueOrDefault(item.Key) ?? item.Value));
    try
    {
        foreach (var profile in back.ReadState()!.Profiles.Select(profile => profile.Id).ToArray())
        {
            var plan = new TweakEngine(catalog, back).Preview(profile, []);
            if (plan.Controls is { Changes.Length: > 0 }) ControlExecution.Apply(plan.Controls, back.Controls, _ => { });
            back.State = TweakReceipts.Store(TweakEngine.NextState(plan, "back", back.ReadState()), []);
        }
        if (back.ReadState()!.Profiles.Length > 0 || back.Controls.Live.Values.Any(value => !value)) failures.Add("The way back was lost (" + back.Controls.Show() + ") after: " + node.Trail);
    }
    catch (Exception error) { failures.Add("Undo failed with every device back (" + error.Message + ") after: " + node.Trail); }
}
MemoryStore Store(byte[]? state, Dictionary<string, bool> live, Dictionary<string, string> versions)
{
    var store = new MemoryStore(new(new(live))) { State = state };
    foreach (var (device, version) in versions) store.Controls.Versions[device] = version;
    return store;
}
static string Key(Node node) => (node.State is null ? "" : JsonSerializer.Serialize(OperationFiles.Deserialize<TweakState>(node.State) with { Revision = "", History = [] }, OperationFiles.Json)) +
    JsonSerializer.Serialize(new object[] { node.Live.OrderBy(item => item.Key), node.Away.OrderBy(item => item.Key), node.Versions.OrderBy(item => item.Key), node.Pvu.OrderBy(item => item.Key), node.Kept });
File.WriteAllText(Path.Combine(output, "manifest.json"), JsonSerializer.Serialize(manifest));
foreach (var failure in failures.Take(20)) Console.WriteLine("FAIL " + failure);
if (failures.Count + broken.Count > 0) { Console.WriteLine(failures.Count + " every-order failures, " + broken.Count + " saved shapes this build can't undo."); return 1; }
Console.WriteLine("Wrote " + manifest.Count + " saved shape cases.");
return 0;

sealed record Node(byte[]? State, Dictionary<string, bool> Live, Dictionary<string, bool> Away, Dictionary<string, string> Versions, Dictionary<string, string> Pvu, string Trail, bool Kept);
