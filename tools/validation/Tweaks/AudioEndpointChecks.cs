using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class AudioEndpointChecks
{
    private const string Off = "choice-6b253977ea5987f3";
    private const string Default = "choice-c4697634bc8964cb";
    public static void Run(string files, TweakCatalog catalog, Action<bool, string> check)
    {
        var rows = new[] { "windows.aaa540980436f504", "windows.09f86440438b2b8e" };
        var addresses = rows.Select(id => catalog.Settings.Single(row => row.Id == id).Options[0].Controls![0].Address).ToArray();
        var native = new WindowsControlStore();
        var originals = addresses.Select(native.Read).ToArray();
        using var users = RegistryKey.OpenBaseKey(RegistryHive.Users, RegistryView.Registry64);
        using var user = users.OpenSubKey(OperationOwner.Current().UserSid, true)!;
        using (var existing = user.OpenSubKey(RegistryTweakChecks.Root)) if (existing is not null) throw new InvalidDataException("A fixture recovery record already exists.");
        bool parentExisted;
        using (var parent = user.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var store = new RegistryTweakStore(new RegistryAddress("CurrentUser", "Registry64", RegistryTweakChecks.Root + @"\Recovery", "value", "State"));
        var engine = new TweakEngine(catalog, store);
        void Apply(string? option)
        {
            var plan = engine.Preview("audio-fixture", option is null ? [] : rows.Select(id => new TweakSelection(id, option)).ToArray());
            var path = Path.Combine(files, plan.OperationId + ".json"); OperationFiles.Write(path, plan); engine.Apply(path, OperationFiles.HashFile(path));
        }
        uint?[] Values(int row) => native.Read(addresses[row]).Value.EnumerateObject().Select(endpoint => endpoint.Value.ValueKind == JsonValueKind.Null ? (uint?)null : endpoint.Value.GetUInt32()).ToArray();
        bool All(uint? value) => Enumerable.Range(0, rows.Length).All(row => Values(row).All(item => item == value));
        try
        {
            check(originals.All(read => read.Value.EnumerateObject().Any()), "Both audio enhancement rows read every active endpoint through the property store");
            Apply(Off);
            check(All(1), "Disabled writes system effects off on every render and capture endpoint and reads it back");
            Apply(null);
            check(Enumerable.Range(0, rows.Length).All(row => native.Read(addresses[row]).Same(originals[row])), "Undo restores the exact captured values, including endpoints that had no value");
            var outside = native.Read(addresses[0]);
            var first = outside.Value.EnumerateObject().First().Name;
            native.Write(outside, ControlValues.From(outside.Value.EnumerateObject().ToDictionary(endpoint => endpoint.Name, endpoint => endpoint.Name == first ? 0u : (uint?)null)));
            var seeded = Values(0);
            Apply(Default);
            check(All(null), "Enabled clears every endpoint value, including one set before the apply");
            Apply(null);
            check(Values(0).SequenceEqual(seeded), "Undo after Enabled restores the value captured on each endpoint");
            Apply(Off);
            Apply(null);
            check(Values(0).SequenceEqual(seeded), "Undo after Disabled restores the value captured on each endpoint");
            check(store.ReadState()!.Profiles.Length == 0 && store.Recovery().Pending is null, "Audio profile restore closes ownership and its operation journal");
        }
        finally
        {
            for (var row = 0; row < rows.Length; row++)
            {
                var current = native.Read(addresses[row]);
                if (!current.Same(originals[row])) native.Write(current, originals[row].Value);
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
}
