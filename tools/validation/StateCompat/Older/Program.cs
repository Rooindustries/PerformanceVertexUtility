using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, _) = Row.Load(args[0]);
var flag = new ControlAddress("scheduled-task", @"\RooIndustriesCompatFixture", "enabled");
catalog = catalog with { Settings = [.. catalog.Settings, catalog.Settings[0] with { Id = "flag", Name = "flag",
    Options = [new("off", "Off", [], Controls: [new(flag, ControlValues.From(false))])] }] };
var folder = args[1];
var failures = new List<string>();
foreach (var item in JsonDocument.Parse(File.ReadAllText(Path.Combine(folder, "manifest.json"))).RootElement.EnumerateArray())
{
    var name = item.GetProperty("file").GetString()!;
    var older = item.GetProperty("older").GetString()!;
    var devices = item.GetProperty("devices").Deserialize<Dictionary<string, bool>>()!;
    var expected = args.Length > 2 && !name.EndsWith(".state", StringComparison.Ordinal) ? null : item.GetProperty("expected").Deserialize<Dictionary<string, bool>?>();
    var bytes = File.ReadAllBytes(Path.Combine(folder, name));
    var store = new MemoryStore(new(devices));
    foreach (var (device, version) in item.TryGetProperty("versions", out var versions) ? versions.Deserialize<Dictionary<string, string>>()! : []) store.Controls.Versions[device] = version;
    var untouched = item.TryGetProperty("untouched", out var gone) ? gone.Deserialize<string[]>()! : [];
    var step = item.TryGetProperty("step", out _);
    string? refused = null;
    try
    {
        if (name.EndsWith(".plan", StringComparison.Ordinal)) OperationFiles.Deserialize<TweakPlan>(bytes);
        else if (name.EndsWith(".state", StringComparison.Ordinal))
        {
            var state = OperationFiles.Deserialize<TweakState>(bytes);
            TweakEngine.ValidateState(state, store.Context);
            store.State = bytes;
            var flagged = state.Profiles.Any(profile => (profile.Controls ?? []).Any(claim => claim.Target.Address == flag));
            if (flagged) store.Controls.Flags[flag.Key] = false;
            foreach (var profile in state.Profiles)
            {
                var undo = new TweakEngine(catalog, store).Preview(profile.Id, []);
                foreach (var change in undo.Controls!.Changes) store.Controls.Write(change.Before, change.After);
                store.State = TweakEngine.SerializeState(TweakEngine.NextState(undo, "undo", store.ReadState()));
            }
            if (store.ReadState()!.Profiles.Length != 0 || flagged && store.Controls.Flags[flag.Key] != true) throw new InvalidDataException("Undo kept a profile or a row.");
        }
        else
        {
            var journal = OperationFiles.Deserialize<ControlJournal>(bytes);
            if (journal.Plan.Context.Owner != store.Context.Owner || journal.Plan.Controls is null || journal.Attempted < 0 || journal.Attempted > journal.Plan.Controls.Changes.Length ||
                journal.Phase is not ("applying" or "awaiting-restart")) throw new InvalidDataException("Windows control recovery is incomplete or belongs to another store.");
            if (journal.Phase == "applying") ControlExecution.Rollback(journal.Plan.Controls, journal.Attempted, store.Controls);
        }
    }
    catch (Exception error) when (expected is null || step) { refused = error.Message; }
    catch (Exception error) { failures.Add(name + " (" + older + "): " + error.Message); Console.WriteLine("FAIL " + name + ": " + error.Message); continue; }
    var now = store.Controls.Live;
    if (untouched.Any(store.Controls.Written.Contains))
    {
        failures.Add(name + " (" + older + "): wrote a rebound device " + store.Controls.Show());
        Console.WriteLine("FAIL " + name + " " + older + ": wrote a rebound device " + store.Controls.Show());
        continue;
    }
    if (expected is null ? refused is null : expected.Count > 0 && !expected.OrderBy(pair => pair.Key).SequenceEqual(now.OrderBy(pair => pair.Key)))
    {
        failures.Add(name + " (" + older + "): devices ended as " + store.Controls.Show() + (refused is null ? "" : ", refused: " + refused));
        Console.WriteLine("FAIL " + name + " " + older + ": " + store.Controls.Show());
        continue;
    }
    Console.WriteLine("PASS " + name + " older PVU " + older + ": " + store.Controls.Show() + (refused is null ? "" : " (" + refused + ")"));
}
Console.WriteLine("Older reader: " + failures.Count + " failures.");
return failures.Count == 0 ? 0 : 1;
