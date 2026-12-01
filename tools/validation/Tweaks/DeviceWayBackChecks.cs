using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class DeviceWayBackChecks
{
    const string Parent = @"Software\RooIndustriesTweakTests";
    public static void Run(string files, TweakCatalog full, Action<bool, string> check)
    {
        var row = full.Settings.Single(item => item.Id == "windows.16775bf1b44a5304");
        var catalog = full with { Settings = [row], Presets = [], Incompatible = null };
        var off = new TweakSelection(row.Id, row.Options.Single(option => option.Name == "Disabled").Id);
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        bool parentExisted;
        using (var parent = hive.OpenSubKey(Parent)) parentExisted = parent is not null;
        var roots = new List<string>(); var failures = new List<string>();
        void Scenario(string name, Dictionary<string, bool> devices, Action<Devices, RegistryTweakStore, Func<string, TweakSelection[], TweakPlan>> body)
        {
            var root = Parent + @"\" + Guid.NewGuid().ToString("N"); roots.Add(root);
            using (var existing = hive.OpenSubKey(root)) if (existing is not null) throw new InvalidDataException("The device fixture already exists; it will not be reused.");
            var controls = new Devices(devices);
            var store = new RegistryTweakStore(new("CurrentUser", "Registry64", root + @"\Recovery", "value", "State"), controls);
            var engine = new TweakEngine(catalog, store);
            TweakPlan Apply(string profile, TweakSelection[] picks)
            {
                var plan = engine.Preview(profile, picks); var path = Path.Combine(files, plan.OperationId + ".json");
                OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path)); return plan;
            }
            try { body(controls, store, Apply); }
            catch (Exception error) { failures.Add(name + ": " + error.Message); Console.WriteLine("FAIL " + name + ": " + error.Message); }
        }
        string Refusal(Action action)
        {
            try { action(); } catch (Exception error) when (error is InvalidDataException or InvalidOperationException or IOException) { return error.Message; }
            return "";
        }
        string Held(RegistryTweakStore store) => string.Join(";", (store.ReadState()?.Controls ?? []).Select(item => JsonSerializer.Serialize(item.Original.Value) + ">" + JsonSerializer.Serialize(item.Applied)));
        string Claims(RegistryTweakStore store) => string.Join(";", (store.ReadState()?.Profiles ?? []).Select(profile => profile.Id + ":" + string.Join(",", (profile.Controls ?? []).Select(claim => JsonSerializer.Serialize(claim.Desired)))));
        try
        {
            Scenario("Undo with a device gone", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                apply("p", [off]);
                devices.Unplug("D2");
                var undo = apply("p", []);
                check(devices.Live["D1"] && undo.LeftAsChanged.Length == 0, "Undo restores the device that is still there");
                check(Claims(store) == "p:{\"D2\":false}" && Held(store) == "{\"D2\":true}>{\"D2\":false}", "The profile keeps its claim and saved original for the device that is gone: " + Claims(store) + " " + Held(store));
                var waiting = apply("p", []);
                check(waiting.Controls!.Changes.Length == 0 && Claims(store) == "p:{\"D2\":false}", "Undo again while the device is still gone changes nothing and keeps the claim");
                devices.Plug("D2");
                apply("p", []);
                check(devices.Live["D1"] && devices.Live["D2"] && store.ReadState()!.Profiles.Length == 0 && Held(store) == "", "When the device is back, the next Undo restores it and releases the row");
            });
            Scenario("Undo with an untouched device gone", new() { ["D1"] = true, ["D2"] = false }, (devices, store, apply) =>
            {
                apply("p", [off]);
                devices.Unplug("D2");
                apply("p", []);
                check(devices.Live["D1"] && store.ReadState()!.Profiles.Length == 0 && Held(store) == "", "A gone device PVU never changed does not hold Undo up");
            });
            foreach (var (name, during, expected) in new (string, Action<Devices>, string)[] {
                ("Refused part-way", _ => { }, "D1=True,D2=True,D3=True"),
                ("Refused part-way while another program sets a later device", devices => devices.Live["D3"] = false, "D1=True,D2=True,D3=False"),
                ("Refused part-way while a device appears", devices => devices.Live["D4"] = true, "D1=True,D2=True,D3=True,D4=True"),
                ("Refused part-way while another program sets the refused device", devices => devices.Live["D2"] = false, "D1=True,D2=False,D3=True") })
                Scenario(name, new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
                {
                    devices.Refuse("D2", during);
                    var refused = Refusal(() => apply("p", [off]));
                    check(refused.StartsWith("Controlled refusal", StringComparison.Ordinal) && devices.Show() == expected && store.Recovery().Pending is null && store.ReadState() is null,
                        name + ": rollback puts back only the device PVU wrote and keeps every other value (" + devices.Show() + ", " + refused + ")");
                });
            Scenario("Refused part-way after a written device is gone", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D2", live => live.Unplug("D1"));
                var refused = Refusal(() => apply("p", [off]));
                check(refused.StartsWith("Controlled refusal", StringComparison.Ordinal) && store.Recovery().Pending is null && Claims(store) == "p:{\"D1\":false}" && Held(store) == "{\"D1\":true}>{\"D1\":false}",
                    "A written device that is gone before rollback keeps its saved original under the profile, and other changes are not blocked: " + Claims(store) + " " + Held(store));
                devices.Plug("D1");
                apply("p", []);
                check(devices.Show() == "D1=True,D2=True,D3=True" && store.ReadState()!.Profiles.Length == 0 && Held(store) == "", "When that device is back, Undo restores it");
            });
            Scenario("Apply again over a kept claim, then a written device is gone", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                apply("p", [off]); devices.Unplug("D2"); apply("p", []); devices.Plug("D2");
                devices.Refuse("D3", live => live.Unplug("D1"));
                Refusal(() => apply("p", [off]));
                check(store.Recovery().Pending is null && Claims(store) == "p:{\"D2\":false,\"D1\":false}" && Held(store) == "{\"D2\":true,\"D1\":true}>{\"D2\":false,\"D1\":false}",
                    "The written device that is gone joins the claim the profile already keeps: " + Claims(store) + " " + Held(store));
                devices.Plug("D1");
                apply("p", []);
                check(devices.Show() == "D1=True,D2=True,D3=True" && store.ReadState()!.Profiles.Length == 0, "Undo then restores both devices");
            });
            Scenario("Recovery after an interrupted apply", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D2", live => live.Blocked = true);
                Refusal(() => apply("p", [off]));
                var recovery = store.Recovery();
                check(recovery.Pending?.Plan.Controls!.Changes[0].Fields is ["D1"], "The pending record names exactly the device whose write finished");
                devices.Blocked = false; devices.Live["D3"] = false;
                check(store.Recover(recovery.PendingHash!) && devices.Show() == "D1=True,D2=True,D3=False" && store.Recovery().Pending is null,
                    "Recovery puts back the written device and keeps another program's later value (" + devices.Show() + ")");
            });
        }
        finally
        {
            foreach (var root in roots)
            {
                using (var key = hive.OpenSubKey(root))
                    if (key is not null && key.Name != @"HKEY_CURRENT_USER\" + root) throw new InvalidDataException("Unexpected registry fixture identity.");
                hive.DeleteSubKeyTree(root, false);
            }
            if (!parentExisted)
            {
                using var parent = hive.OpenSubKey(Parent);
                if (parent is { SubKeyCount: 0, ValueCount: 0 }) { parent.Dispose(); hive.DeleteSubKey(Parent, false); }
            }
        }
        check(roots.All(root => { using var key = hive.OpenSubKey(root); return key is null; }), "Device fixture keys are removed");
        check(failures.Count == 0, "Multi-device way back check (" + failures.Count + " failed scenarios)");
    }

    sealed class Devices(Dictionary<string, bool> live) : IControlStore
    {
        private readonly Dictionary<string, bool> _away = [];
        private string? _refuse;
        private Action<Devices>? _during;
        public Dictionary<string, bool> Live { get; } = live;
        public bool Blocked { get; set; }
        public void Unplug(string device) { _away[device] = Live[device]; Live.Remove(device); }
        public void Plug(string device) { Live[device] = _away[device]; _away.Remove(device); }
        public void Refuse(string device, Action<Devices> during) { _refuse = device; _during = during; }
        public string Show() => string.Join(",", Live.OrderBy(item => item.Key, StringComparer.Ordinal).Select(item => item.Key + "=" + item.Value));
        public TweakControlRead Read(ControlAddress address) => new(address, "device-power:non-network:enabled", "device-power:non-network:" + string.Join('|', Live.Keys.Order(StringComparer.Ordinal)),
            ControlValues.From(Live.OrderBy(item => item.Key, StringComparer.Ordinal).ToDictionary(item => item.Key, item => item.Value)));
        public void Write(TweakControlRead before, JsonElement after)
        {
            if (!Read(before.Address).Same(before)) throw new InvalidDataException("Windows control changed before execution: " + before.Address.Target);
            if (Blocked) throw new IOException("Controlled write block");
            foreach (var device in after.EnumerateObject().OrderBy(item => item.Name, StringComparer.Ordinal))
            {
                if (device.Name == _refuse) { _refuse = null; _during?.Invoke(this); throw new IOException("Controlled refusal at " + device.Name); }
                if (Live.ContainsKey(device.Name)) Live[device.Name] = device.Value.GetBoolean();
            }
        }
    }
}
