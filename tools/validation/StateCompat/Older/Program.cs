using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

var (catalog, _) = Row.Load(args[0]);
var flag = Row.Flag("flag");
catalog = Row.Flags(catalog, "flag", "flag2", "fresh");
var folder = args[1];
var failures = new ConcurrentBag<string>();
var tally = new ConcurrentDictionary<string, int>();
IEnumerable<JsonElement> Streamed() { for (string? line; (line = Console.In.ReadLine()) is not null;) if (line.Length > 0) yield return JsonDocument.Parse(line).RootElement; }
IEnumerable<JsonElement> Named() { foreach (var item in JsonDocument.Parse(File.ReadAllText(Path.Combine(folder, "manifest.json"))).RootElement.EnumerateArray()) yield return item.Clone(); }
Parallel.ForEach(Streamed().Concat(Named()), item =>
{
    var name = item.GetProperty("file").GetString()!;
    var older = item.GetProperty("older").GetString()!;
    var devices = item.GetProperty("devices").Deserialize<Dictionary<string, bool>>()!;
    var audio = item.TryGetProperty("audio", out _);
    if (args.Contains("--audio-only") && !audio) return;
    var journaled = item.TryGetProperty("journal", out var held) && held.GetBoolean();
    var carried = args.Contains("--plans-carry-no-kept") && (!name.EndsWith(".state", StringComparison.Ordinal) || journaled);
    var expected = carried ? null : item.GetProperty("expected").Deserialize<Dictionary<string, bool>?>();
    var bytes = item.TryGetProperty("state", out var saved) ? System.Text.Encoding.UTF8.GetBytes(saved.GetRawText()) : File.ReadAllBytes(Path.Combine(folder, name));
    var store = new MemoryStore(new(devices));
    foreach (var (device, version) in item.TryGetProperty("versions", out var versions) ? versions.Deserialize<Dictionary<string, string>>()! : []) store.Controls.Versions[device] = version;
    var untouched = item.TryGetProperty("untouched", out var gone) ? gone.Deserialize<string[]>()! : [];
    var step = item.TryGetProperty("step", out _);
    var owed = item.TryGetProperty("owed", out var recovering) && recovering.GetBoolean();
    if (owed && !Receipts.Owes)
    {
        Console.WriteLine("PASS " + name + " older PVU " + older + ": this PVU writes no profile while it recovers");
        return;
    }
    Receipts.Read(store);
    if (audio)
    {
        foreach (var (key, value) in item.GetProperty("flags").Deserialize<Dictionary<string, bool>>()!) store.Controls.Flags[key] = value;
        foreach (var (key, value) in item.GetProperty("sound").Deserialize<Dictionary<string, uint?>>()!) store.Controls.Audio[key] = value;
        foreach (var (key, value) in item.GetProperty("values").Deserialize<Dictionary<string, byte[]>>()!) store.Values[key] = value;
        store.Controls.Native = OlderHelper.Read;
    }
    void Commit(TweakPlan plan)
    {
        foreach (var change in plan.Controls!.Changes) store.Controls.Write(change.Before, change.After);
        Receipts.Save(store, TweakEngine.NextState(plan, "older", store.ReadState()));
    }
    var since = item.TryGetProperty("since", out var later) ? later.Deserialize<string[]>()! : [];
    string? refused = null;
    try
    {
        if (name.EndsWith(".plan", StringComparison.Ordinal)) OperationFiles.Deserialize<TweakPlan>(bytes);
        else if (name.EndsWith(".state", StringComparison.Ordinal))
        {
            store.State = bytes;
            if (audio) Receipts.Recover(store);
            var saves = item.TryGetProperty("saves", out var repeat) ? repeat.GetInt32() : 0;
            for (var index = 0; index < saves; index++)
                Commit(new TweakEngine(catalog, store).Preview("fresh", index % 2 == 0 ? [new("fresh", "off")] : []));
            var state = store.ReadState()!;
            TweakEngine.ValidateState(state, store.Context);
            var flagged = state.Profiles.Any(profile => (profile.Controls ?? []).Any(claim => claim.Target.Address == flag));
            if (flagged) store.Controls.Flags[flag.Key] = false;
            if (audio) Commit(new TweakEngine(catalog, store).Preview("fresh", [new("fresh", "off")]));
            foreach (var profile in store.ReadState()!.Profiles)
                Commit(new TweakEngine(catalog, store).Preview(profile.Id, []));
            var left = store.ReadState()!;
            if (audio)
            {
                if (store.Controls.Flags.Values.Any(value => !value) || left.Profiles.Length > 0)
                    throw new InvalidDataException("Undo left a profile or a setting changed.");
                var again = item.TryGetProperty("again", out var remade) ? remade.GetString() : null;
                if (again is not null && owed) Receipts.Owed(store, catalog, again);
                else if (again is not null)
                    Commit(new TweakEngine(catalog, store).Preview(again, [new("flag2", "off")]));
                var unplug = item.TryGetProperty("unplug", out var away) ? away.GetString() : null;
                var back = new { file = name, state = store.State, values = store.Values, flags = store.Controls.Flags,
                    sound = store.Controls.Audio, devices = store.Controls.Live, profiles = item.GetProperty("profiles"),
                    again, unplug };
                Console.WriteLine("BACK " + JsonSerializer.Serialize(back));
            }
            else if (left.Profiles.Length != 0 || flagged && store.Controls.Flags[flag.Key] != true) throw new InvalidDataException("Undo kept a profile or a row.");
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
    catch (Exception error) { failures.Add(name + " (" + older + "): " + error.Message); Console.WriteLine("FAIL " + name + ": " + error.Message); return; }
    var now = store.Controls.Live;
    if (untouched.Any(store.Controls.Written.Contains))
    {
        var trail = item.TryGetProperty("trail", out var steps) ? " after: " + steps.GetString() : "";
        failures.Add(name + " (" + older + "): wrote a rebound device " + store.Controls.Show() + trail);
        Console.WriteLine("FAIL " + name + " " + older + ": wrote a rebound device " + store.Controls.Show() + trail);
        return;
    }
    if (expected is null ? refused is null : expected.Count > 0 && !expected.OrderBy(pair => pair.Key).SequenceEqual(now.OrderBy(pair => pair.Key)))
    {
        var trail = item.TryGetProperty("trail", out var steps) ? " after: " + steps.GetString() : "";
        failures.Add(name + " (" + older + "): devices ended as " + store.Controls.Show() + (refused is null ? "" : ", refused: " + refused) + trail);
        Console.WriteLine("FAIL " + name + " " + older + ": " + store.Controls.Show() + trail);
        return;
    }
    var replaced = since.Any(store.Controls.Written.Contains) ? ", writing a device that was replaced after that save, as main does" : "";
    if (step) tally.AddOrUpdate(name.Split('-')[0] + (refused is null ? " states undone" + replaced : " states refused: " + refused), 1, (_, count) => count + 1);
    else Console.WriteLine("PASS " + name + " older PVU " + older + ": " + store.Controls.Show() + (refused is null ? "" : " (" + refused + ")"));
});
foreach (var (outcome, count) in tally.OrderBy(item => item.Key, StringComparer.Ordinal)) Console.WriteLine("PASS " + count + " generated " + outcome);
Console.WriteLine("Older reader: " + failures.Count + " failures.");
return failures.Count == 0 ? 0 : 1;

static class Receipts
{
    private static readonly Type? Saved = typeof(TweakEngine).Assembly.GetType("RooIndustries.Optimizer.TweakReceipts");
    private static object? Call(Type type, string name, params object?[] arguments) =>
        type.GetMethod(name)?.Invoke(null, BindingFlags.DoNotWrapExceptions, null, arguments, null);
    public static void Read(MemoryStore store)
    {
        var read = Saved?.GetMethod("Read")!.CreateDelegate<Func<byte[], Func<string, byte[]?>, TweakState>>();
        if (read is not null) store.Decode = bytes => read(bytes, store.Value);
    }
    public static void Save(MemoryStore store, TweakState state) =>
        store.Save(values => Saved is null
            ? TweakEngine.SerializeState(state) : (byte[])Call(Saved, "Store", state, values)!);
    public static bool Owes => typeof(ControlPlanning).GetMethod("Owe") is not null;
    public static void Recover(MemoryStore store)
    {
        if (!store.Values.TryGetValue("Pending", out var bytes)) return;
        var journal = OperationFiles.Deserialize<ControlJournal>(bytes);
        var committed = store.ReadState()?.History.Any(item => item.OperationId == journal.Plan.OperationId) == true;
        if (journal.Phase == "awaiting-restart" && committed)
        {
            store.Values.Remove("Pending");
            return;
        }
        var controls = journal.Plan.Controls;
        if (journal.Plan.Context.Owner != store.Context.Owner || controls is null || journal.Attempted < 0 ||
            journal.Attempted > controls.Changes.Length || journal.Phase != "applying")
            throw new InvalidDataException("Windows control recovery is incomplete.");
        var undone = Call(typeof(ControlExecution), "Rollback", controls, journal.Attempted, store.Controls);
        var state = store.ReadState();
        if (undone is not null) state = (TweakState?)Call(typeof(ControlPlanning), "Owe", state, journal.Plan, undone);
        if (state is not null) Save(store, state);
        store.Values.Remove("Pending");
    }
    public static void Owed(MemoryStore store, TweakCatalog catalog, string id)
    {
        var plan = new TweakEngine(catalog, store).Preview(id, [Row.Adapter(catalog)]);
        var journal = new ControlJournal(plan, "older", 0);
        Action<int> attempted = count => journal = journal with { Attempted = count };
        Action<int, string[]> intended = (index, devices) => journal = journal with { Plan = journal.Plan with
        {
            Controls = (ControlPlan)Call(typeof(ControlExecution), "Intended", journal.Plan.Controls, index, devices)!,
        } };
        Call(typeof(ControlExecution), "Apply", plan.Controls, store.Controls, attempted, intended);
        store.Values["Pending"] = JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json);
        var gone = store.Controls.Live.Keys.Order(StringComparer.Ordinal).Last();
        store.Controls.Live.Remove(gone, out var was);
        Recover(store);
        store.Controls.Live[gone] = was;
    }
}

static class OlderHelper
{
    public static TweakControlRead Read(ControlAddress address)
    {
        var assembly = typeof(WindowsControlStore).Assembly;
        var controls = assembly.GetType("RooIndustries.Optimizer.PowerShellControls")!;
        var encoded = controls.GetMethod("Encoded", BindingFlags.NonPublic | BindingFlags.Static)!;
        controls.GetProperty("Launcher", BindingFlags.NonPublic | BindingFlags.Static)!.SetValue(null, (Func<object, Process>)(request => Start(assembly, (string)encoded.Invoke(null, [request])!)));
        return new WindowsControlStore().Read(address);
    }
    private static Process Start(Assembly assembly, string request)
    {
        using var resource = assembly.GetManifestResourceStream("Optimizer.Core.WindowsControls.ps1")!;
        using var packed = new MemoryStream();
        using (var gzip = new GZipStream(packed, CompressionLevel.Optimal, leaveOpen: true)) resource.CopyTo(gzip);
        var start = new ProcessStartInfo("pwsh") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true };
        var bootstrap = "$ProgressPreference='SilentlyContinue'; $packed=New-Object IO.MemoryStream(,[Convert]::FromBase64String($env:ROO_INDUSTRIES_CONTROL_HELPER)); " +
            "$source=(New-Object IO.StreamReader((New-Object IO.Compression.GZipStream($packed,[IO.Compression.CompressionMode]::Decompress)),[Text.Encoding]::UTF8)).ReadToEnd(); & ([ScriptBlock]::Create($source))";
        foreach (var argument in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(bootstrap)) }) start.ArgumentList.Add(argument);
        start.Environment["ROO_INDUSTRIES_CONTROL_HELPER"] = Convert.ToBase64String(packed.ToArray());
        start.Environment["ROO_INDUSTRIES_CONTROL_REQUEST"] = request;
        return Process.Start(start)!;
    }
}

