using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, _) = Row.Load(args[0]);
var folder = args[1];
var failures = new List<string>();
foreach (var item in JsonDocument.Parse(File.ReadAllText(Path.Combine(folder, "manifest.json"))).RootElement.EnumerateArray())
{
    var name = item.GetProperty("file").GetString()!;
    var devices = item.GetProperty("devices").Deserialize<Dictionary<string, bool>>()!;
    var expected = item.GetProperty("expected").Deserialize<Dictionary<string, bool>>()!;
    var bytes = File.ReadAllBytes(Path.Combine(folder, name));
    try
    {
        var store = new MemoryStore(new(devices));
        if (name.EndsWith(".plan", StringComparison.Ordinal)) { OperationFiles.Deserialize<TweakPlan>(bytes); }
        else if (name.EndsWith(".state", StringComparison.Ordinal))
        {
            var state = OperationFiles.Deserialize<TweakState>(bytes);
            TweakEngine.ValidateState(state, store.Context);
            store.State = bytes;
            var undo = new TweakEngine(catalog, store).Preview("p", []);
            foreach (var change in undo.Controls!.Changes) store.Controls.Write(change.Before, change.After);
            if (TweakEngine.NextState(undo, "undo", state).Profiles.Length != 0) throw new InvalidDataException("Undo kept a profile.");
        }
        else
        {
            var journal = OperationFiles.Deserialize<ControlJournal>(bytes);
            if (journal.Plan.Context.Owner != store.Context.Owner || journal.Plan.Controls is null || journal.Attempted < 0 || journal.Attempted > journal.Plan.Controls.Changes.Length ||
                journal.Phase is not ("applying" or "awaiting-restart")) throw new InvalidDataException("Windows control recovery is incomplete or belongs to another store.");
            ControlExecution.Rollback(journal.Plan.Controls, journal.Attempted, store.Controls);
        }
        var now = store.Controls.Live;
        if (expected.Count > 0 && !expected.OrderBy(pair => pair.Key).SequenceEqual(now.OrderBy(pair => pair.Key))) throw new InvalidDataException("Devices ended as " + store.Controls.Show());
        Console.WriteLine("PASS " + name + " " + store.Controls.Show());
    }
    catch (Exception error) { failures.Add(name + ": " + error.Message); Console.WriteLine("FAIL " + name + ": " + error.Message); }
}
Console.WriteLine("Older reader: " + failures.Count + " failures.");
return failures.Count == 0 ? 0 : 1;
