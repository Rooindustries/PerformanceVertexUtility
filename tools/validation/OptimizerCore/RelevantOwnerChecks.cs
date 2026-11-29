using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class RelevantOwnerChecks
{
    const string Refusal = "This leftover is protected, shared or has incomplete ownership evidence: ";
    const string Offline = @"\\192.0.2.139\RelevantOwnerFixture";

    sealed record Fixture(string Root, string Vendor, string Folder, string Shared, string? Short, CleanupApplication App);

    sealed record Row(string Id, string Text, bool Applies, string Pick, Func<Fixture, CleanupApplication[]> After)
    {
        public Func<Fixture, CleanupApplication[]> Before { get; init; } = _ => [];
        public Action<Fixture>? Change { get; init; }
        public bool DuringReview { get; init; }
    }

    static CleanupApplication Peer(string id, string name, string? location, string? family = null) => new()
    {
        AppId = "fixture:peer-" + id, DisplayName = name, Publisher = "Fixture vendor", InstallLocation = location, PackageFamilyName = family,
    };

    public static void Run(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("relevant-owner");
        var registryRoot = "Software\\RooIndustriesRelevantOwnerTests\\" + Guid.NewGuid().ToString("N");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        var previews = new List<ApplicationCleanupPreview>();
        var links = new List<string>();
        OwnedRegistryKey? owned = null;
        string Link(string path, string target)
        {
            links.Add(path);
            AliasOwnershipChecks.Junction(path, target);
            return path;
        }
        void Retarget(string path, string target) { Directory.Delete(path); AliasOwnershipChecks.Junction(path, target); }
        var notes = (Fixture f) => Path.Combine(f.Root, "Contoso Notes");
        string Store(Fixture f, string version) => Path.Combine(f.Root, "WindowsApps", "Contoso.Notes_" + version + "_x64__fixture");
        CleanupApplication Notes(Fixture f, string version) => Peer("contoso.notes_" + version, "Contoso.Notes", Store(f, version), "Contoso.Notes_fixture");
        var rows = new Row[]
        {
            new("U1", "An unrelated app installed between review and apply", true, "all", f => [Peer("u1", "Contoso Notes", notes(f))]),
            new("U2", "An unrelated Store app updated to a new app ID and versioned folder between review and apply", true, "all", f => [Notes(f, "1.0.1.0")])
                { Before = f => [Notes(f, "1.0.0.0")] },
            new("U3", "An unrelated app removed between review and apply", true, "all", _ => []) { Before = f => [Peer("u3", "Contoso Notes", notes(f))] },
            new("U4", "An unrelated app renamed between review and apply", true, "all", f => [Peer("u4", "Contoso Notes Pro", notes(f))])
                { Before = f => [Peer("u4", "Contoso Notes", notes(f))] },
            new("U5", "An unrelated app installed while the review runs", true, "all", f => [Peer("u5", "Contoso Notes", notes(f))]) { DuringReview = true },
            new("RV", "An app installed inside the folder while the review runs", false, "folder", f => [Peer("rv", "Contoso Plugin", Path.Combine(f.Folder, "Plugins"))])
                { DuringReview = true },
            new("F1", "An app installed inside the reviewed folder", false, "folder", f => [Peer("f1", "Contoso Plugin", Path.Combine(f.Folder, "Plugins", "Contoso Plugin"))]),
            new("F2", "An app installed at the reviewed folder", false, "folder", f => [Peer("f2", "Contoso Suite", f.Folder)]),
            new("F3", "An app installed at a folder that contains the reviewed folder", false, "folder", f => [Peer("f3", "Contoso Suite", f.Vendor)]),
            new("F4", "An app whose name matches the removed app apart from its version", false, "folder", f => [Peer("f4", f.App.DisplayName + " 2.1", null)]),
            new("F5", "An app from the removed app's package family", false, "folder", f => [Peer("f5", "Contoso Companion", Path.Combine(f.Root, "Companion"), f.App.PackageFamilyName)]),
            new("F6", "An app installed through a junction that leads into the reviewed folder", false, "folder", f => [Peer("f6", "Contoso Linker", Path.Combine(f.Root, "Linked Tool"))])
                { Change = f => Link(Path.Combine(f.Root, "Linked Tool"), f.Folder) },
            new("F7", "An app installed at the reviewed folder's 8.3 short name", false, "folder", f => [Peer("f7", "Contoso Short", f.Short)]),
            new("F8", "An app installed on a network path", false, "folder", f => [Peer("f8", "Contoso Network", Offline + "\\Tool")]),
            new("F9", "An installed app's junction retargeted into the reviewed folder", false, "folder", f => [Peer("f9", "Contoso Retarget", Path.Combine(f.Root, "Retarget Peer"))])
            {
                Before = f => [Peer("f9", "Contoso Retarget", Link(Path.Combine(f.Root, "Retarget Peer"), Directory.CreateDirectory(Path.Combine(f.Root, "Elsewhere")).FullName))],
                Change = f => Retarget(Path.Combine(f.Root, "Retarget Peer"), f.Folder),
            },
            new("F10", "An installed app's missing folder whose parent becomes a network link", false, "folder", f => [Peer("f10", "Contoso Missing", Path.Combine(f.Root, "Peer Parent", "Missing Peer"))])
            {
                Before = f => [Peer("f10", "Contoso Missing", Path.Combine(Directory.CreateDirectory(Path.Combine(f.Root, "Peer Parent")).FullName, "Missing Peer"))],
                Change = f =>
                {
                    var parent = Path.Combine(f.Root, "Peer Parent");
                    Directory.Delete(parent);
                    links.Add(parent);
                    Directory.CreateSymbolicLink(parent, Offline);
                },
            },
            new("R1", "An app whose name matches the reviewed key apart from its version", false, "key", f => [Peer("r1", f.App.DisplayName + " 2.1", null)]),
            new("R2", "An app named like a subkey of the reviewed key", false, "key", f => [Peer("r2", "Fabrikam Helper", Path.Combine(f.Root, "Fabrikam Helper"))]),
            new("R3", "An app installed at a folder a value under the reviewed key names", false, "key", f => [Peer("r3", "Contoso Shared Tool", f.Shared)]),
            new("R4", "An app installed at a folder the reviewed value names", false, "value", f => [Peer("r4", "Contoso Shared Tool", f.Shared)]),
            new("R5", "An app installed on a network path, for the reviewed key", false, "key", f => [Peer("r5", "Contoso Network", Offline + "\\Tool")]),
        };
        try
        {
            owned = OwnedRegistryKey.Create(hive, registryRoot);
            foreach (var row in rows) Case(row);
        }
        finally
        {
            foreach (var preview in previews)
                if (preview.Registry is { } part) hive.DeleteSubKeyTree(OperationFiles.Read<RegistryCleanupPreview>(part.PreviewPath).Receipt.KeyPath, false);
            foreach (var link in links.AsEnumerable().Reverse())
                try { Directory.Delete(link); } catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { }
            owned?.Dispose();
            Directory.Delete(root, true);
        }
        using (var left = hive.OpenSubKey(registryRoot))
            check(!Directory.Exists(root) && left is null, "Relevant-owner checks remove their folders, links, keys and receipts");

        void Case(Row row)
        {
            var dir = Directory.CreateDirectory(Path.Combine(root, row.Id)).FullName;
            var vendor = Directory.CreateDirectory(Path.Combine(dir, "Vendor")).FullName;
            var name = "Roo Industries Owner " + row.Id;
            var folder = Directory.CreateDirectory(Path.Combine(vendor, name)).FullName;
            var settings = Path.Combine(folder, "settings.txt");
            File.WriteAllText(settings, "fixture");
            var shared = Path.Combine(dir, "Shared Tool");
            var scope = registryRoot + "\\" + row.Id;
            var keyPath = scope + "\\" + name;
            var launchers = scope + "\\Launchers";
            using (var key = hive.CreateSubKey(keyPath)) key.SetValue("Plugin", "\"" + Path.Combine(shared, "plugin.dll") + "\"");
            using (var key = hive.CreateSubKey(keyPath + "\\Fabrikam Helper")) key.SetValue("Setting", "fixture");
            using (var key = hive.CreateSubKey(launchers)) key.SetValue(name, "\"" + Path.Combine(folder, "app.exe") + "\" --plugins \"" + shared + "\"");
            string? brief = null;
            if (row.Id == "F7" && (brief = PathSpellingChecks.Alias(folder, "ROOOWN~1")) is null)
            {
                Console.WriteLine("SKIP F7: the reviewed folder has no 8.3 short name on this volume");
                return;
            }
            var app = new CleanupApplication
            {
                AppId = "fixture:owner-" + row.Id, DisplayName = name, Publisher = "Fixture", InstallLocation = folder,
                PackageFamilyName = "RooIndustries.Owner" + row.Id + "_fixture",
            };
            var fixture = new Fixture(dir, vendor, folder, shared, brief, app);
            var authority = new CleanupAuthority
            {
                AppId = app.AppId, ProviderIdentityHash = new string('C', 64), Owner = OperationOwner.Current(),
                ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
            };
            var context = new CleanupContext(Path.Combine(dir, "queue.json"), authority, app, row.Before(fixture), true);
            var calls = 0;
            var engine = new ApplicationCleanup(() =>
            {
                if (++calls == 2 && row.DuringReview) context = context with { Peers = row.After(fixture) };
                return context;
            }, [], [new("CurrentUser", "Registry64", scope, "key", null)]);
            string Values(string path)
            {
                using var key = hive.OpenSubKey(path);
                return key is null ? "missing" : string.Join("|", key.GetValueNames().Order(StringComparer.Ordinal).Select(value => value + "=" + key.GetValue(value)));
            }
            string State() => (File.Exists(settings) ? File.ReadAllText(settings) : "missing") + ";" + Values(keyPath) + ";" + Values(keyPath + "\\Fabrikam Helper") + ";" + Values(launchers);
            var before = State();
            var found = engine.Scan(CancellationToken.None).Candidates;
            var items = new Dictionary<string, LeftoverCandidate>
            {
                ["folder"] = found.Single(item => item.Target == folder),
                ["key"] = found.Single(item => item.Kind == "registryKey"),
                ["value"] = found.Single(item => item.Kind == "registryValue"),
            };
            var selection = row.Pick == "all" ? items.Values.ToArray() : [items[row.Pick]];
            var reviewPath = Path.Combine(dir, "operation", "review.json");
            var journalPath = Path.Combine(dir, "operation", "journal.json");
            void Measure(object result) => Console.WriteLine("MEASURE relevantOwner " + JsonSerializer.Serialize(new { Row = row.Id, Result = result }));
            ApplicationCleanupPreview plan;
            calls = 0;
            try { plan = engine.Preview(reviewPath, selection.Select(item => item.ItemId).ToArray(), true, true); }
            catch (InvalidDataException error)
            {
                Measure(new { Review = error.Message });
                check(!row.Applies && row.DuringReview && error.Message == Refusal + selection[0].Target && !File.Exists(reviewPath) && State() == before,
                    row.Id + ": " + row.Text + " refuses the review and changes nothing: " + error.Message);
                return;
            }
            previews.Add(plan);
            if (!row.DuringReview) context = context with { Peers = row.After(fixture) };
            row.Change?.Invoke(fixture);
            var result = engine.Apply(reviewPath, OperationFiles.HashFile(reviewPath), journalPath);
            Measure(new { result.Status, result.Errors });
            if (row.Applies)
            {
                var removed = !Directory.Exists(folder) && Values(keyPath) == "missing" && Values(launchers) == "";
                var restored = engine.Restore(journalPath);
                check(result.Status == "applied" && removed && restored.Status == "restored" && State() == before,
                    row.Id + ": " + row.Text + " owns nothing reviewed, so the cleanup completes and Undo puts everything back: " + string.Join("; ", result.Errors));
                return;
            }
            var untouched = !File.Exists(plan.Registry?.JournalPath) && !File.Exists(plan.Files?.JournalPath) && State() == before;
            check(result.Status == "needsReconciliation" && result.Errors.SequenceEqual([Refusal + selection[0].Target]) && untouched,
                row.Id + ": " + row.Text + " refuses the reviewed " + row.Pick + " by name before any backup or deletion: " + string.Join("; ", result.Errors));
        }
    }
}
