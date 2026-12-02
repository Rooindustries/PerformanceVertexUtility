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
    var held = shapes["held"].Open(Save, Load);
    var undo = new TweakEngine(catalog, held).Preview("profile-b", []);
    var slim = TweakReceipts.Journal(new(undo, new string('0', 64), 0)).Length;
    var full = System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new ControlJournal(undo, new string('0', 64), 0), OperationFiles.Json).Length;
    if (slim > 65536 || full <= TweakEngine.RecoveryBytes) { Console.WriteLine("FAIL the control journal for an Undo of a 7 MB value is " + slim + " bytes (full plan " + full + ")"); return 1; }
    Console.WriteLine("PASS the control journal for an Undo of a 7 MB value is " + slim + " bytes, where the full plan would be " + full);
    var (first, second) = (shapes["held"], shapes["large"]);
    var revisions = new[] { Load(first.State!, first.Stored).Revision, Load(second.State!, second.Stored).Revision };
    Dictionary<string, byte[]> Registry(Saved saved) => new(saved.Stored) { ["State"] = saved.State! };
    var orders = 0;
    for (var at = 1; ; at++)
    {
        var registry = Registry(first); var step = 0;
        byte[]? Read(string name) { if (++step == at) registry = Registry(second); return registry.GetValueOrDefault(name); }
        TweakState? read;
        try
        {
            read = TweakReceipts.Settled(() => Read("State") is { } bytes ? new("State", 3, bytes) : null, value =>
            {
                var state = TweakReceipts.Read(value!.Bytes, Read);
                TweakEngine.ValidateState(state, MemoryStore.Fixture);
                return state;
            });
        }
        catch (Exception error) { Console.WriteLine("FAIL a commit before read " + at + " broke the reader: " + error.Message); return 1; }
        if (!revisions.Contains(read?.Revision)) { Console.WriteLine("FAIL a commit before read " + at + " gave a receipt that was never saved"); return 1; }
        if (step < at) break;
        orders++;
    }
    Console.WriteLine("PASS a commit landing before any of the reader's " + orders + " reads leaves it reading the old or the new receipt whole");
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
