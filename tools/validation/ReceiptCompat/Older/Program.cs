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
            var store = saved.Open(Save, Load);
            store.Undo(catalog);
            outcome = saved.Restored(store, value => value) ? "restore" : "wrong";
        }
        var said = outcome == "restore" ? "reads it and Undo restores every value" : "reads it but Undo does not restore";
        Console.WriteLine("READ " + name + ": " + said);
    }
    catch (Exception error)
    {
        outcome = "refuse";
        Console.WriteLine("REFUSED " + name + ": " + error.GetType().Name + ": " + error.Message);
    }
    var expected = refused.Contains(name) ? "refuse" : saved.Expect;
    if (outcome == expected) continue;
    failures++;
    Console.WriteLine("FAIL " + name + ": expected " + expected + ", got " + outcome);
}
Console.WriteLine("The older build read this build's shapes with " + failures + " failures.");
return failures == 0 ? 0 : 1;
