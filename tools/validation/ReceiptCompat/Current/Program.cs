using RooIndustries.Optimizer;

var (mode, repo, folder) = (args[0], args[1], args[2]);
var catalog = Shapes.Catalog(repo);
static byte[] Save(TweakState state, Dictionary<string, byte[]> stored) => TweakReceipts.Store(state, stored);
static TweakState Load(byte[] bytes, Dictionary<string, byte[]> stored)
{
    var state = TweakReceipts.Read(bytes, hash => stored.GetValueOrDefault(hash));
    TweakEngine.ValidateState(state, MemoryStore.Fixture);
    return state;
}
if (mode == "write")
{
    var shapes = Shapes.Write(catalog, () => new(Save, Load), TweakReceipts.Journal);
    Shapes.Write(folder, shapes);
    Console.WriteLine("Wrote " + string.Join(", ", shapes.Select(item => item.Key + " (" + item.Value.Expect + ")")));
    return 0;
}
var failures = 0;
foreach (var (name, saved) in Shapes.Read(folder))
{
    try
    {
        if (saved.Journal is { } journal)
        {
            var read = OperationFiles.Deserialize<ControlJournal>(journal);
            if (read.Plan.Controls is not { Changes.Length: 1 } || read.Attempted != 1) throw new InvalidDataException("The journal lost its control change.");
            Console.WriteLine("PASS " + name + ": the control journal reads with its change");
            continue;
        }
        var store = saved.Open(Save, Load);
        Shapes.GrowOutside(store, catalog);
        store.Undo(catalog);
        if (!saved.Restored(store, Shapes.Grow)) throw new InvalidDataException("Undo did not restore every value.");
        Console.WriteLine("PASS " + name + ": after a 7 MB outside edit, every Undo commits and restores PVU's values and keeps the outside edit (receipt " + store.State!.Length + " bytes)");
    }
    catch (Exception error) { failures++; Console.WriteLine("FAIL " + name + ": " + error.GetType().Name + ": " + error.Message); }
}
Console.WriteLine("This build read the older shapes with " + failures + " failures.");
return failures == 0 ? 0 : 1;
