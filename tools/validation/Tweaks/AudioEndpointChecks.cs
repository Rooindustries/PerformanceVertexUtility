using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class AudioEndpointChecks
{
    private const string FixtureHardware = @"ROOT\VirtualAudioDriver";
    private const string Off = "choice-6b253977ea5987f3";
    private const string Default = "choice-c4697634bc8964cb";
    public static void Run(string files, TweakCatalog catalog, Action<bool, string> check)
    {
        var rows = new[] { "windows.aaa540980436f504", "windows.09f86440438b2b8e" }.Select(id => catalog.Settings.Single(row => row.Id == id)).ToArray();
        var addresses = rows.Select(row => row.Options[0].Controls![0].Address).ToArray();
        var native = new WindowsControlStore();
        var originals = new TweakControlRead[rows.Length];
        var fixtures = new string[rows.Length][];
        for (var row = 0; row < rows.Length; row++)
        {
            try { originals[row] = native.Read(addresses[row]); }
            catch (InvalidDataException) { Missing(); return; }
            fixtures[row] = originals[row].Value.EnumerateObject().Select(endpoint => endpoint.Name).Where(Fixture).ToArray();
            if (fixtures[row].Length == 0) { Missing(); return; }
        }
        var fixtureRows = rows.Select((row, index) => row with
        {
            Options = row.Options.Select(option => option with
            {
                Controls = [option.Controls![0] with { Value = ControlValues.From(fixtures[index].ToDictionary(id => id, _ => option.Controls[0].Value)), Patch = true }],
            }).ToArray(),
        }).ToArray();
        using var users = RegistryKey.OpenBaseKey(RegistryHive.Users, RegistryView.Registry64);
        using var user = users.OpenSubKey(OperationOwner.Current().UserSid, true)!;
        using (var existing = user.OpenSubKey(RegistryTweakChecks.Root)) if (existing is not null) throw new InvalidDataException("A fixture recovery record already exists.");
        bool parentExisted;
        using (var parent = user.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var flaky = new FlakyStore(native);
        var store = new RegistryTweakStore(new RegistryAddress("CurrentUser", "Registry64", RegistryTweakChecks.Root + @"\Recovery", "value", "State"), flaky);
        var engine = new TweakEngine(catalog with { Settings = fixtureRows, Presets = [], Incompatible = null }, store);
        void Apply(string? option)
        {
            var plan = engine.Preview("audio-fixture", option is null ? [] : rows.Select(row => new TweakSelection(row.Id, option)).ToArray());
            var path = Path.Combine(files, plan.OperationId + ".json"); OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path));
        }
        uint? Number(JsonElement value) => value.ValueKind == JsonValueKind.Null ? null : value.GetUInt32();
        uint?[] Values(int row) => fixtures[row].Select(id => Number(native.Read(addresses[row]).Value.GetProperty(id))).ToArray();
        bool All(uint? value) => Enumerable.Range(0, rows.Length).All(row => Values(row).All(item => item == value));
        bool OthersKept() => Enumerable.Range(0, rows.Length).All(row => native.Read(addresses[row]).Value.EnumerateObject()
            .Where(endpoint => !fixtures[row].Contains(endpoint.Name)).All(endpoint => ControlValues.Equal(endpoint.Value, originals[row].Value.GetProperty(endpoint.Name))));
        void Put(int row, Func<string, uint?> value)
        {
            var current = native.Read(addresses[row]);
            native.Write(current, ControlValues.From(current.Value.EnumerateObject().ToDictionary(endpoint => endpoint.Name, endpoint => fixtures[row].Contains(endpoint.Name) ? value(endpoint.Name) : Number(endpoint.Value))));
        }
        try
        {
            Apply(Off);
            check(All(1) && OthersKept(), "Disabled writes system effects off on the fixture speaker and microphone only and reads it back");
            Apply(null);
            check(Enumerable.Range(0, rows.Length).All(row => native.Read(addresses[row]).Same(originals[row])), "Undo restores the exact captured values, including endpoints that had no value");
            Put(0, _ => 0);
            var seeded = Values(0);
            Apply(Default);
            check(All(null) && OthersKept(), "Enabled clears the fixture endpoint values, including one set before the apply");
            Apply(null);
            check(Values(0).SequenceEqual(seeded), "Undo after Enabled restores the value captured on each endpoint");
            Apply(Off);
            Apply(null);
            check(Values(0).SequenceEqual(seeded) && OthersKept(), "Undo after Disabled restores the value captured on each endpoint");
            var settled = Enumerable.Range(0, rows.Length).Select(Values).ToArray();
            bool Settled() => Enumerable.Range(0, rows.Length).All(row => Values(row).SequenceEqual(settled[row]));
            Apply(Off);
            var device = Parent(fixtures[0][0]);
            Device(device, false);
            try { Apply(null); }
            finally { Device(device, true); }
            check(Settled() && OthersKept(), "Undo restores the speaker and microphone while their device is disconnected");
            flaky.Grown = "render";
            Apply(Off);
            flaky.Hidden = fixtures[0][0];
            var refused = "";
            try { Apply(null); } catch (InvalidDataException error) { refused = error.Message; }
            flaky.Hidden = null;
            check(refused.Length > 0 && store.ReadState()!.Profiles.Length == 1 && Values(0).All(value => value == 1),
                "Undo keeps the profile and its saved values while one of two owned speakers can't be reached: " + refused);
            Apply(null);
            flaky.Grown = null;
            check(Settled() && store.ReadState()!.Profiles.Length == 0, "Undo restores every endpoint once the missing one is back");
            flaky.Armed = true;
            var failure = "";
            try { Apply(Off); } catch (Exception error) { failure = error.Message; }
            flaky.Grown = null;
            check(failure.Length > 0 && Settled() && OthersKept() && store.Recovery().Pending is null && store.ReadState()!.Profiles.Length == 0,
                "A write that fails after another endpoint changed rolls back every endpoint it wrote, even after the endpoint list changed, and closes its journal: " + failure);
            check(store.ReadState()!.Profiles.Length == 0 && store.Recovery().Pending is null, "Audio profile restore closes ownership and its operation journal");
        }
        finally
        {
            for (var row = 0; row < rows.Length; row++)
            {
                var captured = originals[row].Value;
                if (!native.Read(addresses[row]).Same(originals[row])) Put(row, id => Number(captured.GetProperty(id)));
                if (!native.Read(addresses[row]).Same(originals[row])) throw new InvalidDataException("Audio fixture recovery is incomplete; its receipt was retained.");
            }
            user.DeleteSubKeyTree(RegistryTweakChecks.Root, false);
            if (!parentExisted)
            {
                using var parent = user.OpenSubKey(@"Software\RooIndustriesTweakTests");
                if (parent is { SubKeyCount: 0, ValueCount: 0 }) user.DeleteSubKey(@"Software\RooIndustriesTweakTests", false);
            }
        }
        check(Enumerable.Range(0, rows.Length).All(row => native.Read(addresses[row]).Same(originals[row])), "Audio validation ends with every endpoint at its captured value");
    }
    private static string Parent(string endpoint)
    {
        var buffer = new char[400];
        if (CM_Locate_DevNode(out var node, @"SWD\MMDEVAPI\" + endpoint, 0) != 0 || CM_Get_Parent(out var parent, node, 0) != 0 || CM_Get_Device_ID(parent, buffer, buffer.Length, 0) != 0)
            throw new InvalidDataException("The fixture audio device was not found.");
        return new string(buffer).TrimEnd('\0');
    }
    private static void Device(string instance, bool enable)
    {
        var start = new System.Diagnostics.ProcessStartInfo("pnputil.exe") { UseShellExecute = false, RedirectStandardOutput = true };
        start.ArgumentList.Add(enable ? "/enable-device" : "/disable-device"); start.ArgumentList.Add(instance);
        using var process = System.Diagnostics.Process.Start(start)!;
        var output = process.StandardOutput.ReadToEnd(); process.WaitForExit();
        if (process.ExitCode != 0) throw new IOException("pnputil exited " + process.ExitCode + ": " + output.Trim());
    }
    private static void Missing()
    {
        var reason = "Audio endpoint checks need the virtual audio driver " + FixtureHardware + " installed";
        if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") == "true") throw new InvalidDataException(reason);
        Console.WriteLine("SKIP " + reason);
    }
    private static bool Fixture(string endpoint)
    {
        if (CM_Locate_DevNode(out var node, @"SWD\MMDEVAPI\" + endpoint, 0) != 0 || CM_Get_Parent(out var parent, node, 0) != 0) return false;
        var buffer = new char[1024]; var length = buffer.Length * 2;
        if (CM_Get_DevNode_Registry_Property(parent, 2, out _, buffer, ref length, 0) != 0) return false;
        return new string(buffer, 0, length / 2).Split('\0').Contains(FixtureHardware, StringComparer.OrdinalIgnoreCase);
    }
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode, EntryPoint = "CM_Locate_DevNodeW")] private static extern int CM_Locate_DevNode(out int node, string id, int flags);
    [DllImport("cfgmgr32.dll")] private static extern int CM_Get_Parent(out int parent, int node, int flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode, EntryPoint = "CM_Get_Device_IDW")] private static extern int CM_Get_Device_ID(int node, char[] buffer, int length, int flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode, EntryPoint = "CM_Get_DevNode_Registry_PropertyW")] private static extern int CM_Get_DevNode_Registry_Property(int node, int property, out int type, char[] buffer, ref int length, int flags);
}
sealed class FlakyStore(WindowsControlStore inner) : IControlStore
{
    private const string Added = "{0.0.0.00000000}.{00000000-0000-0000-0000-000000000001}";
    private JsonElement _added = ControlValues.From<uint?>(null);
    private bool _wrote;
    public bool Armed { get; set; }
    public string? Grown { get; set; }
    public string? Hidden { get; set; }
    public TweakControlRead Read(ControlAddress address)
    {
        var read = inner.Read(address);
        if (Grown != address.Target && Hidden is null) return read;
        var values = read.Value.EnumerateObject().Where(endpoint => endpoint.Name != Hidden).ToDictionary(endpoint => endpoint.Name, endpoint => endpoint.Value);
        if (Grown == address.Target) values[Added] = _added;
        if (values.Count == 0) throw new InvalidDataException("No devices expose this setting.");
        return read with { Binding = address.Kind + ":" + string.Join('|', values.Keys), Value = ControlValues.From(values) };
    }
    public void Write(TweakControlRead before, JsonElement after)
    {
        if (Armed && _wrote) { Armed = false; _wrote = false; throw new IOException("The fixture endpoint refused the write."); }
        if (after.TryGetProperty(Added, out var added)) _added = added;
        inner.Write(inner.Read(before.Address), ControlValues.From(after.EnumerateObject().Where(endpoint => endpoint.Name != Added).ToDictionary(endpoint => endpoint.Name, endpoint => endpoint.Value)));
        if (!Armed) return;
        _wrote = true;
        Grown = before.Address.Target;
    }
}
