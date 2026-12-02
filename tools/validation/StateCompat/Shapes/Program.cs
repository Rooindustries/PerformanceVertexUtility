using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, off) = Row.Load(args[0]);
var on = off with { OptionId = catalog.Settings[0].Options.Single(option => option.Name == "Enabled").Id };
var flag = new ControlAddress("scheduled-task", @"\RooIndustriesCompatFixture", "enabled");
catalog = catalog with { Settings = [.. catalog.Settings, catalog.Settings[0] with { Id = "flag", Name = "flag",
    Options = [new("off", "Off", [], Controls: [new(flag, ControlValues.From(false))])] }] };
var output = Directory.CreateDirectory(args[1]).FullName;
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
    var adapter = Row.Adapter(catalog);
    var (store, engine) = Fixture(All(true, "{11111111-1111-1111-1111-111111111111}", "{22222222-2222-2222-2222-222222222222}"));
    foreach (var device in store.Controls.Live.Keys) store.Controls.Versions[device] = "PCI\\FIXTURE:v1:Fixture adapter";
    store.Commit(engine.Preview("p", [adapter]), "apply");
    store.Controls.Live.Remove("{22222222-2222-2222-2222-222222222222}");
    store.Commit(engine.Preview("p", []), "undo");
    store.Commit(engine.Preview("q", [adapter]), "other");
    store.Commit(engine.Preview("q", []), "undo other");
    Save("kept-adapter-after-other-undo.state", store.State!, new() { ["{11111111-1111-1111-1111-111111111111}"] = true, ["{22222222-2222-2222-2222-222222222222}"] = false }, null,
        "refuses a kept adapter after another profile is undone");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Controls.Versions["D1"] = "v1"; store.Controls.Versions["D2"] = "v1";
    store.Controls.Refuse("D2", live => live.Live.Remove("D1"));
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    Save("owed-identity.state", store.State!, new() { ["D1"] = false, ["D2"] = true }, null, "refuses an owed device that carries an identity, so it can't write a rebound device");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Controls.Versions["D1"] = "v1"; store.Controls.Versions["D2"] = "v1";
    store.Commit(engine.Preview("p", [off]), "apply");
    store.Controls.Live.Remove("D2");
    store.Commit(engine.Preview("p", []), "undo");
    Save("kept-identity.state", store.State!, new() { ["D1"] = true, ["D2"] = false }, null, "refuses a kept device that carries an identity, so it can't write a rebound device");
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
    store.Commit(engine.Preview("p", [off]), "apply");
    store.Controls.Live.Remove("D2");
    store.Commit(engine.Preview("p", []), "undo");
    store.Commit(engine.Preview("q", [off]), "other");
    Save("shared-row.state", store.State!, All(false, "D1"), null, "refuses a row two profiles own on different devices");
}
{
    var (store, engine) = Fixture(All(true, "D1", "D2"));
    store.Commit(engine.Preview("p", [off, new("flag", "off")]), "apply");
    Save("mixed.state", store.State!, All(false, "D1", "D2"), All(true, "D1", "D2"), "restores both rows");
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
File.WriteAllText(Path.Combine(output, "manifest.json"), JsonSerializer.Serialize(manifest));
Console.WriteLine("Wrote " + manifest.Count + " saved shape cases.");
