using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

static class DeviceWayBackChecks
{
    const string Parent = @"Software\RooIndustriesTweakTests";
    public static void Run(string files, TweakCatalog full, Action<bool, string> check)
    {
        var row = full.Settings.Single(item => item.Id == "windows.16775bf1b44a5304");
        var catalog = full with { Settings = [row], Presets = [], Incompatible = null };
        var off = new TweakSelection(row.Id, row.Options.Single(option => option.Name == "Disabled").Id);
        var on = new TweakSelection(row.Id, row.Options.Single(option => option.Name == "Enabled").Id);
        var flag = new ControlAddress("scheduled-task", @"\RooIndustriesWayBackFixture", "enabled");
        var flagged = catalog with { Settings = [row, row with { Id = "flag", Name = "flag", Options = [new("off", "Off", [], Controls: [new(flag, ControlValues.From(false))])] }] };
        var lso = full.Settings.Single(item => item.Id == "windows.7f3f80851197aecc");
        var offloads = full with { Settings = [lso], Presets = [], Incompatible = null };
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        bool parentExisted;
        using (var parent = hive.OpenSubKey(Parent)) parentExisted = parent is not null;
        var roots = new List<string>(); var failures = new List<string>();
        void Scenario(string name, Dictionary<string, bool> devices, Action<Devices, RegistryTweakStore, Func<string, TweakSelection[], TweakPlan>> body) =>
            Fixture(name, new Devices(devices), flagged, (store, apply) => body((Devices)store.Controls, store.Store, apply));
        void Fixture(string name, IControlStore controls, TweakCatalog rows, Action<(RegistryTweakStore Store, IControlStore Controls, string Root), Func<string, TweakSelection[], TweakPlan>> body)
        {
            var root = Parent + @"\" + Guid.NewGuid().ToString("N");
            using (var existing = hive.OpenSubKey(root)) if (existing is not null) throw new InvalidDataException("The device fixture already exists; it will not be reused.");
            roots.Add(root);
            var store = new RegistryTweakStore(new("CurrentUser", "Registry64", root + @"\Recovery", "value", "State"), controls);
            var engine = new TweakEngine(rows, store);
            TweakPlan Apply(string profile, TweakSelection[] picks)
            {
                var plan = engine.Preview(profile, picks); var path = Path.Combine(files, plan.OperationId + ".json");
                OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path)); return plan;
            }
            try { body((store, controls, root), Apply); }
            catch (Exception error) { failures.Add(name + ": " + error.Message); Console.WriteLine("FAIL " + name + ": " + error.Message); }
        }
        string Refusal(Action action)
        {
            try { action(); } catch (Exception error) when (error is InvalidDataException or InvalidOperationException or IOException) { return error.Message; }
            return "";
        }
        var deny = new RegistryAccessRule(WindowsIdentity.GetCurrent().User!, RegistryRights.SetValue, AccessControlType.Deny);
        string Lock()
        {
            var path = roots[^1] + @"\Recovery";
            using var key = hive.OpenSubKey(path, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ReadPermissions | RegistryRights.ChangePermissions)!;
            var security = key.GetAccessControl(); security.AddAccessRule(deny); key.SetAccessControl(security);
            return path;
        }
        void Unlock(string path)
        {
            ArgumentException.ThrowIfNullOrEmpty(path);
            using var key = hive.OpenSubKey(path, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ReadPermissions | RegistryRights.ChangePermissions)!;
            var security = key.GetAccessControl(); security.RemoveAccessRule(deny); key.SetAccessControl(security);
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
                check(Claims(store) == "p:{\"D2\":false}" && Held(store) == "{\"D1\":true,\"D2\":true}>{\"D2\":false}", "The profile keeps its claim and saved original for the device that is gone: " + Claims(store) + " " + Held(store));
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
                check(store.Recovery().Pending is null && Claims(store) == "p:{\"D2\":false},{\"D1\":false}",
                    "The written device that is gone gets its own claim beside the one the profile already keeps: " + Claims(store) + " " + Held(store));
                devices.Plug("D1");
                apply("p", []);
                check(devices.Show() == "D1=True,D2=True,D3=True" && store.ReadState()!.Profiles.Length == 0, "Undo then restores both devices");
            });
            Scenario("A failure after the setter", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D1", _ => { }, late: true);
                var failed = Refusal(() => apply("p", [off]));
                check(failed.StartsWith("Controlled failure after", StringComparison.Ordinal) && devices.Show() == "D1=True,D2=True,D3=True" && store.Recovery().Pending is null,
                    "A device whose write finished before an error is put back (" + devices.Show() + ", " + failed + ")");
            });
            Scenario("Recovery after a failure after the setter", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                ControlJournal? atSetter = null;
                devices.Before("D1", _ => atSetter = store.Recovery().Pending);
                devices.Refuse("D1", live => live.Blocked = true, late: true);
                Refusal(() => apply("p", [off]));
                var recovery = store.Recovery();
                check(atSetter?.Plan.Controls!.Changes[0].Fields is ["D1"] && atSetter.Attempted == 1, "The pending record already names D1 when D1's setter starts");
                devices.Blocked = false;
                check(store.Recover(recovery.PendingHash!) && devices.Show() == "D1=True,D2=True,D3=True", "Recovery puts back a device written just before the failure (" + devices.Show() + ")");
            });
            Scenario("PowerShell locked down part-way", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                devices.Blocked = true;
                var untouched = Refusal(() => apply("p", [off]));
                check(AppLog.Refusal(untouched) == AppLog.FullLanguageRequired && devices.Show() == "D1=True,D2=True" && store.Recovery().Pending is null, "A change refused before its first write says that nothing was changed: " + untouched);
                devices.Blocked = false;
                devices.Refuse("D2", live => live.Blocked = true);
                var written = Refusal(() => apply("p", [off]));
                var recovery = store.Recovery();
                check(AppLog.Refusal(written) == AppLog.FullLanguageUnfinished && devices.Show() == "D1=False,D2=True" && recovery.Pending is not null, "A written change whose undo is refused says that it may not be finished, and stays pending: " + written);
                var again = Refusal(() => store.Recover(recovery.PendingHash!));
                check(AppLog.Refusal(again) == AppLog.FullLanguageUnfinished && store.Recovery().Pending is not null, "Recovery refused again says the same and stays pending: " + again);
                devices.Blocked = false;
                check(AppLog.Refusal(AppLog.FullLanguageUnfinished) == AppLog.FullLanguageUnfinished && store.Recover(store.Recovery().PendingHash!) && devices.Show() == "D1=True,D2=True", "Recovery puts the change back once PowerShell works (" + devices.Show() + ")");
            });
            Scenario("A failed change to an owned device that is gone", new() { ["D1"] = false, ["D2"] = false, ["D3"] = false }, (devices, store, apply) =>
            {
                apply("p", [off]);
                devices.Refuse("D2", live => live.Unplug("D1"));
                Refusal(() => apply("p", [on]));
                devices.Plug("D1");
                var undo = apply("p", []);
                check(devices.Show() == "D1=False,D2=False,D3=False" && undo.LeftAsChanged.Length == 0 && store.ReadState()!.Profiles.Length == 0,
                    "Undo still puts back the original of an owned device a failed change wrote before it was gone (" + devices.Show() + ")");
            });
            Scenario("Rollback over a device whose identity changed", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D2", live => live.Versions["D1"] = "replaced");
                Refusal(() => apply("p", [off]));
                check(store.Recovery().Pending is not null && !devices.Live["D1"], "Rollback does not write a device whose identity changed and keeps recovery pending");
                devices.Versions.Remove("D1");
                var recovery = store.Recovery();
                check(store.Recover(recovery.PendingHash!) && devices.Show() == "D1=True,D2=True,D3=True", "Recovery finishes once the same device is back");
            });
            Scenario("The same choice on another device while a claim is kept", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                apply("p", [off]); devices.Unplug("D2"); apply("p", []);
                var refused = Refusal(() => apply("q", [off]));
                check(refused == "" && !devices.Live["D1"] && Claims(store) == "p:{\"D2\":false};q:{\"D1\":false}", "Another profile can set the same choice on the devices that are here: " + refused + " " + Claims(store));
                apply("q", []); devices.Plug("D2"); apply("p", []);
                check(devices.Show() == "D1=True,D2=True" && store.ReadState()!.Profiles.Length == 0, "Undoing both profiles restores every device (" + devices.Show() + ")");
            });
            Scenario("A failed intent save", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                string? locked = null; var refused = ""; var reached = false;
                devices.After("D1", live => { live.Live["D2"] = false; locked = Lock(); });
                devices.Before("D2", _ => reached = true);
                try { refused = Refusal(() => apply("p", [off])); }
                finally { if (locked is not null) Unlock(locked); }
                check(locked is not null, "The recovery key was locked when D1's setter finished");
                check(refused.Split(" Recovery remains pending: ") is [var saving, _] && saving.Contains("failed with registry status", StringComparison.Ordinal) && !reached && store.Recovery().Pending?.Plan.Controls!.Changes[0].Fields is ["D1"],
                    "Saving D2's intent was attempted and refused before D2's setter ran, so the saved record still names only D1: " + refused);
                check(devices.Show() == "D1=True,D2=False,D3=True", "When saving the next intent fails, rollback follows the saved record and keeps another program's value (" + devices.Show() + ")");
                var recovery = store.Recovery();
                check(recovery.Pending is null || store.Recover(recovery.PendingHash!) && devices.Show() == "D1=True,D2=False,D3=True", "Recovery from the saved record keeps that value too (" + devices.Show() + ")");
            });
            Scenario("Undo with one device gone and another rebound", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                apply("p", [off]); devices.Unplug("D2"); devices.Versions["D1"] = "replaced";
                apply("p", []);
                check(!devices.Live["D1"] && Claims(store) == "p:{\"D1\":false,\"D2\":false}", "Undo leaves a device whose identity changed and keeps its claim: " + devices.Show() + " " + Claims(store));
                devices.Versions.Remove("D1"); devices.Plug("D2"); apply("p", []);
                check(devices.Show() == "D1=True,D2=True" && store.ReadState()!.Profiles.Length == 0, "Undo restores both once the same devices are back (" + devices.Show() + ")");
            });
            Scenario("An owed device that comes back rebound", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D2", live => live.Unplug("D1")); Refusal(() => apply("p", [off]));
                devices.Plug("D1"); devices.Versions["D1"] = "replaced"; apply("p", []);
                check(!devices.Live["D1"] && Claims(store) == "p:{\"D1\":false}", "Undo does not write an owed device whose identity changed: " + devices.Show() + " " + Claims(store));
                devices.Versions.Remove("D1"); apply("p", []);
                check(devices.Show() == "D1=True,D2=True" && store.ReadState()!.Profiles.Length == 0, "Undo restores it once the same device is back (" + devices.Show() + ")");
            });
            Scenario("Rollback with one rebound device among several", new() { ["D1"] = true, ["D2"] = true, ["D3"] = true }, (devices, store, apply) =>
            {
                devices.Refuse("D3", live => live.Versions["D1"] = "replaced"); Refusal(() => apply("p", [off]));
                check(devices.Show() == "D1=False,D2=True,D3=True" && store.Recovery().Pending is not null, "Rollback restores the device with the same identity and keeps the rebound one pending (" + devices.Show() + ")");
                devices.Versions.Remove("D1"); var recovery = store.Recovery();
                check(store.Recover(recovery.PendingHash!) && devices.Show() == "D1=True,D2=True,D3=True", "Recovery finishes once the same device is back (" + devices.Show() + ")");
            });
            Scenario("A failed reapply after another program changed a device", new() { ["D1"] = false, ["D2"] = false, ["D3"] = false }, (devices, store, apply) =>
            {
                apply("p", [off]); devices.Live["D1"] = true; devices.Live["D2"] = true;
                devices.Refuse("D2", live => live.Unplug("D1")); Refusal(() => apply("p", [off]));
                devices.Plug("D1"); apply("p", []);
                check(devices.Live["D1"] && store.ReadState()!.Profiles.Length == 0, "Undo puts back the value the device had just before the failed write (" + devices.Show() + ")");
            });
            Scenario("Editing a profile while its only device is gone", new() { ["D1"] = true }, (devices, store, apply) =>
            {
                apply("p", [off]); devices.Unplug("D1"); devices.Gone = true; apply("p", []);
                var task = new TweakSelection("flag", "off");
                var edited = Refusal(() => apply("p", [task]));
                TweakPlan? kept = null;
                var again = Refusal(() => kept = apply("p", [off, task]));
                check(kept?.Scripted == true, "A review that keeps a gone device's claim still counts as one that starts PowerShell");
                check(edited == "" && again == "" && devices.Flags.TryGetValue(flag.Key, out var set) && !set && Claims(store).Contains("{\"D1\":false}"), "Other settings in the profile can be reviewed and the gone device keeps its record: " + edited + again + " " + Claims(store));
                devices.Gone = false; devices.Plug("D1"); apply("p", []);
                check(devices.Show() == "D1=True" && devices.Flags.TryGetValue(flag.Key, out var restored) && restored && store.ReadState()!.Profiles.Length == 0, "Undo restores the device and the other setting (" + devices.Show() + ")");
            });
            Fixture("A partial offload write", new Offload(), offloads, (fixture, apply) =>
            {
                var failed = Refusal(() => apply("p", [new(lso.Id, lso.Options.Single(option => option.Name.Contains("False")).Id)]));
                var adapter = (Offload)fixture.Controls;
                check(failed != "" && fixture.Store.Recovery().Pending is null && adapter.Writes.SequenceEqual(["{\"ipv4v1\":false,\"ipv4\":true,\"ipv6\":true}", "{\"ipv4v1\":true,\"ipv4\":true,\"ipv6\":true}"]),
                    "Rollback restores the protocol a partial offload write changed (" + string.Join(" then ", adapter.Writes) + ", " + failed + ")");
            });
            Scenario("Undoing another profile while a kept device is gone", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                devices.Versions["D1"] = "v1"; devices.Versions["D2"] = "v1";
                apply("p", [off]); devices.Unplug("D2"); apply("p", []);
                apply("q", [off]); apply("q", []);
                var row = JsonSerializer.Serialize(store.ReadState()!.Controls![0].Applied);
                check(row.Contains("\"D2:v1\"", StringComparison.Ordinal) && Claims(store) == "p:{\"D2\":false}", "The kept device keeps its identity mark after another profile is undone: " + row);
                devices.Plug("D2"); devices.Versions["D2"] = "rebound"; apply("p", []);
                check(!devices.Live["D2"] && Claims(store) == "p:{\"D2\":false}", "Undo still does not write a rebound device (" + devices.Show() + ")");
                devices.Versions["D2"] = "v1"; apply("p", []);
                check(devices.Show() == "D1=True,D2=True" && store.ReadState()!.Profiles.Length == 0, "Undo restores it once the same device is back (" + devices.Show() + ")");
            });
            Scenario("A device that joins after the row is owned, then comes back rebound", new() { ["D1"] = true, ["D2"] = true }, (devices, store, apply) =>
            {
                devices.Versions["D1"] = "v1"; devices.Versions["D2"] = "v1";
                apply("p", [off]); devices.Live["D3"] = true; devices.Versions["D3"] = "v1";
                apply("q", [off]); devices.Unplug("D3"); apply("q", []); apply("p", []);
                devices.Plug("D3"); devices.Versions["D3"] = "rebound"; apply("q", []);
                check(!devices.Live["D3"] && Claims(store) == "q:{\"D3\":false}", "Undo does not write a device that joined later and came back rebound: " + devices.Show() + " " + Claims(store));
                devices.Versions["D3"] = "v1"; apply("q", []);
                check(devices.Show() == "D1=True,D2=True,D3=True" && store.ReadState()!.Profiles.Length == 0, "Undo restores it once the same device is back (" + devices.Show() + ")");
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
        private bool _late;
        private readonly Dictionary<string, Action<Devices>> _after = [];
        private readonly Dictionary<string, Action<Devices>> _before = [];
        public void Before(string device, Action<Devices> action) => _before[device] = action;
        public Dictionary<string, bool> Flags { get; } = [];
        public bool Gone { get; set; }
        public void After(string device, Action<Devices> action) => _after[device] = action;
        private Action<Devices>? _during;
        public Dictionary<string, string> Versions { get; } = [];
        public Dictionary<string, bool> Live { get; } = live;
        public bool Blocked { get; set; }
        public void Unplug(string device) { _away[device] = Live[device]; Live.Remove(device); }
        public void Plug(string device) { Live[device] = _away[device]; _away.Remove(device); }
        public void Refuse(string device, Action<Devices> during, bool late = false) { _refuse = device; _during = during; _late = late; }
        public string Show() => string.Join(",", Live.OrderBy(item => item.Key, StringComparer.Ordinal).Select(item => item.Key + "=" + item.Value));
        public TweakControlRead Read(ControlAddress address) => address.Kind != "device-power" ? new(address, address.Key, address.Key, ControlValues.From(Flags.GetValueOrDefault(address.Key, true)))
            : Gone ? throw new TweakResourceChangedException("No devices expose the supported power-management property.") : new(address, "device-power:non-network:enabled", "device-power:non-network:" + string.Join('|', Live.Keys.Order(StringComparer.Ordinal).Select(name => Versions.TryGetValue(name, out var version) ? name + ":" + version : name)),
            ControlValues.From(Live.OrderBy(item => item.Key, StringComparer.Ordinal).ToDictionary(item => item.Key, item => item.Value)));
        public void Write(TweakControlRead before, JsonElement after)
        {
            if (!Read(before.Address).Same(before)) throw Unwritten(new InvalidDataException("Windows control changed before execution: " + before.Address.Target));
            if (Blocked) throw Unwritten(new IOException("Controlled write block: FULL_LANGUAGE_REQUIRED"));
            if (before.Address.Kind != "device-power") { Flags[before.Address.Key] = after.GetBoolean(); return; }
            foreach (var device in after.EnumerateObject().OrderBy(item => item.Name, StringComparer.Ordinal))
            {
                if (device.Name == _refuse && !_late) { _refuse = null; _during?.Invoke(this); throw Unwritten(new IOException("Controlled refusal at " + device.Name)); }
                if (_before.Remove(device.Name, out var first)) first(this);
                if (Live.ContainsKey(device.Name)) Live[device.Name] = device.Value.GetBoolean();
                if (device.Name == _refuse) { _refuse = null; _during?.Invoke(this); throw new IOException("Controlled failure after writing " + device.Name); }
                if (_after.Remove(device.Name, out var action)) action(this);
            }
        }
        internal static Exception Unwritten(Exception error)
        {
            error.Data[ControlExecution.Unwritten] = true;
            return error;
        }
    }
    sealed class Offload : IControlStore
    {
        private const string Adapter = "{11111111-1111-1111-1111-111111111111}";
        private Dictionary<string, bool> _fields = new() { ["ipv4v1"] = true, ["ipv4"] = true, ["ipv6"] = true };
        private bool _partial = true;
        public List<string> Writes { get; } = [];
        public TweakControlRead Read(ControlAddress address) => new(address with { Target = "interfaces:" + Adapter[1..^1] }, "network-adapter:interfaces:" + Adapter[1..^1] + ":lso",
            "network-adapter:" + Adapter + ":PCI\\FIXTURE:1:Fixture adapter", ControlValues.From(new Dictionary<string, Dictionary<string, bool>> { [Adapter] = new(_fields) }));
        public void Write(TweakControlRead before, JsonElement after)
        {
            if (!Read(before.Address).Same(before)) throw Devices.Unwritten(new InvalidDataException("Windows control changed before execution: " + before.Address.Target));
            var wanted = after.GetProperty(Adapter).Deserialize<Dictionary<string, bool>>()!;
            if (_partial) _fields["ipv4v1"] = wanted["ipv4v1"]; else _fields = wanted;
            _partial = false; Writes.Add(JsonSerializer.Serialize(_fields));
        }
    }
}
