using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class RegistryTweakChecks
{
    public const string Root = @"Software\RooIndustriesTweakTests\ec3d917cb672498785218eb3d0aa790f";
    [DllImport("advapi32.dll")] static extern int RegQueryInfoKey(SafeRegistryHandle key, IntPtr className, IntPtr classLength, IntPtr reserved, IntPtr subKeys,
        IntPtr maxSubKey, IntPtr maxClass, IntPtr values, IntPtr maxValueName, IntPtr maxValue, IntPtr security, out long written);
    public static void WayBack(string files, Action<bool, string> check, Action<Action, string> reject)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(Root)) if (existing is not null) throw new InvalidDataException("The native fixture already exists; it will not be reused.");
        var parentExisted = false;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var store = new RegistryTweakStore(new("CurrentUser", "Registry64", Root + @"\Recovery", "value", "State"));
        var candidates = new[] { "PairA", "PairB" }.SelectMany(key => new[] { "First", "Second" }.Select(name => new RegistryAddress("CurrentUser", "Registry64", Root + @"\" + key, "value", name))).ToArray();
        (RegistryAddress Locked, RegistryAddress First) Roles(Func<RegistryAddress, string> id)
        {
            var lowest = candidates.MinBy(id, StringComparer.Ordinal)!;
            return (lowest, candidates.First(address => address.KeyPath != lowest.KeyPath && address.ValueName == "First"));
        }
        foreach (var sid in new[] { "S-1-5-21-1-2-3-1001", "S-1-5-21-111111111-222222222-333333333-500", "S-1-5-18", "S-1-12-1-1234567890-1234567890-1234567890-1234567890" })
        {
            string Simulated(RegistryAddress address) => new TweakRead { Address = address, NativeKey = @"\REGISTRY\USER\" + sid + @"\" + address.KeyPath, KeyExists = true, MissingKeys = [], Value = null }.Id;
            var (low, pair) = Roles(Simulated);
            check(string.CompareOrdinal(Simulated(low), Simulated(pair)) < 0 && string.CompareOrdinal(Simulated(low), Simulated(pair with { ValueName = "Second" })) < 0,
                "The refused fixture value sorts before both values it is checked against, for account " + sid);
        }
        var (locked, first) = Roles(address => store.Read(address).Id);
        var second = first with { ValueName = "Second" };
        var parentKey = Root + @"\Parent";
        var child = locked with { KeyPath = parentKey + @"\Missing", ValueName = "Child" };
        TweakDefinition On(string id, RegistryAddress target) => new(id, id, "Fixture", "Disposable registry setting", 10240, 99999, ["*"], "none",
            [new("on", "On", [new(target, 1)])], [new("Roo Industries", "native fixture", "disposable registry execution")]);
        var setting = new TweakDefinition("locked", "locked", "Fixture", "Disposable registry setting", 10240, 99999, ["*"], "none",
            [new("zero", "Zero", [new(locked, 0)]), new("remove", "Remove this override", [new(locked, null)])], [new("Roo Industries", "native fixture", "disposable registry execution")]);
        var preset = new TweakPreset("way-back", "Way back", [new("locked", "remove"), new("first", "on"), new("second", "on")]);
        var engine = new TweakEngine(new TweakCatalog(1, "fixture", [setting, On("first", first), On("second", second), On("child", child)], [preset]), store);
        (string?, RegistryValueKind, long) Locked()
        {
            using var key = hive.OpenSubKey(locked.KeyPath)!;
            if (RegQueryInfoKey(key.Handle, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, out var written) != 0) throw new InvalidDataException("The fixture key time is unreadable.");
            return (key.GetValue(locked.ValueName)?.ToString(), key.GetValueKind(locked.ValueName), written);
        }
        object? Open(string name) { using var key = hive.OpenSubKey(first.KeyPath); return key?.GetValue(name); }
        string[] Offered() => engine.Detect().Settings.Single(status => status.Id == "locked").AvailableChoices ?? [];
        var deny = new RegistryAccessRule(WindowsIdentity.GetCurrent().User!, RegistryRights.SetValue, AccessControlType.Deny);
        void Deny(bool add)
        {
            using var key = hive.OpenSubKey(locked.KeyPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ReadPermissions | RegistryRights.ChangePermissions)!;
            var security = key.GetAccessControl();
            if (add) security.AddAccessRule(deny); else security.RemoveAccessRule(deny);
            key.SetAccessControl(security);
        }
        try
        {
            using (var key = hive.CreateSubKey(locked.KeyPath)) key.SetValue(locked.ValueName, 1, RegistryValueKind.DWord);
            var writable = Locked();
            check(engine.Preview("locked", [new("locked", "remove")]).Changes.Length == 1 && Locked() == writable,
                "Review of a delete Windows allows both ways passes, and its way-back check leaves the data, type and key write time unchanged");
            Deny(true);
            try
            {
                var refused = Locked();
                check(Offered() is ["zero", "remove"], "The page still shows both choices for a value Windows won't write");
                reject(() => engine.Preview("locked", [new("locked", "remove")]), "Review refuses a delete whose undo Windows would refuse");
                reject(() => engine.Preview("locked", [new("locked", "zero")]), "Review refuses a write Windows would refuse");
                var plan = engine.PreviewPreset("preset", "way-back");
                check(plan.Skipped is ["locked"] && plan.Changes.Length == 2 && plan.Selections.Length == 2,
                    "A preset skips the refused choice and still checks the two values after it in the same key: " + string.Join(", ", plan.Skipped ?? []));
                check(Locked() == refused && Open("First") is null && Open("Second") is null, "Refused reviews and the preset review leave every value, type and key write time unchanged");
                var path = Path.Combine(files, plan.OperationId + ".json"); OperationFiles.Write(path, plan);
                engine.Apply(path, OperationFiles.HashFile(path));
                check(Equals(Open("First"), 1) && Equals(Open("Second"), 1) && Locked() == refused, "Applying that preset writes the two allowed values and leaves the refused one alone");
                var undo = engine.Preview("preset", []); path = Path.Combine(files, undo.OperationId + ".json"); OperationFiles.Write(path, undo);
                engine.Apply(path, OperationFiles.HashFile(path));
                check(Open("First") is null && Open("Second") is null, "Undo of the preset removes both values");
            }
            finally { Deny(false); }
            check(engine.Preview("locked", [new("locked", "remove")]).Changes.Length == 1, "Review passes again once Windows allows the write");

            hive.CreateSubKey(parentKey).Dispose();
            using (var key = hive.OpenSubKey(parentKey)) check(engine.Preview("child", [new("child", "on")]).Changes is [{ Before.KeyExists: false }] && key!.SubKeyCount == 0,
                "A write into a missing key is checked by creating, writing and removing the key in a rolled-back transaction, and leaves no key behind");
            var user = WindowsIdentity.GetCurrent().User!;
            foreach (var (rule, what) in new[]
            {
                (new RegistryAccessRule(user, RegistryRights.CreateSubKey, AccessControlType.Deny), "whose parent refuses creating it"),
                (new RegistryAccessRule(user, RegistryRights.Delete, InheritanceFlags.ContainerInherit, PropagationFlags.InheritOnly, AccessControlType.Deny), "whose created key couldn't be removed again"),
            })
            {
                void Rule(bool add)
                {
                    using var key = hive.OpenSubKey(parentKey, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ReadPermissions | RegistryRights.ChangePermissions)!;
                    var security = key.GetAccessControl();
                    if (add) security.AddAccessRule(rule); else security.RemoveAccessRule(rule);
                    key.SetAccessControl(security);
                }
                Rule(true);
                try
                {
                    var refusal = "";
                    try { engine.Preview("child", [new("child", "on")]); } catch (InvalidDataException error) { refusal = error.Message; }
                    using var key = hive.OpenSubKey(parentKey);
                    check(refusal == "child is not supported on this Windows build or edition." && key!.SubKeyCount == 0, "A write into a missing key " + what + " is refused at review and leaves no key behind: " + refusal);
                }
                finally { Rule(false); }
            }

            var gone = locked with { KeyPath = Root + @"\Gone", ValueName = "Gone" };
            using (var key = hive.CreateSubKey(gone.KeyPath)) key.SetValue("Gone", 1, RegistryValueKind.DWord);
            var stale = store.Read(gone);
            hive.DeleteSubKeyTree(gone.KeyPath);
            long RootTime() { using var key = hive.OpenSubKey(Root)!; return RegQueryInfoKey(key.Handle, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, out var written) == 0 ? written : -1; }
            var rootBefore = RootTime();
            var answers = store.Writable([(stale, [null, stale.Value])]);
            using (var key = hive.OpenSubKey(gone.KeyPath)) check(answers is [false] && key is null && RootTime() == rootBefore,
                "A key deleted after it was read makes the way-back check refuse, without creating the key or touching its parent");
        }
        finally { Remove(hive, parentExisted, check); }
    }
    public static void Run(string files, Action<bool, string> check, Action<Action, string> reject)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(Root)) if (existing is not null) throw new InvalidDataException("The native fixture already exists; it will not be reused.");
        var parentExisted = false;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var address = new RegistryAddress("CurrentUser", "Registry64", Root + @"\Settings", "value", "Enabled");
        var other = address with { ValueName = "Other" };
        var recovery = address with { KeyPath = Root + @"\Recovery", ValueName = "State" };
        TweakDefinition Definition(string id, RegistryAddress target) => new(id, id, "Fixture", "Disposable registry setting", 10240, null, ["*"], "none",
            [new("zero", "Zero", [new(target, 0)]), new("one", "One", [new(target, 1)])], [new("Roo Industries", "native fixture", "disposable registry execution")]);
        var catalog = new TweakCatalog(1, "fixture", [Definition("first", address), Definition("alias", address with { View = "Registry32", ValueName = "ENABLED" }), Definition("other", other)], []);
        var store = new RegistryTweakStore(recovery); var engine = new TweakEngine(catalog, store);
        (string Path, string Hash, TweakPlan Plan) Preview(string id, TweakSelection[] selected)
        {
            var plan = engine.Preview(id, selected); var path = Path.Combine(files, plan.OperationId + ".json");
            OperationFiles.Write(path, plan); return (path, OperationFiles.HashFile(path), plan);
        }
        TweakState Apply(string id, TweakSelection[] selected) { var plan = Preview(id, selected); return engine.Apply(plan.Path, plan.Hash).State; }
        object? Value(string name) { using var key = hive.OpenSubKey(address.KeyPath); return key?.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames); }
        byte[]? State() { using var key = hive.OpenSubKey(recovery.KeyPath); return key?.GetValue("State") as byte[]; }
        try
        {
            var initial = Preview("a", [new("first", "zero"), new("alias", "zero")]);
            check(initial.Plan.Changes.Length == 1, "Native key identity merges shared 32/64-bit aliases and case variants");
            engine.Apply(initial.Path, initial.Hash);
            using (var key = hive.OpenSubKey(address.KeyPath)) check(key?.GetValueKind("Enabled") == RegistryValueKind.DWord && Equals(key.GetValue("Enabled"), 0), "Independent registry API reads the requested type and value");
            var shared = Apply("b", [new("first", "zero")]);
            check(shared.History[^1].Changes.Length == 0, "Second native profile claims an existing value without a duplicate write");
            Apply("a", []); check(Equals(Value("Enabled"), 0), "Native shared value remains while another profile requires it");
            Apply("b", []);
            using (var key = hive.OpenSubKey(address.KeyPath)) check(key is null, "Native last-owner restore removes only the created empty setting keys");
            new TweakEngine(catalog, new RegistryTweakStore(recovery)).Apply(initial.Path, initial.Hash);
            check(Value("Enabled") is null, "Native committed receipt prevents an old retry from reapplying restored settings");

            using (var key = hive.CreateSubKey(address.KeyPath)) key.SetValue("Enabled", "original", RegistryValueKind.String);
            Apply("typed", [new("first", "zero")]); Apply("typed", []);
            using (var key = hive.OpenSubKey(address.KeyPath)) check(key?.GetValueKind("Enabled") == RegistryValueKind.String && Equals(key.GetValue("Enabled"), "original"), "Native restore reproduces a different original registry type");

            var stale = Preview("drift", [new("first", "one")]);
            using (var key = hive.OpenSubKey(address.KeyPath, true)) key!.SetValue("Enabled", 91, RegistryValueKind.DWord);
            reject(() => engine.Apply(stale.Path, stale.Hash), "Native external writer invalidates a reviewed plan");
            check(Equals(Value("Enabled"), 91), "Native external value survives review rejection");

            var fault = Preview("atomic", [new("first", "one"), new("other", "one")]);
            var stateBefore = State()!;
            var broken = fault.Plan with { Changes = fault.Plan.Changes.Select((change, index) => index == 1 ? change with { After = new(change.Before.Address.ValueName!, 4, [1]) } : change).ToArray() };
            reject(() => store.Commit(broken, fault.Hash), "Native failure during a multi-value transaction aborts the commit");
            check(Equals(Value("Enabled"), 91) && Value("Other") is null && State()!.SequenceEqual(stateBefore), "Native transaction rolls back its earlier write and its recovery state together");

            Apply("atomic", [new("first", "one"), new("other", "one")]);
            Apply("atomic", []);
            check(Equals(Value("Enabled"), 91) && Value("Other") is null, "Native full apply and restore preserve an original value and an absent value together");

            var restart = Preview("restart", [new("other", "one")]); engine.Apply(restart.Path, restart.Hash);
            var boot = RegistryTweakStore.CurrentBoot();
            check(boot is not null && RegistryTweakStore.SameBoot(boot), "Windows exposes a boot identifier for restart checks");
            void AwaitRestart(string bootId)
            {
                using var key = hive.CreateSubKey(recovery.KeyPath);
                key.SetValue("Pending", System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new ControlJournal(restart.Plan with { Controls = new([], [], []) }, restart.Hash, 0, "awaiting-restart", bootId), OperationFiles.Json), RegistryValueKind.Binary);
            }
            AwaitRestart(boot!);
            var sameBoot = "";
            try { store.Recover(store.Recovery().PendingHash!); } catch (InvalidDataException error) { sameBoot = error.Message; }
            check(sameBoot == RegistryTweakStore.RestartAgain && sameBoot.Contains("not Shut down", StringComparison.Ordinal),
                "A restart check with the same boot marker, as after a Fast Startup shutdown, keeps the pending feature record and says to choose Restart: " + sameBoot);
            check(store.Recovery().Pending is not null, "The pending feature record survives a same-boot restart check");
            AwaitRestart("boot:" + Guid.NewGuid().ToString("N"));
            check(store.Recover(store.Recovery().PendingHash!) && store.Recovery().Pending is null, "A restart check after a new boot closes the pending feature record");
            Apply("restart", []);
        }
        finally { Remove(hive, parentExisted, check); }
    }
    public static void WindowsDefaults(string files, string repo, TweakCatalog catalog, Action<bool, string> check, Action<Action, string> reject)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(Root)) if (existing is not null) throw new InvalidDataException("The native fixture already exists; it will not be reused.");
        var parentExisted = false;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var recovery = new RegistryAddress("CurrentUser", "Registry64", Root + @"\Recovery", "value", "State");
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "backend", "catalogs", "windows-default-values.json")));
        byte[]? State() { using var key = hive.OpenSubKey(recovery.KeyPath); return key?.GetValue("State") as byte[]; }
        try
        {
            foreach (var stock in document.RootElement.GetProperty("values").EnumerateArray())
            {
                var (hiveName, path, name, kept) = (stock.GetProperty("hive").GetString(), stock.GetProperty("keyPath").GetString()!, stock.GetProperty("valueName").GetString()!, stock.GetProperty("dword").GetUInt32());
                bool Kept(RegistryAddress address) => address.Hive == hiveName && address.KeyPath.Equals(path, StringComparison.OrdinalIgnoreCase) && string.Equals(address.ValueName, name, StringComparison.OrdinalIgnoreCase);
                var (fixture, missing) = (Root + @"\Stock\" + path, Root + @"\Missing\" + path);
                var definition = catalog.Settings.Single(setting => setting.Options.Any(option => option.Changes.Any(change => Kept(change.Address))));
                TweakDefinition Remap(string target)
                {
                    var moved = definition with { Options = definition.Options.Select(option => option with { Changes = option.Changes.Select(change => Kept(change.Address) ? change with { Address = change.Address with { Hive = "CurrentUser", KeyPath = target } } : change).ToArray() }).ToArray() };
                    if (moved.Options.Any(option => option.Controls is { Length: > 0 } || option.Changes.Any(change => change.Address.Hive != "CurrentUser" || !change.Address.KeyPath.StartsWith(Root + @"\", StringComparison.Ordinal))))
                        throw new InvalidDataException(definition.Name + " also changes a target outside the fixture; it will not be applied.");
                    return moved;
                }
                var row = Remap(fixture);
                var reset = row.Options.Single(option => option.Name is "Windows default" or "Remove this override");
                var other = row.Options.First(option => option.Id != reset.Id);
                var on = other.Changes.Single().Dword!.Value;
                var legacy = row with { Options = row.Options.Select(option => option.Id == reset.Id ? option with { Name = "Remove this override", Changes = option.Changes.Select(change => change with { Dword = null }).ToArray() } : option).ToArray() };
                TweakEngine Engine(TweakDefinition setting) => new(catalog with { Settings = [setting], Presets = [], Incompatible = null }, new RegistryTweakStore(recovery));
                var engine = Engine(row);
                (string Path, string Hash, TweakPlan Plan) Preview(TweakEngine with, string id, TweakSelection[] selected)
                {
                    var plan = with.Preview(id, selected); var file = Path.Combine(files, plan.OperationId + ".json");
                    OperationFiles.Write(file, plan); return (file, OperationFiles.HashFile(file), plan);
                }
                void Apply(TweakEngine with, string id, TweakSelection[] selected) { var plan = Preview(with, id, selected); with.Apply(plan.Path, plan.Hash); }
                TweakSelection[] Pick(TweakOption option) => [new(row.Id, option.Id)];
                uint? Dword() { using var key = hive.OpenSubKey(fixture); return key?.GetValue(name) is int data && key.GetValueKind(name) == RegistryValueKind.DWord ? unchecked((uint)data) : null; }
                bool Present() { using var key = hive.OpenSubKey(fixture); return key?.GetValue(name) is not null; }
                bool Siblings() { using var key = hive.OpenSubKey(fixture); return Equals(key?.GetValue("Behavior"), 73760) && Equals(key?.GetValue("policytype"), 4); }
                void Set(uint? value) { using var key = hive.CreateSubKey(fixture); if (value is { } data) key.SetValue(name, unchecked((int)data), RegistryValueKind.DWord); else key.DeleteValue(name, false); }
                using (var key = hive.CreateSubKey(fixture)) { key.SetValue("Behavior", 73760, RegistryValueKind.DWord); key.SetValue("policytype", 4, RegistryValueKind.DWord); }
                Set(kept);

                var untouched = Preview(engine, "stock", Pick(reset));
                check(untouched.Plan.Changes.Length == 0, definition.Name + ": Windows default on stock Windows changes nothing");
                engine.Apply(untouched.Path, untouched.Hash);
                check(Dword() == kept && Siblings(), definition.Name + ": Windows default keeps Windows' REG_DWORD " + kept + " and the policy's other values");
                Apply(engine, "stock", []);
                check(Dword() == kept && Siblings(), definition.Name + ": Undo after Windows default on stock Windows leaves Windows' value");

                Apply(engine, "on", Pick(other));
                check(Dword() == on && Siblings(), definition.Name + ": " + other.Name + " writes REG_DWORD " + on);
                Apply(engine, "on", []);
                check(Dword() == kept && Siblings(), definition.Name + ": Undo after " + other.Name + " puts Windows' REG_DWORD " + kept + " back");

                Set(on);
                Apply(engine, "reset", Pick(reset));
                check(Dword() == kept && Siblings(), definition.Name + ": Windows default turns an earlier " + on + " back into Windows' " + kept);
                Apply(engine, "reset", []);
                check(Dword() == on && Siblings(), definition.Name + ": Undo after Windows default restores the exact earlier REG_DWORD " + on);

                Set(null);
                Apply(engine, "absent", Pick(reset));
                check(Dword() == kept && Siblings(), definition.Name + ": Windows default puts Windows' value back after something deleted it");
                Apply(engine, "absent", []);
                check(!Present() && Siblings(), definition.Name + ": Undo after that removes only the value it wrote and keeps the policy key and its other values");
                Apply(Engine(Remap(missing)), "missing", Pick(reset));
                using (var key = hive.OpenSubKey(missing)) check(key?.GetValueKind(name) == RegistryValueKind.DWord && Equals(key.GetValue(name), unchecked((int)kept)), definition.Name + ": Windows default writes Windows' value where the policy key is missing");
                Apply(Engine(Remap(missing)), "missing", []);
                using (var key = hive.OpenSubKey(Root + @"\Missing")) check(key is null, definition.Name + ": Undo there removes the policy keys it created");

                Set(kept);
                Apply(Engine(legacy), "legacy", Pick(reset));
                check(!Present() && Siblings(), definition.Name + ": the older catalog's Remove this override deleted Windows' value");
                reject(() => Engine(row).Preview("other", Pick(reset)), definition.Name + ": another profile can't pick Windows default while the older app's profile still holds the removal");
                check(!Present() && Siblings(), definition.Name + ": that refused review writes nothing");
                Apply(Engine(row), "legacy", []);
                check(Dword() == kept && Siblings(), definition.Name + ": after an update and restart, Undo of a profile the older app applied puts Windows' REG_DWORD " + kept + " back");
                Apply(Engine(legacy), "saved", Pick(reset));
                Apply(Engine(row), "saved", Pick(reset));
                check(Dword() == kept && Siblings(), definition.Name + ": reviewing the older app's saved choice again after an update writes Windows' value back");
                Apply(Engine(row), "saved", []);
                check(Dword() == kept && Siblings() && engine.Detect().State?.Profiles.Length is null or 0, definition.Name + ": Undo of that profile leaves Windows' value and no profile behind");

                Set(on);
                var fault = Preview(engine, "fault", Pick(reset));
                var before = State();
                reject(() => new RegistryTweakStore(recovery).Commit(fault.Plan with { Changes = [.. fault.Plan.Changes, fault.Plan.Changes.Single() with { After = new(name, 4, [1]) }] }, fault.Hash),
                    definition.Name + ": a Windows default write followed by a failing write in the same transaction is rejected");
                check(Dword() == on && Siblings() && (State() ?? []).SequenceEqual(before ?? []), definition.Name + ": the rolled-back write leaves the earlier value and the recovery record unchanged");
            }
        }
        finally { Remove(hive, parentExisted, check); }
    }
    sealed class HeldControl(JsonElement value) : IControlStore
    {
        public JsonElement Value { get; private set; } = value;
        public int Reads { get; private set; }
        public int PauseAt { get; set; }
        public TweakControlRead Read(ControlAddress address)
        {
            if (++Reads == PauseAt)
            {
                Console.WriteLine("PAUSED");
                Console.Out.Flush();
                Thread.Sleep(Timeout.Infinite);
            }
            return new(address, "service:fixture:undo-sizes", "fixture-binding", Value, "Fixture service");
        }
        public void Write(TweakControlRead before, JsonElement after) => Value = after;
    }
    static (TweakCatalog Catalog, RegistryAddress Value, RegistryAddress Recovery) UndoFixture()
    {
        var value = new RegistryAddress("CurrentUser", "Registry64", Root + @"\Settings", "value", "Global");
        var dup = value with { KeyPath = Root + @"\Dup\Leaf" };
        var source = new TweakSource("Roo Industries", "native fixture", "disposable registry execution");
        TweakDefinition Row(string id, TweakOption option) =>
            new(id, id, "Fixture", "Disposable registry setting", 10240, 99999, ["*"], "none", [option], [source]);
        TweakDefinition Token(string id, RegistryAddress target, string name, string? set) =>
            Row(id, new("on", "On", [new(target, null, Token: new(name, set))]));
        var service = new ControlAssignment(new("service", "RooIndustriesUndoSizes", "startup"), ControlValues.From(3));
        TweakDefinition[] rows =
        [
            Token("swap", value, "SwapEffectUpgradeEnable", "1"), Token("vrr", value, "VRROptimizeEnable", "1"),
            Row("service", new("on", "On", [], Controls: [service])),
            Token("dupx", dup, "X", null), Token("dupz", dup, "Z", null), Token("dupy", dup, "Y", "1"),
        ];
        return (new(1, "fixture", rows, []), value, value with { KeyPath = Root + @"\Recovery", ValueName = "State" });
    }
    public static void UndoChild(string files)
    {
        var (catalog, _, recovery) = UndoFixture();
        var control = new HeldControl(ControlValues.From(3));
        var engine = new TweakEngine(catalog, new RegistryTweakStore(recovery, control));
        var plan = engine.Preview("a", []);
        var path = Path.Combine(files, plan.OperationId + ".json");
        OperationFiles.Write(path, plan);
        control.PauseAt = control.Reads * 2 + 1;
        engine.Apply(path, OperationFiles.HashFile(path));
        Console.WriteLine("APPLIED");
    }
    public static void UndoSizes(string files, Action<bool, string> check)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(Root))
            if (existing is not null) throw new InvalidDataException("The native fixture already exists.");
        var parentExisted = false;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var (catalog, value, recovery) = UndoFixture();
        var control = new HeldControl(ControlValues.From(2));
        var store = new RegistryTweakStore(recovery, control);
        var engine = new TweakEngine(catalog, store);
        void Apply(string id, params TweakSelection[] picks)
        {
            var plan = engine.Preview(id, picks);
            var path = Path.Combine(files, plan.OperationId + ".json");
            OperationFiles.Write(path, plan);
            engine.Apply(path, OperationFiles.HashFile(path));
        }
        string? Read(RegistryAddress target)
        {
            using var key = hive.OpenSubKey(target.KeyPath);
            return key?.GetValue("Global") as string;
        }
        string? Text() => Read(value);
        void Put(RegistryAddress target, string text)
        {
            using var key = hive.CreateSubKey(target.KeyPath);
            key.SetValue("Global", text, RegistryValueKind.String);
        }
        byte[] State()
        {
            using var key = hive.OpenSubKey(recovery.KeyPath)!;
            return (byte[])key.GetValue("State")!;
        }
        string[] Named()
        {
            using var key = hive.OpenSubKey(recovery.KeyPath)!;
            return key.GetValueNames().Where(name => name.Length == 64).Order().ToArray();
        }
        string[] Stored()
        {
            using var key = hive.OpenSubKey(recovery.KeyPath)!;
            bool Whole(string name) =>
                key.GetValueKind(name) == RegistryValueKind.Binary && OperationFiles.Hash((byte[])key.GetValue(name)!) == name;
            return Named().Where(Whole).ToArray();
        }
        string[] Referenced()
        {
            using var document = JsonDocument.Parse(State());
            IEnumerable<string> Find(JsonElement element) => element.ValueKind switch
            {
                JsonValueKind.Object => element.EnumerateObject().SelectMany(property =>
                    property.Name == "sha256" ? [property.Value.GetString()!] : Find(property.Value)),
                JsonValueKind.Array => element.EnumerateArray().SelectMany(Find),
                _ => [],
            };
            var root = document.RootElement;
            return Find(root.GetProperty("profiles")).Concat(Find(root.GetProperty("held"))).Distinct().Order().ToArray();
        }
        bool Exact() => Stored().SequenceEqual(Referenced()) && Named().SequenceEqual(Stored());
        string Undone(string text) => text.Replace("SwapEffectUpgradeEnable=1", "SwapEffectUpgradeEnable=0");
        Process? child = null;
        try
        {
            Put(value, "SwapEffectUpgradeEnable=0;Outside=" + new string('a', 2000) + ";");
            Apply("a", new("swap", "on"), new("service", "on"));
            Apply("b", new("vrr", "on"), new("service", "on"));
            check(Referenced().Length > 0 && Exact() && State().Length < 65536,
                "A held value over 1 KiB is saved once beside the receipt, referenced by its hash,"
                + " and the receipt names exactly the saved values");
            var grown = Text()!.Replace("Outside=" + new string('a', 2000), "Outside=" + new string('x', 100000));
            Put(value, grown);
            var (before, names) = (State(), Stored());
            var start = new ProcessStartInfo(Environment.ProcessPath!)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
            };
            if (Path.GetFileNameWithoutExtension(Environment.ProcessPath) == "dotnet")
                start.ArgumentList.Add(System.Reflection.Assembly.GetEntryAssembly()!.Location);
            start.ArgumentList.Add("--undo-kill-child");
            start.ArgumentList.Add(files);
            child = Process.Start(start)!;
            var errors = child.StandardError.ReadToEndAsync();
            var paused = child.StandardOutput.ReadLineAsync();
            var reached = paused.Wait(TimeSpan.FromMinutes(3)) && paused.Result == "PAUSED";
            child.Kill(entireProcessTree: true);
            child.WaitForExit();
            var kept = State().SequenceEqual(before) && Stored().SequenceEqual(names) && Exact() && Text() == grown;
            check(reached && kept && store.ReadState()!.Profiles.Length == 2,
                "Killed after writing the value, the receipt and its saved values but before committing them,"
                + " the Undo leaves the old receipt and every value it names, and the setting unchanged"
                + (reached ? "" : " (child: " + errors.Result + ")"));
            Apply("a");
            var holder = store.ReadState()!.Profiles.Single().Id;
            check(Text() == Undone(grown) && holder == "b" && Exact() && State().Length < 65536,
                "After another program grows the shared value to 200 KB, Undo of one holder commits,"
                + " restores only its field, and saves the grown values beside a receipt of " + State().Length + " bytes");
            Apply("b");
            var empty = store.Recovery() is { State.Profiles.Length: 0, Pending: null };
            var released = empty && Stored().Length == 0 && Exact();
            check(Text() == Undone(grown).Replace("VRROptimizeEnable=1;", "") && control.Value.GetInt32() == 2 && released,
                "Undo of the last holder, with a service change journaled beside the 200 KB value, commits,"
                + " restores the field and the service, and leaves no saved values behind");
            var dup = value with { KeyPath = Root + @"\Dup\Leaf" };
            Put(dup, "X=5;Z=7;Y=0;");
            Apply("dx", new TweakSelection("dupx", "on"));
            Apply("dz", new TweakSelection("dupz", "on"));
            Apply("dy", new TweakSelection("dupy", "on"));
            hive.DeleteSubKeyTree(dup.KeyPath);
            Apply("dx");
            hive.DeleteSubKeyTree(dup.KeyPath);
            Apply("dz");
            using var written = JsonDocument.Parse(State());
            var recreated = written.RootElement.GetProperty("createdKeys").EnumerateArray()
                .Count(key => key.GetProperty("nativeKey").GetString()!.EndsWith(@"\Dup\Leaf", StringComparison.OrdinalIgnoreCase));
            check(recreated == 1 && Read(dup) == "Z=7;",
                "Two Undos that each re-create a key another program deleted record that key once"
                + " (" + recreated + " entries), so the receipt can't grow with every repeat");
            Apply("dy");
            Apply("z", new TweakSelection("vrr", "on"));
            var huge = Text()!.Replace(new string('x', 100000), new string('x', 8000000));
            Put(value, huge);
            var (receipt, saved) = (State(), Stored());
            var refusal = "";
            try { Apply("z"); }
            catch (RegistryApiException error) { refusal = error.Message; }
            var unchanged = Text() == huge && State().SequenceEqual(receipt) && Stored().SequenceEqual(saved);
            var windows = refusal.Contains(" failed with registry status ", StringComparison.Ordinal);
            check(windows && unchanged && store.ReadState()!.Profiles.Single().Id == "z",
                "An Undo of a value another program grew to 16 MB, past what Windows' registry transaction can hold,"
                + " fails with Windows' own error and changes nothing: the value, the receipt and its saved values"
                + " stay as they were: " + refusal);
        }
        finally
        {
            if (child is { HasExited: false }) child.Kill(entireProcessTree: true);
            Remove(hive, parentExisted, check);
        }
    }
    public static void Unreadable(string files, Action<bool, string> check)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(Root))
            if (existing is not null) throw new InvalidDataException("The native fixture already exists.");
        var parentExisted = false;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var (catalog, value, recovery) = UndoFixture();
        var store = new RegistryTweakStore(recovery, new HeldControl(ControlValues.From(2)));
        var engine = new TweakEngine(catalog, store);
        void Apply(string id, params TweakSelection[] picks)
        {
            var plan = engine.Preview(id, picks);
            var path = Path.Combine(files, plan.OperationId + ".json");
            OperationFiles.Write(path, plan);
            engine.Apply(path, OperationFiles.HashFile(path));
        }
        (RegistryValueKind Kind, byte[] Bytes)? Raw(string name)
        {
            using var key = hive.OpenSubKey(recovery.KeyPath)!;
            return key.GetValue(name) is byte[] bytes ? (key.GetValueKind(name), bytes) : null;
        }
        void Put(string name, byte[]? bytes, RegistryValueKind kind)
        {
            using var key = hive.OpenSubKey(recovery.KeyPath, true)!;
            if (bytes is null) key.DeleteValue(name, false);
            else key.SetValue(name, bytes, kind);
        }
        try
        {
            using (var key = hive.CreateSubKey(value.KeyPath))
                key.SetValue("Global", "SwapEffectUpgradeEnable=0;VRROptimizeEnable=0;", RegistryValueKind.String);
            Apply("a", new TweakSelection("swap", "on"));
            var record = "{\"revision\":\"r\",\"after\":null,\"profiles\":[],\"held\":[]}"u8.ToArray();
            var damage = new[]
            {
                ("of the wrong registry type", RegistryValueKind.None, record),
                ("that can't be decoded", RegistryValueKind.Binary, "{"u8.ToArray()),
            };
            foreach (var name in new[] { TweakReceipts.Audio, TweakReceipts.PendingAudio })
                foreach (var (what, kind, bytes) in damage)
                {
                    Put(name, bytes, kind);
                    var receipt = Raw("State")!.Value.Bytes;
                    var refusal = "";
                    try { Apply("b", new TweakSelection("vrr", "on")); }
                    catch (InvalidDataException error) { refusal = error.Message; }
                    catch (JsonException error) { refusal = error.Message; }
                    var kept = Raw(name) is { } left && left.Kind == kind && left.Bytes.SequenceEqual(bytes);
                    check(refusal.Length > 0 && kept && Raw("State")!.Value.Bytes.SequenceEqual(receipt),
                        "A saved " + name + " value " + what + " stops the next save of another setting"
                        + " and stays as it was for repair: " + refusal);
                    Put(name, null, kind);
                }
            check(store.ReadState()!.Profiles.Single().Id == "a",
                "Once the damaged value is removed the saved profile reads again");
            Apply("a");
        }
        finally { Remove(hive, parentExisted, check); }
    }
    internal static void Remove(RegistryKey hive, bool parentExisted, Action<bool, string> check)
    {
        using (var key = hive.OpenSubKey(Root))
        {
            if (key is not null && key.Name != @"HKEY_CURRENT_USER\" + Root) throw new InvalidDataException("Unexpected registry fixture identity.");
        }
        hive.DeleteSubKeyTree(Root, false);
        if (!parentExisted)
        {
            using var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests");
            if (parent is { SubKeyCount: 0, ValueCount: 0 }) { parent.Dispose(); hive.DeleteSubKey(@"Software\RooIndustriesTweakTests", false); }
        }
        using var remaining = hive.OpenSubKey(Root);
        check(remaining is null, "Native registry fixture and recovery receipt are removed");
    }
}
