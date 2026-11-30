using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class RelevantOwnerChecks
{
    const string Refusal = "This leftover is protected, shared or has incomplete ownership evidence: ";
    const string Changed = "Installed app ownership changed after review. Scan leftovers again.";
    const string Offline = @"\\192.0.2.139\RelevantOwnerFixture";
    const string Applies = "applies", OwnedAtReview = "owned at review", OwnedAtApply = "owned at apply";
    const string ChangedAtReview = "changed at review", ChangedAtApply = "changed at apply";

    sealed record Fixture(string Root, string Vendor, string Folder, string Shared, string? Short, string Key, string Launchers, CleanupApplication App);

    sealed record Row(string Id, string Text, string Outcome, string Pick, Func<Fixture, CleanupApplication[]> Peers)
    {
        public Func<Fixture, CleanupApplication[]>? After { get; init; }
        public Action<Fixture>? Arrange { get; init; }
        public Action<Fixture>? Change { get; init; }
        public bool DuringReview { get; init; }
        public bool OldReview { get; init; }
        public bool OtherReview { get; init; }
    }

    static CleanupApplication Peer(string id, string name, string? location, string? family = null) => new()
    {
        AppId = "fixture:peer-" + id, DisplayName = name, Publisher = "Fixture vendor", InstallLocation = location, PackageFamilyName = family,
    };

    public static void Run(Action<bool, string> check)
    {
        GoldenInventoryHash(check);
        var root = TestFixtures.InheritingRoot("relevant-owner");
        var registryRoot = "Software\\RooIndustriesRelevantOwnerTests\\" + Guid.NewGuid().ToString("N");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        var previews = new List<ApplicationCleanupPreview>();
        var links = new List<string>();
        var drives = new List<(string Name, string Target)>();
        var letters = new Dictionary<string, string>();
        OwnedRegistryKey? owned = null;
        void MapDrive(Fixture f, string target)
        {
            var name = AliasOwnershipChecks.Map(target);
            drives.Add((name, target));
            letters[f.Root] = name;
        }
        string Link(string path, string target)
        {
            links.Add(path);
            AliasOwnershipChecks.Junction(path, target);
            return path;
        }
        CleanupApplication Notes(Fixture f, string version, string fingerprint = "contoso-notes") => Peer("contoso.notes_" + version, "Contoso.Notes",
            Path.Combine(f.Root, "WindowsApps", "Contoso.Notes_" + version + "_x64__fixture"), "Contoso.Notes_fixture") with
            { Registration = "appx:Contoso.Notes_fixture", Fingerprint = fingerprint };
        CleanupApplication Unrelated(Fixture f) => Peer("unrelated", "Contoso Notes", Path.Combine(f.Root, "Contoso Notes")) with
            { Registration = "registry:contoso-notes", Fingerprint = "contoso-notes" };
        CleanupApplication Fabrikam(Fixture f, string fingerprint) => Peer("fabrikam", "Fabrikam Calendar", Path.Combine(f.Root, "Fabrikam Calendar")) with
            { Registration = "registry:fabrikam-calendar", Fingerprint = fingerprint };
        CleanupApplication[] Queue(CleanupApplication[] installed, CleanupApplication[] saved) => CleanupApplication.Peers(installed, saved);
        var rows = new Row[]
        {
            new("G1", "An unrelated Store app updated to a new version and WindowsApps folder with an unchanged fingerprint", Applies, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")] },
            new("G2", "An app removed between review and apply while its saved queue entry stays", Applies, "all",
                f => Queue([Fabrikam(f, "fabrikam-updated")], [Fabrikam(f, "fabrikam-queued")])) { After = f => Queue([], [Fabrikam(f, "fabrikam-queued")]) },
            new("G9", "An app reinstalled between review and apply exactly as its saved queue entry", ChangedAtApply, "all",
                f => Queue([], [Fabrikam(f, "fabrikam-queued")])) { After = f => Queue([Fabrikam(f, "fabrikam-queued")], [Fabrikam(f, "fabrikam-queued")]) },
            new("G10", "A Store update under a fingerprint file that belongs to another review", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], OtherReview = true },
            new("G3", "A new app registered between review and apply", ChangedAtApply, "all", _ => []) { After = f => [Unrelated(f)] },
            new("G4", "An installed app whose fingerprint changed between review and apply", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.0.0", "contoso-notes-moved")] },
            new("G5", "A new app registered while the review runs", ChangedAtReview, "all", _ => []) { After = f => [Unrelated(f)], DuringReview = true },
            new("G6", "A review saved before fingerprints, with no inventory change", Applies, "all", f => [Unrelated(f)]) { OldReview = true },
            new("G11", "A review and journal written by this version", Applies, "all", f => [Unrelated(f)]),
            new("G7", "A review saved before fingerprints, with a Store update", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], OldReview = true },
            new("G8", "An unrelated app whose uninstaller and icon are on a network share", Applies, "all",
                f => [Peer("g8", "Contoso Network", null) with { CommandPaths = [Offline + "\\uninstall.exe"], DisplayIcon = Offline + "\\notes.ico,0" }]),
            new("G12", "An unrelated app whose uninstaller and icon are on a mapped network drive", Applies, "all",
                f => [Peer("g12", "Contoso Mapped", null) with { CommandPaths = [letters[f.Root] + @"\uninstall.exe"], DisplayIcon = letters[f.Root] + @"\notes.ico,0" }])
                { Arrange = f => MapDrive(f, @"\Device\Mup\192.0.2.139\RelevantOwnerFixture") },
            new("G13", "An unrelated app whose uninstaller is on a subst drive that leads elsewhere", Applies, "all",
                f => [Peer("g13", "Contoso Elsewhere", null) with { CommandPaths = [letters[f.Root] + @"\tool.exe"] }])
                { Arrange = f => MapDrive(f, @"\??\" + Directory.CreateDirectory(Path.Combine(f.Root, "Elsewhere")).FullName) },
            new("F14", "An app whose uninstaller is on a subst drive that leads into the reviewed folder", OwnedAtReview, "folder",
                f => [Peer("f14", "Fabrikam Calendar", null) with { CommandPaths = [letters[f.Root] + @"\" + Path.GetFileName(f.Folder) + @"\calendar-uninstall.exe"] }])
                { Arrange = f => MapDrive(f, @"\??\" + f.Vendor) },
            new("F1", "An app installed inside the reviewed folder", OwnedAtReview, "folder", f => [Peer("f1", "Contoso Plugin", Path.Combine(f.Folder, "Plugins", "Contoso Plugin"))]),
            new("F2", "An app installed at the reviewed folder", OwnedAtReview, "folder", f => [Peer("f2", "Contoso Suite", f.Folder)]),
            new("F3", "An app installed at a folder that contains the reviewed folder", OwnedAtReview, "folder", f => [Peer("f3", "Contoso Suite", f.Vendor)]),
            new("F4", "An app whose name matches the removed app apart from its version", OwnedAtReview, "folder", f => [Peer("f4", f.App.DisplayName + " 2.1", null)]),
            new("F5", "An app from the removed app's package family", OwnedAtReview, "folder", f => [Peer("f5", "Contoso Companion", Path.Combine(f.Root, "Companion"), f.App.PackageFamilyName)]),
            new("F6", "An app installed through a junction that leads into the reviewed folder", OwnedAtReview, "folder", f => [Peer("f6", "Contoso Linker", Path.Combine(f.Root, "Linked Tool"))])
                { Arrange = f => Link(Path.Combine(f.Root, "Linked Tool"), f.Folder) },
            new("F7", "An app installed at the reviewed folder's 8.3 short name", OwnedAtReview, "folder", f => [Peer("f7", "Contoso Short", f.Short)]),
            new("F8", "An app installed on a network path", OwnedAtReview, "folder", f => [Peer("f8", "Contoso Network", Offline + "\\Tool")]),
            new("F9", "An installed app's junction retargeted into the reviewed folder", OwnedAtApply, "folder", f => [Peer("f9", "Contoso Retarget", Path.Combine(f.Root, "Retarget Peer"))])
            {
                Arrange = f => Link(Path.Combine(f.Root, "Retarget Peer"), Directory.CreateDirectory(Path.Combine(f.Root, "Elsewhere")).FullName),
                Change = f =>
                {
                    Directory.Delete(Path.Combine(f.Root, "Retarget Peer"));
                    AliasOwnershipChecks.Junction(Path.Combine(f.Root, "Retarget Peer"), f.Folder);
                },
            },
            new("F10", "An installed app's missing folder whose parent becomes a network link", OwnedAtApply, "folder", f => [Peer("f10", "Contoso Missing", Path.Combine(f.Root, "Peer Parent", "Missing Peer"))])
            {
                Arrange = f => Directory.CreateDirectory(Path.Combine(f.Root, "Peer Parent")),
                Change = f =>
                {
                    var parent = Path.Combine(f.Root, "Peer Parent");
                    Directory.Delete(parent);
                    links.Add(parent);
                    Directory.CreateSymbolicLink(parent, Offline);
                },
            },
            new("F11", "An app registered with its uninstaller inside the reviewed folder and no install location", OwnedAtReview, "folder",
                f => [Peer("f11", "Fabrikam Calendar", null) with { CommandPaths = [Path.Combine(f.Folder, "calendar-uninstall.exe")] }]),
            new("F13", "A Store app whose external location is the reviewed folder", OwnedAtReview, "folder",
                f => [Notes(f, "1.0.0.0") with { ExternalLocation = f.Folder }]),
            new("F12", "An app whose icon is inside the reviewed folder", OwnedAtReview, "folder",
                f => [Peer("f12", "Fabrikam Calendar", null) with { DisplayIcon = "\"" + Path.Combine(f.Folder, "calendar-uninstall.exe") + "\",0" }]),
            new("R1", "An app whose name matches the reviewed key apart from its version", OwnedAtReview, "key", f => [Peer("r1", f.App.DisplayName + " 2.1", null)]),
            new("R2", "An app named like a subkey of the reviewed key", OwnedAtReview, "key", f => [Peer("r2", "Fabrikam Helper", Path.Combine(f.Root, "Fabrikam Helper"))]),
            new("R3", "An app installed at a folder a value under the reviewed key names", OwnedAtReview, "key", f => [Peer("r3", "Contoso Shared Tool", f.Shared)]),
            new("R4", "An app installed at a folder the reviewed value names", OwnedAtReview, "value", f => [Peer("r4", "Contoso Shared Tool", f.Shared)]),
            new("R5", "An app installed on a network path, for the reviewed key", OwnedAtReview, "key", f => [Peer("r5", "Contoso Network", Offline + "\\Tool")]),
            new("R6", "An app whose uninstall key name matches the reviewed key", OwnedAtReview, "key",
                f => [Peer("r6", "Fabrikam Calendar", null) with { UninstallKeyName = f.App.DisplayName.Replace(" ", "") }]),
            new("R7", "An app whose SettingsIdentifier names a key inside the reviewed key", OwnedAtReview, "key",
                f => [Peer("r7", "Fabrikam Calendar", null) with { SettingsIdentifier = "HKEY_CURRENT_USER\\" + f.Key + "\\Fabrikam Helper" }]),
            new("R8", "An app whose SettingsIdentifier names the reviewed value's key", OwnedAtReview, "value",
                f => [Peer("r8", "Fabrikam Calendar", null) with { SettingsIdentifier = "Software\\Fabrikam Calendar; " + f.Launchers }]),
            new("R9", "An MSI app whose SettingsIdentifier names a key inside the reviewed key in the documented company-relative form", OwnedAtReview, "key",
                f => [Peer("r9", "Fabrikam Calendar", null) with
                    { SettingsIdentifier = "Fabrikam\\Calendar\\1.0;" + f.Key["Software\\".Length..] + "\\Fabrikam Helper;Fabrikam\\Mail\\1.0" }]),
            new("R10", "An Inno Setup app whose uninstall key is the reviewed key's name plus _is1", OwnedAtReview, "key",
                f => [Peer("r10", "Fabrikam Calendar", null) with { UninstallKeyName = f.App.DisplayName.Replace(" ", "") + "_is1" }]),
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
            foreach (var drive in drives) AliasOwnershipChecks.Unmap(drive.Name, drive.Target);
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
            File.WriteAllText(Path.Combine(folder, "calendar-uninstall.exe"), "fixture");
            var shared = Path.Combine(dir, "Shared Tool");
            var scope = registryRoot + "\\" + row.Id;
            var keyPath = scope + "\\" + name;
            var launchers = scope + "\\Launchers";
            using (var key = hive.CreateSubKey(keyPath)) key.SetValue("Plugin", "\"" + Path.Combine(shared, "plugin.dll") + "\"");
            using (var key = hive.CreateSubKey(keyPath + "\\Fabrikam Helper")) key.SetValue("Setting", 1);
            using (var key = hive.CreateSubKey(launchers)) key.SetValue(name, "\"" + Path.Combine(folder, "app.exe") + "\" --plugins \"" + shared + "\"");
            var brief = row.Id == "F7" ? PathSpellingChecks.Alias(folder, "ROOOWN~1") : null;
            if (row.Id == "F7" && brief is null)
            {
                Console.WriteLine("SKIP F7: the reviewed folder has no 8.3 short name on this volume");
                return;
            }
            var app = new CleanupApplication
            {
                AppId = "fixture:owner-" + row.Id, DisplayName = name, Publisher = "Fixture", InstallLocation = folder,
                PackageFamilyName = "RooIndustries.Owner" + row.Id + "_fixture",
            };
            var fixture = new Fixture(dir, vendor, folder, shared, brief, keyPath, launchers, app);
            var authority = new CleanupAuthority
            {
                AppId = app.AppId, ProviderIdentityHash = new string('C', 64), Owner = OperationOwner.Current(),
                ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
            };
            row.Arrange?.Invoke(fixture);
            var after = row.After ?? row.Peers;
            var context = new CleanupContext(Path.Combine(dir, "queue.json"), authority, app, row.Peers(fixture), true);
            var calls = 0;
            var engine = new ApplicationCleanup(() =>
            {
                if (++calls == 2 && row.DuringReview) context = context with { Peers = after(fixture) };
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
                var expected = row.Outcome == OwnedAtReview ? Refusal + selection[0].Target : row.Outcome == ChangedAtReview ? Changed : null;
                check(error.Message == expected && !File.Exists(reviewPath) && State() == before,
                    row.Id + ": " + row.Text + " is " + row.Outcome + ", so the review is refused and nothing changes: " + error.Message);
                return;
            }
            previews.Add(plan);
            if (row.Outcome is OwnedAtReview or ChangedAtReview)
            {
                check(false, row.Id + ": " + row.Text + " is " + row.Outcome + ", so the review is refused and nothing changes: the review went through");
                return;
            }
            var fingerprints = ApplicationCleanupRegistrations.PathFor(reviewPath);
            if (row.OldReview) File.Delete(fingerprints);
            if (row.OtherReview)
                OperationFiles.Write(fingerprints, OperationFiles.Read<ApplicationCleanupRegistrations>(fingerprints) with { ReviewHash = new string('0', 64) });
            if (!row.DuringReview) context = context with { Peers = after(fixture) };
            row.Change?.Invoke(fixture);
            var result = engine.Apply(reviewPath, OperationFiles.HashFile(reviewPath), journalPath);
            Measure(new { result.Status, result.Errors });
            if (row.Id == "G11")
            {
                const string Preview = "schemaVersion,owner,operationId,source,appId,displayName,providerIdentityHash,inventoryHash,selection,registry,files";
                const string Journal = "schemaVersion,previewPath,reviewHash,preview,status,restoreStarted,registryStatus,fileStatus,errors,updatedAtUtc";
                string Members(string path, string? inner = null)
                {
                    var saved = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(path))!.AsObject();
                    return string.Join(",", (inner is null ? saved : saved[inner]!.AsObject()).Select(pair => pair.Key));
                }
                var shapes = new[] { Members(reviewPath), Members(journalPath), Members(journalPath, "preview") };
                check(shapes.SequenceEqual([Preview, Journal, Preview]) && File.Exists(fingerprints),
                    "G11: the review and journal keep exactly the members an earlier version reads, and the fingerprints sit in their own file: " + string.Join(" | ", shapes));
            }
            if (row.Outcome == Applies)
            {
                var removed = !Directory.Exists(folder) && Values(keyPath) == "missing" && Values(launchers) == "";
                var restored = engine.Restore(journalPath);
                check(result.Status == "applied" && removed && restored.Status == "restored" && State() == before,
                    row.Id + ": " + row.Text + " owns nothing reviewed, so the cleanup completes and Undo puts everything back: " + string.Join("; ", result.Errors));
                return;
            }
            var untouched = !File.Exists(plan.Registry?.JournalPath) && !File.Exists(plan.Files?.JournalPath) && State() == before;
            var refusal = row.Outcome == OwnedAtApply ? Refusal + selection[0].Target : Changed;
            check(result.Status == "needsReconciliation" && result.Errors.SequenceEqual([refusal]) && untouched,
                row.Id + ": " + row.Text + " is " + row.Outcome + ", so the cleanup stops before any backup or deletion: " + string.Join("; ", result.Errors));
        }
    }
    static void GoldenInventoryHash(Action<bool, string> check)
    {
        CleanupApplication notes = new() { AppId = "registry:contoso-notes", DisplayName = "Contoso Notes", Publisher = "Contoso", InstallLocation = @"C:\Fixture\Contoso Notes", PackageFamilyName = null };
        CleanupApplication paint = new() { AppId = "appx:contoso-paint", DisplayName = "Contoso.Paint", Publisher = "CN=Contoso", InstallLocation = null, PackageFamilyName = "Contoso.Paint_fixture" };
        var described = notes with
        {
            CommandPaths = [@"C:\Fixture\Contoso Notes\uninstall.exe"], DisplayIcon = @"C:\Fixture\Contoso Notes\notes.ico", UninstallKeyName = "ContosoNotes",
            SettingsIdentifier = @"Contoso\Notes", Registration = "registry:contoso-notes", Fingerprint = "contoso-notes",
        };
        var authority = new CleanupAuthority
        {
            AppId = notes.AppId, ProviderIdentityHash = new string('C', 64), Owner = new("FIXTURE", "S-1-5-21-0"),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var hash = new CleanupContext(@"C:\Fixture\queue.json", authority, notes, [paint, described, notes], true).InventoryHash;
        check(hash == "529B7C1995D75E9A9B8E95D0A371B9E83FC5AD8AC0D82167F833BB38B6532C02",
            "A review saved before fingerprints is compared with the same inventory hash the earlier build wrote: " + hash);
    }
}
