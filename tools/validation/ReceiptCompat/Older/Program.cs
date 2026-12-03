using System.Text.Json;
using RooIndustries.Optimizer;

var (repo, output, fresh, refused) = (args[0], args[1], args[2], args[3].Split(','));
var catalog = Shapes.Catalog(repo);
static byte[] Save(TweakState state, Dictionary<string, byte[]> stored) => TweakEngine.SerializeState(state);
static TweakState Load(byte[] bytes, Dictionary<string, byte[]> stored)
{
    var state = OperationFiles.Deserialize<TweakState>(bytes);
    TweakEngine.ValidateState(state, MemoryStore.Fixture);
    return state;
}
static byte[] Journal(ControlJournal journal) => JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json);
var shapes = Shapes.Write(catalog, () => new(Save, Load), Journal);
Shapes.Write(output, shapes);
Console.WriteLine("Wrote " + string.Join(", ", shapes.Keys));
var failures = 0;
foreach (var (name, saved) in Shapes.Read(fresh))
{
    string outcome;
    MemoryStore? store = null;
    try
    {
        if (saved.Journal is { } journal)
        {
            var read = OperationFiles.Deserialize<ControlJournal>(journal);
            var whole = read.Plan.Context.Owner == MemoryStore.Fixture.Owner && read.Plan.Controls is { Changes.Length: 1 };
            outcome = whole ? "restore" : "wrong";
        }
        else
        {
            store = saved.Open(Save, Load);
            store.Undo(catalog);
            outcome = saved.Restored(store, value => value) ? "restore" : "wrong";
        }
        var said = outcome == "restore" ? "reads it and Undo restores every value" : "reads it but Undo does not restore";
        Console.WriteLine("READ " + name + ": " + said);
    }
    catch (Exception error)
    {
        outcome = store is null || Unchanged(store, saved) ? "refuse" : "changed";
        Console.WriteLine("REFUSED " + name + ": " + error.GetType().Name + ": " + error.Message);
    }
    var expected = refused.Contains(name) ? "refuse" : saved.Expect;
    if (outcome == expected) continue;
    failures++;
    Console.WriteLine("FAIL " + name + ": expected " + expected + ", got " + outcome);
}
Console.WriteLine("The older build read this build's shapes with " + failures + " failures.");
return failures == 0 ? 0 : 1;

static bool Unchanged(MemoryStore store, Saved before)
{
    var receipt = (store.State ?? []).SequenceEqual(before.State ?? []);
    var stored = store.Stored.Count == before.Stored.Count
        && store.Stored.All(item => before.Stored.TryGetValue(item.Key, out var bytes) && bytes.SequenceEqual(item.Value));
    var values = store.Values.Keys.Order().SequenceEqual(before.Values.Keys.Order())
        && store.Values.All(item => RegistryNative.SameValue(item.Value, before.Values[item.Key]));
    var controls = store.Controls.Keys.Order().SequenceEqual(before.Controls.Keys.Order())
        && store.Controls.All(item => item.Value.Same(before.Controls[item.Key]));
    return receipt && stored && values && controls;
}
