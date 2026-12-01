using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, off) = Row.Load(args[0]);
var output = Directory.CreateDirectory(args[1]).FullName;
var manifest = new List<object>();
var journals = new List<byte[]>();
void Save(string name, byte[] bytes, Dictionary<string, bool> devices, Dictionary<string, bool> expected)
{
    File.WriteAllBytes(Path.Combine(output, name), bytes);
    manifest.Add(new { file = name, devices, expected });
}
TweakState Commit(TweakPlan plan, string reviewHash, MemoryStore store)
{
    var previous = store.ReadState();
    if (plan.Controls is not { Changes.Length: > 0 }) return Keep(store, TweakEngine.NextState(plan, reviewHash, previous));
    var journal = new ControlJournal(plan with { Controls = ControlExecution.Track(plan.Controls) }, reviewHash, 0);
    var attempt = new List<byte[]>();
    void Write() => attempt.Add(JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json));
    Write();
    try
    {
        ControlExecution.Apply(plan.Controls, store.Controls, attempted => { journal = journal with { Attempted = attempted }; Write(); },
            (index, device) => { journal = journal with { Plan = journal.Plan with { Controls = ControlExecution.Written(journal.Plan.Controls!, index, device) } }; Write(); });
    }
    catch
    {
        journals.AddRange(attempt);
        var unreachable = ControlExecution.Rollback(journal.Plan.Controls!, journal.Attempted, store.Controls);
        Keep(store, ControlPlanning.Owe(previous, journal.Plan, unreachable));
        throw;
    }
    journals.AddRange(attempt);
    return Keep(store, TweakEngine.NextState(plan, reviewHash, previous));
}
static TweakState Keep(MemoryStore store, TweakState? state) { store.State = state is null ? null : TweakEngine.SerializeState(state); return state!; }
(MemoryStore Store, TweakEngine Engine) Fixture(Dictionary<string, bool> devices) { var store = new MemoryStore(new(devices), Commit); return (store, new(catalog, store)); }
void Attempt(Action action) { try { action(); } catch (IOException) { } catch (InvalidOperationException) { } }

{
    var (store, engine) = Fixture(new() { ["D1"] = true, ["D2"] = true });
    store.Commit(engine.Preview("p", [off]), "apply");
    store.Controls.Live.Remove("D2");
    var undo = engine.Preview("p", []);
    store.Commit(undo, "undo");
    Save("undo-kept.state", store.State!, new() { ["D1"] = true, ["D2"] = false }, new() { ["D1"] = true, ["D2"] = true });
    Save("undo-kept.plan", JsonSerializer.SerializeToUtf8Bytes(undo, OperationFiles.Json), [], []);
}
{
    var (store, engine) = Fixture(new() { ["D1"] = true, ["D2"] = true, ["D3"] = true });
    store.Controls.Refuse("D2", live => live.Live.Remove("D1"));
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    Save("rollback-owed.state", store.State!, new() { ["D1"] = false, ["D2"] = true, ["D3"] = true }, new() { ["D1"] = true, ["D2"] = true, ["D3"] = true });
}
{
    journals.Clear();
    var (store, engine) = Fixture(new() { ["D1"] = true, ["D2"] = true, ["D3"] = true });
    store.Controls.Refuse("D2", live => live.Blocked = true);
    Attempt(() => store.Commit(engine.Preview("p", [off]), "apply"));
    for (var index = 0; index < journals.Count; index++)
    {
        var journal = OperationFiles.Deserialize<ControlJournal>(journals[index]);
        var written = journal.Attempted > 0 && journal.Plan.Controls!.Changes[0].Fields is ["D1"];
        Save("interrupted-" + index + ".pending", journals[index], new() { ["D1"] = !written, ["D2"] = true, ["D3"] = !written }, new() { ["D1"] = true, ["D2"] = true, ["D3"] = !written });
    }
}
File.WriteAllText(Path.Combine(output, "manifest.json"), JsonSerializer.Serialize(manifest));
Console.WriteLine("Wrote " + manifest.Count + " saved shapes.");

