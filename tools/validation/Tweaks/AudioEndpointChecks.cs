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
            catch (Exception error) when (error is InvalidDataException or InvalidOperationException) { Missing(); return; }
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
        var refusing = new RefuseSecond(native);
        var store = new RegistryTweakStore(new RegistryAddress("CurrentUser", "Registry64", RegistryTweakChecks.Root + @"\Recovery", "value", "State"), refusing);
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
        byte[]? Raw(string name)
        {
            using var key = user.OpenSubKey(RegistryTweakChecks.Root + @"\Recovery");
            return key?.GetValue(name) as byte[];
        }
        try
        {
            Apply(Off);
            check(All(1) && OthersKept(), "Disabled writes system effects off on the fixture speaker and microphone only and reads it back");
            var saved = OperationFiles.Deserialize<TweakState>(Raw("State")!);
            check(Raw(TweakReceipts.Audio) is not null && saved.Profiles.Length == 0 && (saved.Controls ?? []).Length == 0,
                "The audio rows are saved in their own value, so the record an older PVU reads holds none of them");
            Apply(null);
            check(Enumerable.Range(0, rows.Length).All(row => native.Read(addresses[row]).Same(originals[row])), "Undo restores the exact captured values, including endpoints that had no value");
            check(Raw(TweakReceipts.Audio) is null && Raw(TweakReceipts.PendingAudio) is null,
                "Undo removes the saved audio value once no audio row is held");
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
            bool Listed(bool listed) => Enumerable.Range(0, rows.Length).All(row =>
            {
                try
                {
                    var read = native.Read(addresses[row]).Value;
                    return fixtures[row].All(id => read.TryGetProperty(id, out _) == listed);
                }
                catch (InvalidOperationException) { return !listed; }
            });
            void Until(bool listed)
            {
                var deadline = DateTime.UtcNow.AddSeconds(30);
                var waiting = listed ? "come back" : "go away";
                while (!Listed(listed))
                {
                    if (DateTime.UtcNow > deadline)
                        throw new TimeoutException("The fixture audio device did not " + waiting + " in 30 seconds.");
                    Thread.Sleep(100);
                }
            }
            Device(device, false);
            try
            {
                Until(false);
                Apply(null);
            }
            finally { Device(device, true); }
            Until(true);
            check(store.ReadState()!.Profiles.Length == 1 && All(1), "Undo with the speaker and microphone gone keeps the profile and their saved values");
            Apply(null);
            check(Settled() && store.ReadState()!.Profiles.Length == 0, "Undo restores both once the device is back and releases the rows");
            refusing.Armed = true;
            var failure = "";
            try { Apply(Off); } catch (Exception error) when (error is InvalidDataException or InvalidOperationException or IOException) { failure = error.Message; }
            check(failure.Length > 0 && Settled() && store.Recovery().Pending is null && store.ReadState()!.Profiles.Length == 0,
                "A failure part-way through the apply leaves no endpoint changed and no recovery pending: " + failure);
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
        start.ArgumentList.Add(enable ? "/enable-device" : "/disable-device");
        start.ArgumentList.Add(instance);
        using var process = System.Diagnostics.Process.Start(start)!;
        var output = process.StandardOutput.ReadToEnd();
        process.WaitForExit();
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
sealed class RefuseSecond(WindowsControlStore inner) : IControlStore
{
    private string? _first;
    public bool Armed { get; set; }
    public TweakControlRead Read(ControlAddress address) => inner.Read(address);
    public void Write(TweakControlRead before, JsonElement after)
    {
        if (Armed && _first is not null && before.Address.Target != _first)
        {
            Armed = false;
            _first = null;
            var error = new IOException("The fixture endpoint refused the write.");
            error.Data[ControlExecution.Unwritten] = true;
            throw error;
        }
        inner.Write(before, after);
        if (Armed) _first ??= before.Address.Target;
    }
}
