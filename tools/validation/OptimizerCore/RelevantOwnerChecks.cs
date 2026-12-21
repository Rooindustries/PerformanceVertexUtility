using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;

static class RelevantOwnerChecks
{
    const string Refusal = "This leftover is protected, shared or has incomplete ownership evidence: ";
    const string Changed = "Installed app ownership changed after review. Scan leftovers again.";
    const string Incomplete = "Installed app ownership is incomplete. Refresh inventory before deleting leftovers.";
    const string Offline = @"\\192.0.2.139\RelevantOwnerFixture";
    const string Applies = "applies", OwnedAtReview = "owned at review", OwnedAtApply = "owned at apply";
    const string ChangedAtReview = "changed at review", ChangedAtApply = "changed at apply";
    const string IncompleteAtReview = "incomplete at review", IncompleteAtApply = "incomplete at apply", LinkedAtReview = "linked at review";
    const string Lookalike = "{\"schemaVersion\":2,\"reviewHash\":\"unrelated draft\",\"registrations\":{\"Club member\":\"waitlisted\"}}";
    static readonly (string, string) NotesKey = ("appx:Contoso.Notes_fixture", "contoso-notes"), UnrelatedKey = ("registry:contoso-notes", "contoso-notes");
    static (string, string) FabrikamKey(string fingerprint) => ("registry:fabrikam-calendar", fingerprint);

    sealed record Fixture(string Root, string Vendor, string Folder, string Shared, string? Short, CleanupApplication App);

    sealed record Row(string Id, string Text, string Outcome, string Pick, Func<Fixture, CleanupApplication[]> Peers)
    {
        public Func<Fixture, CleanupApplication[]>? After { get; init; }
        public (string, string)[] Keys { get; init; } = [];
        public (string, string)[]? AfterKeys { get; init; }
        public string? Unreadable { get; init; }
        public string? Sibling { get; init; }
        public bool SecondReview { get; init; }
        public bool OtherStem { get; init; }
        public string? Folder { get; init; }
        public string? Map { get; init; }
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

    public static void Run(Action<bool, string> check, string? aliasRoot = null)
    {
        GoldenInventoryHash(check);
        ReadOnlyFile(check, FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.Archive);
        ReadOnlyFile(check, FileAttributes.ReadOnly);
        ReadOnlyFile(check, FileAttributes.ReadOnly, folder: FileAttributes.Hidden);
        ReadOnlyFile(check, FileAttributes.ReadOnly, folder: FileAttributes.ReadOnly);
        ReadOnlyFile(check, FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.Archive, mapped: true);
        ReadOnlyFile(check, FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.Archive, integrity: true);
        ReadExecuteOnlyFiles(check);
        ModifyOnlyFolder(check);
        ManyApps(check, 51);
        ManyApps(check, 120);
        ManyApps(check, 3, lockFirst: true);
#if GOVERNOR_TEST_HOOKS
        ReadOnlyFile(check, FileAttributes.ReadOnly, interrupted: true);
        ManyApps(check, 3, failAt: "backup");
        ManyApps(check, 3, failAt: "delete");
        ManyApps(check, 1, failAt: "writable");
        ManyApps(check, 1, failAt: "removed");
        foreach (var change in new[] { "first-removed", "first-edited", "first-added", "first-held" })
            ManyApps(check, 1, failAt: change);
        ManyApps(check, 3, failAt: "child-intent");
        ManyApps(check, 1, failAt: "child-intent-undo");
        ManyApps(check, 1, failAt: "folder-backed-up");
        ManyApps(check, 1, failAt: "folder-swapped");
        ManyApps(check, 1, failAt: "folder-intent");
        ManyApps(check, 1, failAt: "folder-retry");
        ManyApps(check, 3, failAt: "changed");
        ManyApps(check, 3, failAt: "replaced");
        ManyApps(check, 3, failAt: "acl");
        ManyApps(check, 3, failAt: "swapped");
        ManyApps(check, 3, failAt: "missing");
        ManyApps(check, 3, failAt: "gained");
        ManyApps(check, 3, failAt: "tampered");
        ManyApps(check, 3, failAt: "recreated");
        ManyApps(check, 3, failAt: "final");
        ManyApps(check, 3, failAt: "held");
        ManyApps(check, 3, failAt: "pending");
        ManyApps(check, 3, failAt: "released");
        ManyApps(check, 3, failAt: "undo");
        ManyApps(check, 3, failAt: "busy");
        ManyApps(check, 3, failAt: "child");
        ManyApps(check, 1, failAt: "leaf");
        ManyApps(check, 3, failAt: "copy");
        ManyApps(check, 3, failAt: "read");
        ManyApps(check, 1, failAt: "before");
        ManyApps(check, 3, failAt: "final", excluded: true);
        ManyApps(check, 3, failAt: "held", excluded: true);
        ManyApps(check, 3, failAt: "pending", excluded: true);
        ManyApps(check, 3, failAt: "busy", excluded: true);
        ManyApps(check, 3, failAt: "acl", excluded: true);
#endif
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
        CleanupApplication Notes(Fixture f, string version) => Peer("contoso.notes_" + version, "Contoso.Notes",
            Path.Combine(f.Root, "WindowsApps", "Contoso.Notes_" + version + "_x64__fixture"), "Contoso.Notes_fixture");
        CleanupApplication Unrelated(Fixture f) => Peer("unrelated", "Contoso Notes", Path.Combine(f.Root, "Contoso Notes"));
        CleanupApplication Fabrikam(Fixture f) => Peer("fabrikam", "Fabrikam Calendar", Path.Combine(f.Root, "Fabrikam Calendar"));
        var rows = new Row[]
        {
            new("G1", "An unrelated Store app updated to a new version and WindowsApps folder with an unchanged fingerprint", Applies, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], Keys = [NotesKey] },
            new("G2", "An app whose uninstall key is deleted between review and apply while its saved queue entry stays", Applies, "all",
                f => [Fabrikam(f)]) { Keys = [FabrikamKey("fabrikam")], AfterKeys = [] },
            new("G9", "An app reinstalled between review and apply exactly as its saved queue entry", ChangedAtApply, "all",
                f => [Fabrikam(f)]) { AfterKeys = [FabrikamKey("fabrikam")] },
            new("G12", "An app whose uninstall key stays but loses its display name after review, so the app list leaves it out", ChangedAtApply, "all",
                f => [Fabrikam(f)]) { After = _ => [], Keys = [FabrikamKey("fabrikam")], AfterKeys = [FabrikamKey("fabrikam-hidden")] },
            new("G10", "A Store update under a fingerprint file that belongs to another review", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], Keys = [NotesKey], OtherReview = true },
            new("G3", "A new app registered between review and apply", ChangedAtApply, "all", _ => []) { After = f => [Unrelated(f)], AfterKeys = [UnrelatedKey] },
            new("G4", "An installed app whose fingerprint changed between review and apply", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { Keys = [NotesKey], AfterKeys = [(NotesKey.Item1, "contoso-notes-moved")] },
            new("G5", "A new app registered while the review runs", ChangedAtReview, "all", _ => []) { After = f => [Unrelated(f)], AfterKeys = [UnrelatedKey], DuringReview = true },
            new("G6", "A review saved before fingerprints, with no inventory change", Applies, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], OldReview = true },
            new("G11", "A review and journal written by this version", Applies, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey] },
            new("G7", "A review saved before fingerprints, with a Store update", ChangedAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], Keys = [NotesKey], OldReview = true },
            new("L1", "An unrelated Store app whose external location can't be read while the review is prepared", IncompleteAtReview, "all",
                f => [Notes(f, "1.0.0.0")]) { Keys = [NotesKey], Unreadable = "review" },
            new("L2", "An unrelated Store app whose external location can't be read when the cleanup applies", IncompleteAtApply, "all",
                f => [Notes(f, "1.0.0.0")]) { Keys = [NotesKey], Unreadable = "apply" },
            new("L3", "An unrelated Store app whose external location can't be read before Undo", Applies, "all",
                f => [Notes(f, "1.0.0.0")]) { Keys = [NotesKey], Unreadable = "undo" },
            new("S1", "An unrelated file beside the review that reads like a fingerprint file", Applies, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Sibling = Lookalike },
            new("S2", "A second review written to the same path", Applies, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], SecondReview = true },
            new("S3", "A second review with the same name in the same folder, then an unrelated Store update", Applies, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], Keys = [NotesKey], OtherStem = true },
            new("S4", "A review with no fingerprint file, beside an unrelated file named like the old one", Applies, "all",
                f => [Unrelated(f)]) { Keys = [UnrelatedKey], OldReview = true, Sibling = "independent registration notes" },
            new("P1", "A review while the fingerprint folder already holds more files than it keeps", Applies, "all",
                f => [Unrelated(f)]) { Keys = [UnrelatedKey], Folder = "aged" },
            new("P2", "A review whose fingerprint file a later review pruned for its age, after another app's uninstall key changed without changing its app-list entry", ChangedAtApply, "all",
                f => [Unrelated(f)]) { Keys = [UnrelatedKey], AfterKeys = [(UnrelatedKey.Item1, "contoso-notes-uninstaller")], Map = "evicted" },
            new("P3", "An unrelated file in the fingerprint folder whose name ends like a fingerprint file", Applies, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Folder = "unrelated" },
            new("P4", "A fingerprint folder that is a junction to another folder", LinkedAtReview, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Folder = "junction" },
            new("U1", "A fingerprint file another program holds open without sharing", ChangedAtApply, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Map = "locked" },
            new("U2", "A fingerprint file whose permissions refuse reading", ChangedAtApply, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Map = "denied" },
            new("T1", "A complete fingerprint file left under the writer's temporary name, then an unrelated Store update", Applies, "all",
                f => [Notes(f, "1.0.0.0")]) { After = f => [Notes(f, "1.0.1.0")], Keys = [NotesKey], Map = "complete-temp" },
            new("T2", "A fingerprint file cut short under the writer's temporary name", ChangedAtApply, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Map = "partial-temp" },
            new("T3", "A fingerprint file in a later format with an extra member", ChangedAtApply, "all", f => [Unrelated(f)]) { Keys = [UnrelatedKey], Map = "later-format" },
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
            new("F11", "An unrelated app whose installation folder is pending deletion", OwnedAtApply, "folder", f => [Peer("f11", "Contoso Editor", Path.Combine(f.Root, "Editor"))]),
            new("F13", "A Store app whose external location is the reviewed folder", OwnedAtReview, "folder",
                f => [Notes(f, "1.0.0.0") with { ExternalLocation = f.Folder }]) { Keys = [NotesKey] },
            new("R1", "An app whose name matches the reviewed key apart from its version", OwnedAtReview, "key", f => [Peer("r1", f.App.DisplayName + " 2.1", null)]),
            new("R2", "An app named like a subkey of the reviewed key", OwnedAtReview, "key", f => [Peer("r2", "Fabrikam Helper", Path.Combine(f.Root, "Fabrikam Helper"))]),
            new("R3", "An app installed at a folder a value under the reviewed key names", OwnedAtReview, "key", f => [Peer("r3", "Contoso Shared Tool", f.Shared)]),
            new("R4", "An app installed at a folder the reviewed value names", OwnedAtReview, "value", f => [Peer("r4", "Contoso Shared Tool", f.Shared)]),
            new("R5", "An app installed on a network path, for the reviewed key", OwnedAtReview, "key", f => [Peer("r5", "Contoso Network", Offline + "\\Tool")]),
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
            var dir = Directory.CreateDirectory(Path.Combine(row.Id == "F7" ? aliasRoot ?? root : root, row.Id)).FullName;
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
            using (var key = hive.CreateSubKey(keyPath + "\\Fabrikam Helper")) key.SetValue("Setting", 1);
            using (var key = hive.CreateSubKey(launchers)) key.SetValue(name, "\"" + Path.Combine(folder, "app.exe") + "\" --plugins \"" + shared + "\"");
            var brief = row.Id == "F7" ? PathSpellingChecks.Alias(folder, "ROOOWN~1") : null;
            if (row.Id == "F7" && brief is null)
            {
                if (aliasRoot is not null) throw new IOException("The 8.3 ownership check could not create its short name.");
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
            row.Arrange?.Invoke(fixture);
            var after = row.After ?? row.Peers;
            var afterKeys = row.AfterKeys ?? row.Keys;
            var context = new CleanupContext(Path.Combine(dir, "queue.json"), authority, app, row.Peers(fixture), true) { Fingerprints = row.Keys };
            var maps = Path.Combine(dir, "maps");
            var calls = 0;
            CleanupContext Current()
            {
                if (++calls == 2 && row.DuringReview) context = context with { Peers = after(fixture), Fingerprints = afterKeys };
                return context;
            }
            var engine = new ApplicationCleanup(Current, [], [new("CurrentUser", "Registry64", scope, "key", null)], registrationsFolder: maps);
            var unmapped = new ApplicationCleanup(Current, [], [new("CurrentUser", "Registry64", scope, "key", null)]);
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
            var sibling = Path.ChangeExtension(reviewPath, ".registrations.json");
            if (row.Sibling is { } text)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(sibling)!);
                File.WriteAllText(sibling, text);
            }
            string Fill(string folder, int count, int days)
            {
                Directory.CreateDirectory(folder);
                for (var index = 0; index < count; index++)
                {
                    var old = Path.Combine(folder, (days * 1000 + index).ToString("x64") + ".registrations.json");
                    File.WriteAllText(old, "{}");
                    File.SetLastWriteTimeUtc(old, DateTime.UtcNow.AddDays(-days).AddMinutes(-1 - index));
                }
                return folder;
            }
            var meeting = Path.Combine(maps, "meeting.registrations.json");
            var outside = Path.Combine(dir, "outside");
            if (row.Folder == "aged") Fill(Fill(maps, 5, 8), 55, 0);
            if (row.Folder == "unrelated")
            {
                File.WriteAllText(Path.Combine(Fill(maps, 5, 8), "meeting.registrations.json"), "meeting notes");
                File.SetLastWriteTimeUtc(meeting, DateTime.UtcNow.AddDays(-100));
            }
            if (row.Folder == "junction") Link(maps, Fill(outside, 51, 8));
            if (row.SecondReview) previews.Add(engine.Preview(reviewPath, selection.Select(item => item.ItemId).ToArray(), true, true));
            if (row.Unreadable == "review") context = context with { LocationsComplete = false };
            calls = 0;
            try { plan = (row.OldReview ? unmapped : engine).Preview(reviewPath, selection.Select(item => item.ItemId).ToArray(), true, true); }
            catch (Exception error) when (error is InvalidDataException or UnauthorizedAccessException)
            {
                Measure(new { Review = error.Message });
                var expected = row.Outcome switch
                {
                    OwnedAtReview => Refusal + selection[0].Target, ChangedAtReview => Changed, IncompleteAtReview => Incomplete, LinkedAtReview => DataFolder.NotProtected, _ => null,
                };
                var outsideKept = row.Folder != "junction" || Directory.GetFiles(outside).Length == 51;
                check(error.Message == expected && outsideKept && !File.Exists(reviewPath) && State() == before,
                    row.Id + ": " + row.Text + " is " + row.Outcome + ", so the review is refused and nothing changes: " + error.Message);
                return;
            }
            previews.Add(plan);
            if (row.Outcome is OwnedAtReview or ChangedAtReview or IncompleteAtReview or LinkedAtReview)
            {
                check(false, row.Id + ": " + row.Text + " is " + row.Outcome + ", so the review is refused and nothing changes: the review went through");
                return;
            }
            var map = ApplicationCleanupRegistrations.PathFor(maps, OperationFiles.HashFile(reviewPath));
            var mapped = File.Exists(map);
            if (row.OtherStem) previews.Add(engine.Preview(Path.ChangeExtension(reviewPath, ".copy"), selection.Select(item => item.ItemId).ToArray(), true, true));
            if (row.SecondReview)
                check(OperationFiles.Read<ApplicationCleanupRegistrations>(map).ReviewHash == OperationFiles.HashFile(reviewPath),
                    "S2: a second review to the same path gets its own fingerprint file, bound to its bytes");
            if (row.Folder == "aged")
            {
                var kept = Directory.GetFiles(maps, "*.registrations.json");
                check(kept.Length == 56 && kept.Contains(map, StringComparer.OrdinalIgnoreCase) && kept.All(file => File.GetLastWriteTimeUtc(file) > DateTime.UtcNow.AddDays(-7)),
                    "P1: a review prunes fingerprint files older than seven days and keeps every newer one, its own among them: " + kept.Length);
            }
            if (row.Folder == "unrelated") check(File.Exists(meeting), "P3: pruning leaves an unrelated file whose name only ends like a fingerprint file");
            if (row.Map == "evicted")
            {
                File.SetLastWriteTimeUtc(map, DateTime.UtcNow.AddDays(-8));
                ApplicationCleanupRegistrations.Save(maps, 1000.ToString("x64"), []);
                check(!File.Exists(map), "P2: a later review prunes a fingerprint file older than seven days");
            }
            if (row.Map is "complete-temp" or "partial-temp")
            {
                var bytes = File.ReadAllBytes(map);
                var temporary = OperationFiles.TemporaryPath(map);
                File.Delete(map);
                File.WriteAllBytes(temporary, row.Map == "complete-temp" ? bytes : bytes[..(bytes.Length / 2)]);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddMinutes(-1));
            }
            if (row.Map == "later-format")
                File.WriteAllText(map, "{\"schemaVersion\":2,\"reviewHash\":\"" + OperationFiles.HashFile(reviewPath) + "\",\"registrations\":{},\"note\":\"later\"}");
            if (row.OtherReview)
                OperationFiles.Write(map, OperationFiles.Read<ApplicationCleanupRegistrations>(map) with { ReviewHash = new string('0', 64) });
            if (!row.DuringReview) context = context with { Peers = after(fixture), Fingerprints = afterKeys };
            if (row.Unreadable == "apply") context = context with { LocationsComplete = false };
            row.Change?.Invoke(fixture);
            using var peer = row.Id == "F11" ? NativeFiles.OpenEntry(Directory.CreateDirectory(Path.Combine(dir, "Editor")).FullName, false) : null;
            if (peer is not null)
            {
                var location = context.Peers.Single().InstallLocation!;
                using (var deleting = NativeFiles.OpenEntry(location, true))
                    if (NativeFiles.ClassicDelete(deleting) is { } error) throw error;
                check(NativeFiles.ResolvedPath(location) is { Walk: NativeFiles.PathWalk.Unknown, Pending: true } &&
                    !engine.Scan(CancellationToken.None).Candidates.Single(item => item.Target == folder).OwnershipComplete,
                    "F11: a pending peer folder leaves ownership unknown on a fresh scan");
            }
            void Deny(bool on)
            {
                var info = new FileInfo(map);
                var acl = info.GetAccessControl();
                var rule = new System.Security.AccessControl.FileSystemAccessRule(System.Security.Principal.WindowsIdentity.GetCurrent().User!,
                    System.Security.AccessControl.FileSystemRights.ReadData, System.Security.AccessControl.AccessControlType.Deny);
                if (on) acl.AddAccessRule(rule); else acl.RemoveAccessRule(rule);
                info.SetAccessControl(acl);
            }
            var held = row.Map == "locked" ? new FileStream(map, FileMode.Open, FileAccess.Read, FileShare.None) : null;
            if (row.Map == "denied") Deny(true);
            ApplicationCleanupJournal result;
            try { result = engine.Apply(reviewPath, OperationFiles.HashFile(reviewPath), journalPath); }
            catch (Exception error)
            {
                check(false, row.Id + ": " + row.Text + " is " + row.Outcome + ", so Apply answers instead of throwing: " + error.GetType().Name + ": " + error.Message);
                return;
            }
            finally
            {
                held?.Dispose();
                if (row.Map == "denied") Deny(false);
            }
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
                var again = engine.Apply(reviewPath, OperationFiles.HashFile(reviewPath), journalPath);
                check(again.Status == "applied", "G11: applying a review again after it applied keeps it applied, though its fingerprint file is gone: " + again.Status + " " + string.Join("; ", again.Errors));
                check(shapes.SequenceEqual([Preview, Journal, Preview]) && mapped && !File.Exists(map) && !File.Exists(sibling),
                    "G11: the review and journal keep exactly the members an earlier version reads, and the fingerprints sit in the app's own folder, not beside the review, until the review is applied: " + string.Join(" | ", shapes));
            }
            if (row.Outcome == Applies)
            {
                var removed = !Directory.Exists(folder) && Values(keyPath) == "missing" && Values(launchers) == "";
                if (row.Unreadable == "undo") context = context with { LocationsComplete = false };
                var restored = engine.Restore(journalPath);
                var untouchedSibling = row.Sibling is null ? !File.Exists(sibling) : File.ReadAllText(sibling) == row.Sibling;
                check(result.Status == "applied" && removed && restored.Status == "restored" && State() == before && untouchedSibling,
                    row.Id + ": " + row.Text + " owns nothing reviewed, so the cleanup completes and Undo puts everything back: " + string.Join("; ", result.Errors));
                return;
            }
            var untouched = !File.Exists(plan.Registry?.JournalPath) && !File.Exists(plan.Files?.JournalPath) && State() == before;
            var refusal = row.Outcome switch { OwnedAtApply => Refusal + selection[0].Target, IncompleteAtApply => Incomplete, _ => Changed };
            check(result.Status == "needsReconciliation" && result.Errors.SequenceEqual([refusal]) && untouched,
                row.Id + ": " + row.Text + " is " + row.Outcome + ", so the cleanup stops before any backup or deletion: " + string.Join("; ", result.Errors));
        }
    }
    static void ManyApps(Action<bool, string> check, int count, bool lockFirst = false, string? failAt = null, bool excluded = false)
    {
        if (excluded)
        {
            var inner = check;
            check = (passed, text) => inner(passed, text + "; with an unrelated path exclusion saved");
        }
        var folderIntent = failAt is "folder-intent" or "folder-retry";
        var directUndo = folderIntent || failAt is "child-intent-undo" or "folder-backed-up" or "folder-swapped";
        var root = TestFixtures.InheritingRoot("relevant-batch-" + count);
        var maps = Path.Combine(root, "maps");
        var apps = Directory.CreateDirectory(Path.Combine(root, "apps")).FullName;
        var refusedIntent = failAt is "writable" or "removed";
        var firstIntent = failAt?.StartsWith("first-", StringComparison.Ordinal) == true;
        var settingsPath = Path.Combine(apps, "Roo Industries Batch 0", "settings.txt");
        Microsoft.Win32.SafeHandles.SafeFileHandle? holder = null, busy = null;
        try
        {
            var engines = new Dictionary<string, ApplicationCleanup>();
            var parts = new List<CleanupPart>();
            for (var index = 0; index < count; index++)
            {
                var name = "Roo Industries Batch " + index;
                var folder = Directory.CreateDirectory(Path.Combine(apps, name)).FullName;
                var data = failAt == "folder-retry" ? Directory.CreateDirectory(Path.Combine(folder, "data")).FullName : folder;
                File.WriteAllText(Path.Combine(data, "settings.txt"), "fixture " + index);
                if (directUndo) Directory.SetLastWriteTimeUtc(data, DateTime.UtcNow.AddDays(-1));
                if (refusedIntent) File.SetAttributes(settingsPath, FileAttributes.ReadOnly);
                if (refusedIntent || failAt is "changed" or "swapped" or "missing") File.WriteAllText(Path.Combine(folder, "notes.txt"), "notes " + index);
                if (failAt is "swapped" or "missing") File.WriteAllText(Path.Combine(folder, "plans.txt"), "plans " + index);
                if (failAt == "gained")
                {
                    Directory.CreateDirectory(Path.Combine(folder, "data"));
                    File.WriteAllText(Path.Combine(folder, "data", "a.txt"), "a " + index);
                    File.WriteAllText(Path.Combine(folder, "data", "b.txt"), "b " + index);
                }
                var target = failAt == "leaf" ? Path.Combine(folder, "settings.txt") : folder;
                var app = new CleanupApplication { AppId = "fixture:batch-" + index, DisplayName = name, Publisher = "Fixture", InstallLocation = target, PackageFamilyName = null };
                var authority = new CleanupAuthority
                {
                    AppId = app.AppId, ProviderIdentityHash = new string('C', 64), Owner = OperationOwner.Current(),
                    ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
                };
                var context = new CleanupContext(Path.Combine(root, "queue.json"), authority, app, [], true) { Fingerprints = [UnrelatedKey] };
                var engine = new ApplicationCleanup(() => context, [], [], currentExclusions: excluded ? () => new() { Paths = [Path.Combine(root, "elsewhere")], Registry = [] } : null, registrationsFolder: maps);
                engines[app.AppId] = engine;
                var item = engine.Scan(CancellationToken.None).Candidates.Single(candidate => candidate.Target == target);
                var review = Path.Combine(root, "reviews", index + "-review.json");
                engine.Preview(review, [item.ItemId], true, true);
                parts.Add(new(review, OperationFiles.HashFile(review), Path.Combine(root, "reviews", index + "-journal.json")));
            }
            var batchPath = Path.Combine(root, "batch.json");
            CleanupBatch.Preview(batchPath, parts.ToArray());
            var batch = new CleanupBatch((_, appId) => engines[appId]);
            var journal = Path.Combine(root, "batch-journal.json");
            IEnumerable<FileBackupEntry> FileEntries() => Directory.GetFiles(Path.Combine(root, "reviews"), "*-files-journal.json").SelectMany(path => OperationFiles.Read<FileCleanupJournal>(path).Entries);
            var firstMap = ApplicationCleanupRegistrations.PathFor(maps, parts[0].ReviewHash);
            if (failAt == "before")
            {
                var folder = Path.Combine(apps, "Roo Industries Batch 0");
                var settings = Path.Combine(folder, "settings.txt");
                string[] Stop() => (batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal).Entries[0].Error ?? "").Split(Environment.NewLine);
                string[] heldStop;
                using (CreateFileW(settings, 1, 0, IntPtr.Zero, 3, 0, IntPtr.Zero)) heldStop = Stop();
                holder = CreateFileW(settings, 0x80, 7, IntPtr.Zero, 3, 0, IntPtr.Zero);
                CreateFileW(settings, 0x10000, 7, IntPtr.Zero, 3, 0x04000000, IntPtr.Zero).Dispose();
                var pendingStop = Stop();
                holder.Dispose();
                var goneStop = Stop();
                var kept = Directory.Exists(folder);
                check(heldStop.Contains(FileCleanupEngine.RecheckFailed + settings + ": " + new System.ComponentModel.Win32Exception(32).Message) &&
                    pendingStop.Contains(FileCleanupEngine.RecheckFailed + settings + ": " + new System.ComponentModel.Win32Exception(5).Message) &&
                    goneStop.Contains(FileCleanupEngine.ChangedAfterReview + folder) && kept,
                    "R-before: a reviewed file another program holds open, then deletes while still holding it, then lets go of, before the cleanup applies stops it each time with nothing removed, naming that file in plain words while it is held or its delete is pending and its folder as changed once it is gone: " +
                    string.Join(" / ", heldStop.Concat(pendingStop).Concat(goneStop).Where(line => line.Length != 0)) + ", folder kept " + kept);
                return;
            }
            CleanupBatchJournal applied;
            var failed = false;
            var refusals = failAt is "pending" or "released" or "undo" or "child-intent" or "child-intent-undo" or "folder-retry" ? 2 : 1;
            holder = failAt switch
            {
                "pending" or "released" => CreateFileW(Path.Combine(apps, "Roo Industries Batch 0"), 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero),
                "busy" => CreateFileW(Path.Combine(apps, "Roo Industries Batch 0"), 1, 1, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero),
                "child" or "leaf" => CreateFileW(Path.Combine(apps, "Roo Industries Batch 0", "settings.txt"), 0x80, 7, IntPtr.Zero, 3, 0, IntPtr.Zero),
                _ => null,
            };
#if GOVERNOR_TEST_HOOKS
            if (failAt == "read") FileLease.ReadingBackup = path =>
            {
                if (!path.EndsWith("settings.txt", StringComparison.Ordinal)) return;
                failed = FileEntries().Single(entry => entry.Original.Path == path).BackupIdentity is not null;
                throw new System.ComponentModel.Win32Exception(23, "BackupRead failed with Win32 23");
            };
            if (failAt is not (null or "undo" or "busy" or "child" or "leaf" or "copy" or "read")) OperationFiles.Writing = (_, bytes) =>
            {
                if (refusals == 0 || System.Text.Json.Nodes.JsonNode.Parse(bytes) is not System.Text.Json.Nodes.JsonObject saved) return;
                var status = (string?)saved["status"];
                if (failAt == "recreated" ? status == "applied" && saved["fileStatus"] is not null : saved["entries"]?[0]?["backupPath"] is not null && saved["entries"]!.AsArray().Select(entry => (string?)entry!["status"]).ToArray() is var states &&
                    (failAt == "final" ? status == "applied" : failAt == "backup" ? status == "preparing" && states.Contains("backedUp") :
                    failAt == "folder-retry" && failed ? states.Contains("restoreIntent") :
                    failAt == "child-intent" || directUndo && !folderIntent ? states.Contains("deleted") :
                    failAt is "pending" or "released" ? states.Skip(1).All(state => state == "deleted") && (states[0] == "deleted" || status == "needsReconciliation" && states[0] == "deleteIntent") :
                    states.Contains("deleteIntent") && (firstIntent || failAt == "replaced" || states.Contains("deleted"))))
                {
                    failed = true;
                    refusals--;
                    if (failAt == "replaced" || folderIntent && status == "deleting") FileCleanupEngine.InterruptAfterDeleteIntent = true;
                    else throw new UnauthorizedAccessException("Access is denied.");
                }
            };
#endif
            string? denied = null;
            void DenyCopy(string folder, bool on)
            {
                var info = new DirectoryInfo(folder);
                var acl = info.GetAccessControl();
                var rule = new System.Security.AccessControl.FileSystemAccessRule(System.Security.Principal.WindowsIdentity.GetCurrent().User!,
                    System.Security.AccessControl.FileSystemRights.CreateFiles, System.Security.AccessControl.AccessControlType.Deny);
                if (on) acl.AddAccessRule(rule); else acl.RemoveAccessRule(rule);
                info.SetAccessControl(acl);
            }
#if GOVERNOR_TEST_HOOKS
            if (failAt == "copy")
            {
                FileCleanupEngine.BackingUp = path =>
                {
                    if (failed) return;
                    failed = true;
                    denied = Path.GetDirectoryName(path)!;
                    DenyCopy(denied, true);
                };
                OperationFiles.Listing = _ =>
                {
                    if (denied is null) return;
                    DenyCopy(denied, false);
                    denied = null;
                };
            }
#endif
            try
            {
                using (lockFirst ? new FileStream(firstMap, FileMode.Open, FileAccess.Read, FileShare.Read) : null)
                    applied = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
                if (failAt == "folder-retry")
                    check(batch.Restore(journal).Status == "needsReconciliation" && refusals == 0,
                        "Undo stops after recording the surviving folder and before restoring its file");
            }
            finally
            {
#if GOVERNOR_TEST_HOOKS
                OperationFiles.Writing = null;
                OperationFiles.Listing = null;
                FileCleanupEngine.BackingUp = null;
                FileCleanupEngine.InterruptAfterDeleteIntent = false;
                FileLease.ReadingBackup = null;
#endif
                if (denied is not null) DenyCopy(denied, false);
            }
            if (firstIntent)
            {
                var entries = FileEntries().ToArray();
                var folder = entries.Single(entry => entry.Original.Directory);
                var file = entries.Single(entry => !entry.Original.Directory);
                var target = failAt == "first-added" ? folder : file;
                var extra = Path.Combine(folder.Original.Path, "new.txt");
                var stopped = failed && applied.Status == "needsReconciliation" && entries.All(entry => entry.Status == "backedUp") && File.ReadAllText(settingsPath) == "fixture 0";
                if (failAt == "first-held")
                {
                    using var locked = File.Open(settingsPath, FileMode.Open, FileAccess.Read, FileShare.None);
                    var blocked = batch.Restore(journal);
                    stopped &= blocked.Status == "needsReconciliation" && (blocked.Entries[0].Error ?? "").Contains(settingsPath + ": " + new System.ComponentModel.Win32Exception(32).Message);
                }
                if (failAt == "first-removed") File.Delete(settingsPath);
                else if (failAt == "first-added")
                {
                    File.WriteAllText(extra, "new data");
                    Directory.SetLastWriteTimeUtc(folder.Original.Path, DateTime.FromFileTimeUtc(folder.Original.LastWriteTime));
                }
                else File.WriteAllText(settingsPath, "new data");
                if (failAt is "first-edited" or "first-added")
                {
                    var retry = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
                    stopped &= retry.Status == "needsReconciliation" && (retry.Entries[0].Error ?? "").Contains(FileCleanupEngine.ChangedAfterReview + target.Original.Path);
                }
                var undo = batch.Restore(journal);
                var kept = FileEntries().Single(entry => entry.Original.Path == target.Original.Path);
                var intact = failAt == "first-removed" ? !File.Exists(settingsPath) : failAt == "first-added"
                    ? File.ReadAllText(extra) == "new data" && File.ReadAllText(settingsPath) == "fixture 0" && !File.Exists(file.BackupPath) : File.ReadAllText(settingsPath) == "new data";
                check(stopped && undo.Status == "restored" && intact && kept.Status == "backedUp" && kept.BackupPath == target.BackupPath &&
                    File.Exists(kept.BackupPath) && OperationFiles.HashFile(kept.BackupPath) == target.BackupHash && (undo.Entries[0].Error ?? "").Contains(FileCleanupEngine.KeptAtRestore + target.Original.Path),
                    $"After the first intent save is refused ({failAt}), Undo keeps the change and its backup. Stopped {stopped}, undo {undo.Status}, {undo.Entries[0].Error}");
                return;
            }
            if (directUndo)
            {
                var folder = FileEntries().Single(entry => entry.Original.Directory && entry.Status == (failAt == "folder-retry" ? "restored" : folderIntent ? "deleteIntent" : "backedUp")).Original;
                var child = FileEntries().Single(entry => !entry.Original.Directory && entry.Status == (failAt == "child-intent-undo" ? "deleteIntent" : "deleted")).Original;
                var touched = Directory.GetLastWriteTimeUtc(folder.Path).ToFileTimeUtc() != folder.LastWriteTime;
                if (failAt == "folder-swapped")
                {
                    Directory.Move(folder.Path, folder.Path + ".original");
                    Directory.CreateDirectory(folder.Path);
                    var refused = batch.Restore(journal);
                    check(refused.Status == "needsReconciliation" && (refused.Entries[0].Error ?? "").Contains(FileCleanupEngine.KeptAtRestore + folder.Path)
                        && !Directory.EnumerateFileSystemEntries(folder.Path).Any(), "Undo names a replacement folder and leaves it empty");
                    Directory.Delete(folder.Path);
                    Directory.Move(folder.Path + ".original", folder.Path);
                }
                var parent = Path.GetDirectoryName(folder.Path)!;
                var newer = DateTime.UtcNow.AddDays(1);
                if (failAt == "folder-retry") Directory.SetLastWriteTimeUtc(parent, newer);
                var direct = batch.Restore(journal);
                if (failAt == "folder-retry") check(Directory.GetLastWriteTimeUtc(parent) == newer, "Retrying Undo keeps the newer timestamp of the surviving folder's parent");
                using var recovered = FileLease.Open(folder.Path);
                check(failed && touched && direct.Status == "restored" && folder.SameObjectAndContent(recovered.Capture()) && File.ReadAllText(child.Path) == "fixture 0",
                    $"Direct Undo after child deletion ({failAt}) restores the original folder metadata and child: " + direct.Status + ", " + direct.Entries[0].Error);
                return;
            }
            var copyKept = File.Exists(Path.Combine(apps, "Roo Industries Batch 0", "settings.txt"));
            var gone = Directory.GetDirectories(apps).Length == 0;
            var mapsLeft = Directory.Exists(maps) ? Directory.GetFiles(maps, "*.registrations.json").Length : 0;
            var changed = failed && failAt == "changed" ? Directory.GetFiles(Path.Combine(apps, "Roo Industries Batch 0")).Single() : null;
            CleanupBatchJournal? heldResume = null;
            if (changed is not null)
                using (CreateFileW(changed, 1, 0, IntPtr.Zero, 3, 0, IntPtr.Zero)) heldResume = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
            if (changed is not null) File.AppendAllText(changed, " changed");
            var replaced = failed && failAt == "replaced" ? Directory.GetFiles(Path.Combine(apps, "Roo Industries Batch 0")).Single() : null;
            if (replaced is not null)
            {
                File.Delete(replaced);
                File.WriteAllText(replaced, "new data");
            }
            var sibling = Path.Combine(apps, "Roo Industries Batch 0", "notes.txt");
            var refusedState = refusedIntent ? FileEntries().Single(entry => entry.Original.Path == settingsPath).Status : null;
            var untouched = refusedIntent && applied.Status == "needsReconciliation" && !File.Exists(sibling) && File.GetAttributes(settingsPath) == FileAttributes.ReadOnly;
            if (refusedIntent) File.SetAttributes(settingsPath, FileAttributes.Normal);
            if (failed && failAt is "missing" or "removed") File.Delete(settingsPath);
            var swapped = failed && failAt == "swapped" ? settingsPath : null;
            if (swapped is not null)
            {
                File.WriteAllText(swapped + ".new", "new data");
                File.Move(swapped + ".new", swapped, true);
            }
            var opened = failed && failAt == "acl" ? Path.Combine(apps, "Roo Industries Batch 0") : null;
            if (opened is not null)
            {
                var info = new DirectoryInfo(opened);
                var acl = info.GetAccessControl();
                acl.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.WorldSid, null),
                    System.Security.AccessControl.FileSystemRights.ReadAttributes, System.Security.AccessControl.AccessControlType.Allow));
                info.SetAccessControl(acl);
            }
            var gained = failed && failAt == "gained" ? Path.Combine(apps, "Roo Industries Batch 0", "data") : null;
            if (gained is not null) File.WriteAllText(Path.Combine(gained, "new.txt"), "new data");
            var tampered = failed && failAt == "tampered" ? FileEntries().Single(entry => entry.Status == "deleted") : null;
            if (tampered is not null) File.AppendAllText(tampered.BackupPath, " changed");
            var recreated = failed && failAt is "recreated" or "final" ? Directory.CreateDirectory(Path.Combine(apps, "Roo Industries Batch 0")).FullName : null;
            if (failed && failAt == "held") holder = CreateFileW(Path.Combine(apps, "Roo Industries Batch 0"), 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
            var intent = failAt == "released" && FileEntries().Any(entry => entry.Original.Directory && entry.Status == "deleteIntent");
            if (failAt == "child-intent")
            {
                var child = FileEntries().Single(entry => entry.Status == "deleteIntent");
                Directory.SetLastWriteTimeUtc(Path.GetDirectoryName(child.Original.Path)!, DateTime.UtcNow.AddMinutes(-1));
            }
            var held = holder is { IsInvalid: false };
            if (failAt == "released") holder?.Dispose();
            var resumed = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
            var mapWhileHeld = File.Exists(firstMap);
            var heldUndo = failAt == "held" ? batch.Restore(journal, ["fixture:batch-0"]) : null;
            var heldAgain = failAt == "held" ? batch.Restore(journal, ["fixture:batch-0"]) : null;
            holder?.Dispose();
            var again = changed is null && failAt is not ("recreated" or "busy" or "child" or "leaf" or "pending") ? null : batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
            CleanupBatchJournal? heldSettle = null;
            if (failed && failAt == "final")
                using (CreateFileW(recreated!, 1, 0, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) heldSettle = batch.Apply(batchPath, OperationFiles.HashFile(batchPath), journal);
            var keptChanged = changed is not null && File.Exists(changed) && File.ReadAllText(changed).EndsWith(" changed");
            var folders = Directory.GetDirectories(apps).Length;
            var stale = failAt is "backup" or "delete" or "copy" or "read" or "child-intent" && FileEntries().Any(entry => entry.Error is not null);
            if (failAt is not null)
            {
                gone = failAt == "leaf" ? !File.Exists(Path.Combine(apps, "Roo Industries Batch 0", "settings.txt")) : Directory.GetDirectories(apps).Length == 0;
                mapsLeft = Directory.Exists(maps) ? Directory.GetFiles(maps, "*.registrations.json").Length : 0;
            }
            busy = failAt == "busy" ? CreateFileW(Directory.CreateDirectory(Path.Combine(apps, "Roo Industries Batch 0")).FullName, 1, 0, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero) : null;
            var busyUndo = busy is null ? null : batch.Restore(journal, ["fixture:batch-0"]);
            var busyAgain = busy is null ? null : batch.Restore(journal, ["fixture:batch-0"]);
            var busyHeld = busy is { IsInvalid: false };
            busy?.Dispose();
            if (busy is not null) Directory.Delete(Path.Combine(apps, "Roo Industries Batch 0"));
#if GOVERNOR_TEST_HOOKS
            string? refusedAt = null;
            if (failAt == "undo") OperationFiles.Writing = (path, bytes) =>
            {
                if (refusals == 0 || refusedAt is not null && refusedAt != path || System.Text.Json.Nodes.JsonNode.Parse(bytes) is not System.Text.Json.Nodes.JsonObject saved || saved["entries"]?[0]?["backupPath"] is null ||
                    saved["entries"]!.AsArray().Any(entry => (string?)entry!["status"] != "restored")) return;
                refusedAt = path;
                failed = true;
                refusals--;
                throw new UnauthorizedAccessException("Access is denied.");
            };
#endif
            CleanupBatchJournal restored;
            CleanupBatchJournal? undoAgain = null;
            try
            {
                restored = batch.Restore(journal);
                if (failAt == "undo") undoAgain = batch.Restore(journal);
            }
            finally
            {
#if GOVERNOR_TEST_HOOKS
                OperationFiles.Writing = null;
#endif
            }
            var back = Directory.GetDirectories(apps).Length == count;
            var first = applied.Entries.FirstOrDefault(entry => entry.Status != "applied");
            if (lockFirst)
            {
                var stayed = File.Exists(firstMap);
                var other = engines["fixture:batch-1"];
                var otherFolder = Path.Combine(apps, "Roo Industries Batch 1");
                string[] Item() => [other.Scan(CancellationToken.None).Candidates.Single(candidate => candidate.Target == otherFolder).ItemId];
                string? previewError = null;
                if (stayed) File.SetLastWriteTimeUtc(firstMap, DateTime.UtcNow.AddDays(-8));
                using (stayed ? new FileStream(firstMap, FileMode.Open, FileAccess.Read, FileShare.Read) : null)
                    try { other.Preview(Path.Combine(root, "reviews", "while-locked-review.json"), Item(), true, true); }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { previewError = error.Message; }
                var keptWhileLocked = File.Exists(firstMap);
                other.Preview(Path.Combine(root, "reviews", "after-release-review.json"), Item(), true, true);
                check(applied.Status == "applied" && gone && mapsLeft == 1 && stayed && previewError is null && keptWhileLocked && !File.Exists(firstMap) &&
                    resumed.Status == "applied" && restored.Status == "restored" && back,
                    "B3: a batch whose first fingerprint file can't be deleted when it applies still applies in full and keeps that file; once it is older than seven days a review prepared while it is still locked succeeds and leaves it, and the next review prunes it: " +
                    applied.Status + ", fingerprint files left " + mapsLeft + ", review while locked " + (previewError ?? "prepared") + (first is null ? "" : ", first stop " + first.Status + ": " + first.Error));
                return;
            }
            if (failAt == "changed")
            {
                var reason = resumed.Entries[0].Error ?? "";
                var whole = changed is not null && Directory.GetFiles(Path.GetDirectoryName(changed)!).Length == 2 && File.ReadAllText(changed).EndsWith(" changed");
                var heldReason = heldResume?.Entries[0].Error ?? "";
                var heldStop = changed is not null && heldResume?.Status == "needsReconciliation" &&
                    heldReason.Split(Environment.NewLine).Contains(FileCleanupEngine.RecheckFailed + changed + ": " + new System.ComponentModel.Win32Exception(32).Message);
                check(failed && applied.Status == "needsReconciliation" && heldStop && resumed.Status == "needsReconciliation" && changed is not null && reason.Contains(changed) &&
                    again?.Status == "needsReconciliation" && again.Entries[0].Error == reason && keptChanged && folders == count && restored.Status == "restored" && back && whole,
                    "R-changed: a batch resumed after a failed save while another program holds its remaining file open stops naming that file in plain words, then keeps that file once it changed in between, stops naming it, stops the same way when resumed again, and Undo puts everything back with that file as changed: failed " +
                    failed + ", resumed while held " + heldResume?.Status + " " + heldReason + ", resumed " + resumed.Status + ", again " + again?.Status + ", kept " + keptChanged + ", folders " + folders + ", undo " + restored.Status + ", restored whole " + whole + ", reason " + reason);
                return;
            }
            if (failAt == "replaced")
            {
                var stored = replaced is null ? null : FileEntries().Single(entry => string.Equals(entry.Original.Path, replaced, StringComparison.OrdinalIgnoreCase));
                var backup = stored?.BackupHash is not null && File.Exists(stored.BackupPath) && OperationFiles.HashFile(stored.BackupPath) == stored.BackupHash;
                var kept = replaced is not null && File.ReadAllText(replaced) == "new data";
                var undo = restored.Entries[0].Error ?? "";
                check(failed && resumed.Status == "needsReconciliation" && replaced is not null && (resumed.Entries[0].Error ?? "").Contains(replaced) &&
                    restored.Status == "needsReconciliation" && undo.Contains(replaced + " was kept") && backup && kept,
                    "R-replaced: a batch stopped after saving a delete intent, whose file is then replaced by new data, stays stopped when resumed, and Undo keeps the new file and the backup and says so: failed " +
                    failed + ", resumed " + resumed.Status + ", undo " + restored.Status + ", backup kept " + backup + ", new file kept " + kept + ", undo reason " + undo);
                return;
            }
            if (failAt == "missing" || refusedIntent)
            {
                var saved = FileEntries().Single(entry => entry.Original.Path == settingsPath).Status;
                var kept = failAt == "writable" ? File.GetAttributes(settingsPath) == FileAttributes.Normal : !File.Exists(settingsPath);
                check(failed && resumed.Status == "needsReconciliation" && (resumed.Entries[0].Error ?? "").Contains(settingsPath) && saved == "backedUp" &&
                    restored.Status == "restored" && kept && back && Directory.GetFiles(Path.GetDirectoryName(settingsPath)!).Length == (failAt == "removed" ? 1 : 2) &&
                    (!refusedIntent || untouched && refusedState == "backedUp" && File.ReadAllText(sibling) == "notes 0"),
                    $"After a refused delete intent, retry and Undo keep the user's file {failAt} and restore only deleted siblings. Saved {refusedState ?? saved}, retry {resumed.Status}, undo {restored.Status}, kept {kept}");
                return;
            }
            if (failAt == "swapped")
            {
                var stored = swapped is null ? null : FileEntries().Single(entry => string.Equals(entry.Original.Path, swapped, StringComparison.OrdinalIgnoreCase));
                var kept = swapped is not null && File.ReadAllText(swapped) == "new data";
                var whole = swapped is not null && Directory.GetFiles(Path.GetDirectoryName(swapped)!).Length == 3;
                check(failed && resumed.Status == "needsReconciliation" && swapped is not null && (resumed.Entries[0].Error ?? "").Contains(swapped) &&
                    stored?.Status == "backedUp" && restored.Status == "restored" && kept && whole && back,
                    "R-swapped: a batch stopped after its first delete, whose untouched file another program then replaces, stays stopped when resumed naming that file, and Undo puts the deleted file back and settles with the replacement kept: failed " +
                    failed + ", resumed " + resumed.Status + ", entry " + stored?.Status + ", undo " + restored.Status + ", replacement kept " + kept + ", files back " + whole + ", reason " + resumed.Entries[0].Error);
                return;
            }
            if (failAt == "gained")
            {
                var reason = resumed.Entries[0].Error ?? "";
                var kept = gained is not null && File.ReadAllText(Path.Combine(gained, "new.txt")) == "new data";
                var whole = gained is not null && File.ReadAllText(Path.Combine(gained, "a.txt")) == "a 0" && File.ReadAllText(Path.Combine(gained, "b.txt")) == "b 0";
                check(failed && resumed.Status == "needsReconciliation" && gained is not null && reason.Split(Environment.NewLine).Contains(FileCleanupEngine.ChangedAfterReview + gained) &&
                    kept && restored.Status == "restored" && (restored.Entries[0].Error ?? "").Contains(FileCleanupEngine.KeptAtRestore + gained) && whole && back,
                    "R-gained: a batch stopped after its first delete, whose half-emptied folder then gains a new file, keeps that folder and the new file when resumed, stops naming the folder, and Undo puts the deleted files back: failed " +
                    failed + ", resumed " + resumed.Status + ", new file kept " + kept + ", undo " + restored.Status + ", files back " + whole + ", reason " + reason);
                return;
            }
            if (failAt == "tampered")
            {
                var undo = restored.Entries[0].Error ?? "";
                check(failed && resumed.Status == "applied" && tampered is not null && restored.Status == "needsReconciliation" &&
                    undo.Split(Environment.NewLine).Contains(FileCleanupEngine.StoppedAt + tampered.Original.Path + ": The file backup is missing or changed."),
                    "R-tampered: Undo of a batch whose deleted file's backup changed stops naming that file: failed " + failed + ", resumed " + resumed.Status + ", undo " + restored.Status + ", undo reason " + undo);
                return;
            }
            if (failAt is "recreated" or "final")
            {
                var stop = FileCleanupEngine.StoppedAt + recreated + ": Data exists again. It will not be removed again.";
                bool Stops(CleanupBatchJournal? state) => state is null || state.Status == "needsReconciliation" && (state.Entries[0].Error ?? "").Split(Environment.NewLine).Contains(stop);
                var firstLines = (first?.Error ?? "").Split(Environment.NewLine);
                var bare = firstLines.Contains("Access is denied.") && !firstLines.Any(line => new[] { FileCleanupEngine.StoppedAt, FileCleanupEngine.RecheckFailed, FileCleanupEngine.ChangedAfterReview }.Any(prefix => line.StartsWith(prefix, StringComparison.Ordinal)));
                var heldStop = heldSettle is null || heldSettle.Status == "needsReconciliation" &&
                    (heldSettle.Entries[0].Error ?? "").Split(Environment.NewLine).Contains(FileCleanupEngine.StoppedAt + recreated + ": " + new System.ComponentModel.Win32Exception(32).Message);
                check(failed && recreated is not null && bare && Stops(resumed) && Stops(again) && (again is not null) == (failAt == "recreated") && (heldSettle is not null) == (failAt == "final") && heldStop,
                    "R-" + failAt + ": a batch " + (failAt == "recreated" ? "whose file cleanup applied but whose app journal save failed" : "whose final file journal save failed after every delete") +
                    " stops on the save without naming a reviewed file, and once its reviewed folder is recreated stops naming that folder when resumed" + (failAt == "recreated" ? " and again when resumed a second time" : " and, while another program holds it open, in plain words") +
                    ", never reporting done: failed " + failed + ", first stop " + first?.Error + ", resumed " + resumed.Status + ", again " + again?.Status + ", reason " + resumed.Entries[0].Error + " / " + again?.Entries[0].Error + " / " + heldSettle?.Entries[0].Error);
                return;
            }
            if (failAt == "released")
            {
                check(failed && held && intent && resumed.Status == "applied" && gone && mapsLeft == 0 && restored.Status == "restored" && back,
                    "R-released: a batch whose last delete was never recorded, resumed after the program holding its folder lets go, finds that folder already gone, finishes, and Undo puts everything back: failed " +
                    failed + ", held " + held + ", folder saved as a delete intent " + intent + ", resumed " + resumed.Status + ", folders gone " + gone + ", undo " + restored.Status + ", reason " + resumed.Entries[0].Error);
                return;
            }
            if (failAt is "held" or "pending")
            {
                var heldLines = (heldUndo?.Entries[0].Error ?? "").Split(Environment.NewLine).Concat((heldAgain?.Entries[0].Error ?? "").Split(Environment.NewLine)).ToArray();
                bool StillHeld(CleanupBatchJournal? state) => state is null || state.Status == "needsReconciliation" && (state.Entries[0].Error ?? "").Split(Environment.NewLine) is var lines &&
                    lines.Contains(FileCleanupEngine.StoppedAt + Path.Combine(apps, "Roo Industries Batch 0") + ": " + FileCleanupEngine.StillHeld) && !lines.Any(line => line.Contains("NTSTATUS", StringComparison.Ordinal));
                var unlinked = PosixDelete(apps);
                bool PutBack(CleanupBatchJournal? state) => state is { Status: "partiallyRestored" } && state.Entries[0] is { Status: "restored", Error: null };
                var stopped = resumed.Status == "needsReconciliation" && mapWhileHeld && (resumed.Entries[0].Error ?? "").Contains(FileCleanupEngine.StoppedAt + Path.Combine(apps, "Roo Industries Batch 0"));
                var outcome = unlinked ? resumed.Status == "applied" && !mapWhileHeld : stopped;
                var undone = failAt == "pending" ? again?.Status == "applied" && gone && mapsLeft == 0 : unlinked
                    ? PutBack(heldUndo) && PutBack(heldAgain) && folders == 1 && mapsLeft == 0
                    : StillHeld(heldUndo) && StillHeld(heldAgain) && folders == count - 1 && mapsLeft == count;
                check(failed && held && outcome && undone && restored.Status == "restored" && back,
                    "R-" + failAt + ": a held folder completes only if already unlinked, otherwise its review stays until release, and Undo puts everything back: failed " +
                    failed + ", held " + held + ", resumed " + resumed.Status + ", undo while held " + heldUndo?.Status + " " + string.Join(" / ", heldLines) + ", folders gone " + gone + ", undo " + restored.Status + ", reason " + resumed.Entries[0].Error);
                return;
            }
            if (failAt is "busy" or "child" or "leaf")
            {
                var folder = Path.Combine(apps, "Roo Industries Batch 0");
                var open = new System.ComponentModel.Win32Exception(32).Message;
                var stop = failAt == "busy" ? FileCleanupEngine.RecheckFailed + folder + ": " + open : FileCleanupEngine.StoppedAt + Path.Combine(folder, "settings.txt") + ": " + open;
                string[] Lines(CleanupBatchJournal? state) => (state?.Entries[0].Error ?? "").Split(Environment.NewLine);
                bool Plain(CleanupBatchJournal? state) => !Lines(state).Any(line => line.Contains("NTSTATUS", StringComparison.Ordinal) || line.StartsWith(FileCleanupEngine.ChangedAfterReview, StringComparison.Ordinal));
                bool Stops(CleanupBatchJournal state) => state.Status == "needsReconciliation" && Lines(state).Contains(stop) && Plain(state);
                bool UndoStops(CleanupBatchJournal? state) => state?.Status == "needsReconciliation" && Lines(state).Contains(FileCleanupEngine.StoppedAt + folder + ": " + open) && Plain(state);
                var undoHeld = failAt != "busy" || busyHeld && UndoStops(busyUndo) && UndoStops(busyAgain);
                var unlinked = failAt != "busy" && PosixDelete(apps);
                var outcome = unlinked ? applied.Status == "applied" && resumed.Status == "applied" && !mapWhileHeld : Stops(applied) && Stops(resumed) && mapWhileHeld;
                check(held && outcome && again?.Status == "applied" && gone && mapsLeft == 0 && undoHeld && restored.Status == "restored" && back &&
                    File.ReadAllText(Path.Combine(folder, "settings.txt")) == "fixture 0",
                    "R-" + failAt + ": a batch whose " + (failAt == "busy" ? "folder another program holds open without letting it be deleted" : "deleted file another program still holds open") +
                    (unlinked ? ", on a volume that removes a held file at once, finishes while that file is held" :
                    (failAt == "child" ? ", on a volume that leaves a held file pending," : "") + " stops naming " + (failAt == "busy" ? "that folder" : "that file, not its folder,") +
                    " in plain words, stops the same way when resumed while it is held, finishes once that program lets go") +
                    (failAt == "busy" ? ", Undo and Restore again while a new folder at that path is held open each stop naming it in plain words" : "") + ", and Undo puts everything back: applied " + applied.Status +
                    ", resumed " + resumed.Status + ", again " + again?.Status + ", undo while held " + busyUndo?.Status + ", restore again while held " + busyAgain?.Status + ", folders gone " + gone + ", undo " + restored.Status +
                    ", reasons " + string.Join(" / ", Lines(applied).Concat(Lines(resumed)).Concat(Lines(busyUndo)).Where(line => line.Length != 0)));
                return;
            }
            if (failAt == "undo")
            {
                string[] Bare(CleanupBatchJournal? state) => state is { Status: "needsReconciliation" } && state.Entries.SelectMany(entry => (entry.Error ?? "").Split(Environment.NewLine)).ToArray() is var stops &&
                    stops.Contains("Access is denied.") && !stops.Any(line => line.StartsWith(FileCleanupEngine.StoppedAt, StringComparison.Ordinal)) ? stops : [];
                var lines = Bare(restored).Concat(Bare(undoAgain)).ToArray();
                var files = Enumerable.Range(0, count).All(index => File.ReadAllText(Path.Combine(apps, "Roo Industries Batch " + index, "settings.txt")) == "fixture " + index);
                var retried = batch.Restore(journal);
                var whole = Directory.GetDirectories(apps).Length == count;
                var removedAgain = Path.Combine(apps, "Roo Industries Batch 0", "settings.txt");
                File.Delete(removedAgain);
                var twice = batch.Restore(journal);
                var settled = twice.Status == "restored" && twice.Entries.All(entry => entry.Error is null) && !File.Exists(removedAgain);
                check(failed && refusals == 0 && resumed.Status == "applied" && Bare(restored).Length != 0 && Bare(undoAgain).Length != 0 &&
                    files && retried.Status == "restored" && whole && settled,
                    "R-undo: Undo whose file journal save fails stops on the save without naming a reviewed file or its folder, with every file put back, Restore again whose save fails stops the same way, Restore once the save works finishes, and Restore of the restored batch after a file is deleted again does nothing: failed " + failed +
                    ", undo " + restored.Status + ", restore again with the save failing " + undoAgain?.Status + ", files back " + files + ", again " + retried.Status + ", folders back " + whole + ", restore again " + twice.Status + " " + settled + ", reasons " + string.Join(" / ", lines.Where(line => line.Length != 0)));
                return;
            }
            if (failAt == "acl")
            {
                var reason = resumed.Entries[0].Error ?? "";
                var kept = opened is not null && Directory.Exists(opened);
                check(failed && resumed.Status == "needsReconciliation" && opened is not null && reason.Split(Environment.NewLine).Contains(FileCleanupEngine.ChangedAfterReview + opened) && kept &&
                    restored.Status == "restored" && (restored.Entries[0].Error ?? "").Contains(FileCleanupEngine.KeptAtRestore + opened) && back,
                    "R-acl: a batch stopped after its first delete, whose folder's permissions then change, keeps that folder when resumed, stops naming it, and Undo puts the deleted file back: failed " +
                    failed + ", resumed " + resumed.Status + ", folder kept " + kept + ", undo " + restored.Status + ", reason " + reason);
                return;
            }
            if (failAt is not null)
            {
                var stop = failAt switch
                {
                    "read" => copyKept && first?.Error == FileCleanupEngine.StoppedAt + Path.Combine(apps, "Roo Industries Batch 0", "settings.txt") + ": " + new System.ComponentModel.Win32Exception(23).Message,
                    "copy" => copyKept && first?.Error is { } error && !error.Contains(apps, StringComparison.OrdinalIgnoreCase) &&
                        error.StartsWith(FileCleanupEngine.StoppedAt + Path.Combine(root, "reviews", "file-backup-"), StringComparison.Ordinal),
                    _ => first?.Error == "Access is denied.",
                };
                check(failed && applied.Status == "needsReconciliation" && stop && resumed.Status == "applied" && !stale && gone && mapsLeft == 0 && restored.Status == "restored" && back,
                    "R-" + failAt + ": a batch " + (failAt is "read" or "copy" ? "names the failed backup " + failAt + " and deletes nothing" : "reports the journal save failure without naming a reviewed file") +
                    ", finishes when resumed with that stop cleared, removes every folder and fingerprint file, and Undo puts everything back: failed " + failed + ", first " + applied.Status +
                    ", resumed " + resumed.Status + ", stale stop " + stale + ", fingerprint files left " + mapsLeft + ", undo " + restored.Status + (first is null ? "" : ", first stop " + first.Error));
                return;
            }
            check(applied.Status == "applied" && gone && mapsLeft == 0 && resumed.Status == "applied" && restored.Status == "restored" && back,
                "B" + count + ": a batch of " + count + " apps prepared and applied in full removes each review's fingerprint file once applied, stays applied when resumed, and Undo puts everything back: " +
                applied.Status + ", fingerprint files left " + mapsLeft + ", resumed " + resumed.Status + (first is null ? "" : ", first stop " + first.Status + ": " + first.Error));
        }
        finally
        {
            holder?.Dispose();
            busy?.Dispose();
            if (refusedIntent && File.Exists(settingsPath)) File.SetAttributes(settingsPath, FileAttributes.Normal);
            Directory.Delete(root, true);
        }
    }

    static void GoldenInventoryHash(Action<bool, string> check)
    {
        CleanupApplication notes = new() { AppId = "registry:contoso-notes", DisplayName = "Contoso Notes", Publisher = "Contoso", InstallLocation = @"C:\Fixture\Contoso Notes", PackageFamilyName = null };
        CleanupApplication paint = new() { AppId = "appx:contoso-paint", DisplayName = "Contoso.Paint", Publisher = "CN=Contoso", InstallLocation = null, PackageFamilyName = "Contoso.Paint_fixture" };
        var described = notes with { ExternalLocation = @"C:\Fixture\Contoso Notes Data" };
        var authority = new CleanupAuthority
        {
            AppId = notes.AppId, ProviderIdentityHash = new string('C', 64), Owner = new("FIXTURE", "S-1-5-21-0"),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var hash = new CleanupContext(@"C:\Fixture\queue.json", authority, notes, [paint, described, notes], true).InventoryHash;
        check(hash == "529B7C1995D75E9A9B8E95D0A371B9E83FC5AD8AC0D82167F833BB38B6532C02",
            "A review saved before fingerprints is compared with the same inventory hash the earlier build wrote: " + hash);
    }

    static void ReadOnlyFile(Action<bool, string> check, FileAttributes attributes, bool mapped = false, bool integrity = false, FileAttributes folder = 0, bool interrupted = false)
    {
        var root = TestFixtures.InheritingRoot("read-only-cleanup");
        if ((mapped || integrity) && PosixDelete(root)) { Directory.Delete(root); return; }
        var expected = attributes | (integrity ? FileAttributes.IntegrityStream : 0);
        var file = Path.Combine(root, "app", "helper.dll");
        var content = File.ReadAllBytes(Path.Combine(Environment.SystemDirectory, "version.dll"));
        var authority = new CleanupAuthority
        {
            AppId = "fixture:read-only-cleanup", ProviderIdentityHash = new string('C', 64), Owner = OperationOwner.Current(),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var engine = new FileCleanupEngine(() => authority);
        var image = IntPtr.Zero;
        try
        {
            if (integrity) Integrity(root);
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            File.WriteAllBytes(file, content);
            File.SetAttributes(file, attributes);
            var app = Path.GetDirectoryName(file)!;
            if (folder != 0) File.SetAttributes(app, folder | FileAttributes.Directory);
            var folderBefore = File.GetAttributes(app);
            var review = Path.Combine(root, "review.json");
            var journal = Path.Combine(root, "journal.json");
            var sibling = Path.Combine(app, "first.txt");
            if (interrupted) File.WriteAllText(sibling, "first");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, interrupted ? [sibling, file] : [folder != 0 ? app : file], true));
#if GOVERNOR_TEST_HOOKS
            if (interrupted)
            {
                var hash = OperationFiles.HashFile(review);
                FileLease.ClassicDeletePath = file;
                FileCleanupJournal? atClear = null;
                NativeFiles.ReadOnlyCleared = handle =>
                {
                    if (!NativeFiles.SameFinalPath(NativeFiles.FinalPath(handle), @"\\?\" + file)) return;
                    atClear = OperationFiles.Read<FileCleanupJournal>(journal);
                    throw new IOException("Interrupted after clearing read-only");
                };
                FileBackupEntry saved;
                try { saved = engine.Apply(review, hash, journal).Entries.Single(e => e.Original.Path == file); }
                finally { NativeFiles.ReadOnlyCleared = null; FileLease.ClassicDeletePath = null; }
                check(atClear?.SchemaVersion == 2 && atClear.Entries.All(e => e.BackupIdentity is null) &&
                    atClear.Entries.Single(e => e.Original.Path == sibling).Status == "deleted" && !File.Exists(sibling) &&
                    atClear.Entries.Single(e => e.Original.Path == file).Status == "deleteIntent",
                    "An interrupted read-only deletion after an earlier deletion requires the newer recovery host");
                var retry = engine.Apply(review, hash, journal);
                var entry = retry.Entries.Single(e => e.Original.Path == file);
                var preserved = saved.Status == "deleteIntent" && File.GetAttributes(file) == FileAttributes.Normal && retry.Status == "needsReconciliation" &&
                    entry.Status == "deleteIntent" && entry.BackupPath == saved.BackupPath && entry.BackupHash == saved.BackupHash && File.Exists(entry.BackupPath) && OperationFiles.HashFile(entry.BackupPath) == saved.BackupHash;
                File.SetAttributes(file, FileAttributes.Hidden);
                var keptChange = engine.Restore(journal).Status == "needsReconciliation" && File.GetAttributes(file) == FileAttributes.Hidden;
                File.SetAttributes(file, FileAttributes.Normal);
                var undo = engine.Restore(journal);
                using var recovered = FileLease.Open(file);
                check(preserved && keptChange && undo.Status == "restored" && undo.SchemaVersion == 1 && File.ReadAllText(sibling) == "first" && saved.Original.SameObjectAndContent(recovered.Capture()),
                    "Retry keeps the backup after classic delete cleared read-only and Undo preserves unrelated changes before restoring the original attributes: " + entry.Status + ", " + undo.Status);
                return;
            }
#endif
            if (mapped && (image = LoadLibraryExW(file, IntPtr.Zero, 1)) == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
            var first = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var kept = File.Exists(file) ? File.GetAttributes(file) : (FileAttributes?)null;
            if (mapped) { FreeLibrary(image); image = IntPtr.Zero; }
            var applied = mapped ? engine.Apply(review, OperationFiles.HashFile(review), journal) : first;
            var gone = !File.Exists(file) && (folder == 0 || !Directory.Exists(app));
            var restored = engine.Restore(journal);
            var found = File.Exists(file) ? File.GetAttributes(file) : (FileAttributes?)null;
            var folderAfter = Directory.Exists(app) ? File.GetAttributes(app) : (FileAttributes?)null;
            var back = found == expected && File.ReadAllBytes(file).SequenceEqual(content) && folderAfter == folderBefore;
            var locks = Directory.EnumerateFiles(root, "*.lock", SearchOption.AllDirectories).Count();
            var stopped = first.Status == "needsReconciliation" && first.Entries[0].Error == FileCleanupEngine.StoppedAt + file + ": " + new System.ComponentModel.Win32Exception(5).Message;
            check((!mapped || stopped && kept == expected) && applied.Status == "applied" && gone && restored.Status == "restored" && back && locks == 0,
                (mapped ? "A reviewed read-only hidden file loaded as an image, on a volume that only deletes the classic way, stops naming that file and access denied and keeps its attributes, finishes once the image is unloaded"
                    : integrity ? "A reviewed cleanup of a read-only hidden integrity-stream file, on a volume that only deletes the classic way, finishes"
                    : folder != 0 ? "A reviewed cleanup of a " + (folder == FileAttributes.ReadOnly ? "read-only" : "hidden") + " folder holding a read-only file finishes"
                    : attributes == FileAttributes.ReadOnly ? "A reviewed cleanup of a file whose only attribute is read-only finishes"
                    : "A reviewed cleanup of a read-only hidden file finishes") +
                ", and Undo puts " + (folder == 0 ? "it" : "the folder back " + (folder == FileAttributes.ReadOnly ? "read-only" : "hidden") + " and the file") + " back " + (attributes == FileAttributes.ReadOnly ? "read-only" : "read-only and hidden") + ", leaving no operation lock behind: first " + first.Status + ", attributes kept " + kept + ", applied " + applied.Status + ", gone " + gone + ", undo " + restored.Status + ", back " + back + ", attributes after undo " + found + ", folder " + folder + " before " + folderBefore + " after " + folderAfter + ", locks left " + locks +
                ", reason " + first.Entries[0].Error + ", undo reason " + string.Join(" | ", restored.Entries.Select(entry => entry.Error).OfType<string>()));
        }
        finally
        {
            if (image != IntPtr.Zero) FreeLibrary(image);
            foreach (var path in Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories)) File.SetAttributes(path, File.GetAttributes(path).HasFlag(FileAttributes.Directory) ? FileAttributes.Directory : FileAttributes.Normal);
            Directory.Delete(root, true);
        }
    }

    static void Integrity(string folder)
    {
        using var handle = CreateFileW(folder, 0x3, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        var crc64 = new byte[8];
        crc64[0] = 2;
        if (handle.IsInvalid || !DeviceIoControl(handle, 0x9C280, crc64, crc64.Length, IntPtr.Zero, 0, out _, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception();
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle handle, uint code, byte[] input, int inputSize, IntPtr output, int outputSize, out int returned, IntPtr overlapped);

    static void ReadExecuteOnlyFiles(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("read-execute-cleanup");
        var reviewed = Path.Combine(root, "app", "settings.txt");
        var tree = Path.Combine(root, "tree", "settings.txt");
        var matched = Path.Combine(root, "matched", "settings.txt");
        var authority = new CleanupAuthority
        {
            AppId = "fixture:read-execute-cleanup", ProviderIdentityHash = new string('E', 64), Owner = OperationOwner.Current(),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var engine = new FileCleanupEngine(() => authority);
        string Acl(string path) => new FileInfo(path).GetAccessControl().GetSecurityDescriptorSddlForm(System.Security.AccessControl.AccessControlSections.Access);
        try
        {
            var security = new System.Security.AccessControl.FileSecurity();
            security.SetAccessRuleProtection(true, false);
            security.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinAdministratorsSid, null),
                System.Security.AccessControl.FileSystemRights.ReadAndExecute, System.Security.AccessControl.AccessControlType.Allow));
            foreach (var path in new[] { reviewed, tree, matched })
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllText(path, "read and execute only");
                if (path == reviewed) File.SetAttributes(path, FileAttributes.ReadOnly);
                new FileInfo(path).SetAccessControl(security);
            }
            var acl = Acl(reviewed);
            var attributes = File.GetAttributes(reviewed);
            var review = Path.Combine(root, "review.json");
            var journal = Path.Combine(root, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [reviewed], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var gone = !File.Exists(reviewed);
            var restored = engine.Restore(journal);
            var back = File.Exists(reviewed) && File.ReadAllText(reviewed) == "read and execute only" && Acl(reviewed) == acl && attributes.HasFlag(FileAttributes.ReadOnly) && File.GetAttributes(reviewed) == attributes;
            check(applied.Status == "applied" && gone && restored.Status == "restored" && back,
                "A reviewed cleanup of a read-only file whose own permissions grant only read and execute, in a folder it may delete from, finishes, and Undo puts it back read-only with those permissions: applied " +
                applied.Status + ", gone " + gone + ", undo " + restored.Status + ", back " + back + ", reason " + string.Join("; ", applied.Entries.Select(entry => entry.Error).Where(error => error is not null)));
            string? treeError = null;
            try { FileLease.DeleteTree(tree); } catch (Exception error) { treeError = error.Message; }
            check(treeError is null && !File.Exists(tree), "A tree delete removes a file whose own permissions grant only read and execute: " + (treeError ?? (File.Exists(tree) ? "kept" : "gone")));
            var folder = Path.GetDirectoryName(matched)!;
            var left = FileLease.DeleteMatching(folder, FileLease.Entries(folder));
            check(left.Count == 0 && !Directory.Exists(folder), "A matching delete removes a file whose own permissions grant only read and execute: left " + string.Join(", ", left));
        }
        finally
        {
            foreach (var path in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
            {
                var open = new System.Security.AccessControl.FileSecurity();
                open.SetAccessRuleProtection(false, false);
                new FileInfo(path).SetAccessControl(open);
                File.SetAttributes(path, FileAttributes.Normal);
            }
            Directory.Delete(root, true);
        }
    }

    static void ModifyOnlyFolder(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("modify-only-cleanup");
        var app = Path.Combine(root, "app");
        var file = Path.Combine(app, "settings.txt");
        var attributes = FileAttributes.ReadOnly | FileAttributes.Hidden;
        var authority = new CleanupAuthority
        {
            AppId = "fixture:modify-only-cleanup", ProviderIdentityHash = new string('D', 64), Owner = OperationOwner.Current(),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var engine = new FileCleanupEngine(() => authority);
        string Acl(string path) => new FileInfo(path).GetAccessControl().GetSecurityDescriptorSddlForm(System.Security.AccessControl.AccessControlSections.Access);
        try
        {
            Directory.CreateDirectory(app);
            var security = new System.Security.AccessControl.DirectorySecurity();
            security.SetAccessRuleProtection(true, false);
            security.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinAdministratorsSid, null),
                System.Security.AccessControl.FileSystemRights.Modify, System.Security.AccessControl.InheritanceFlags.ContainerInherit | System.Security.AccessControl.InheritanceFlags.ObjectInherit,
                System.Security.AccessControl.PropagationFlags.None, System.Security.AccessControl.AccessControlType.Allow));
            new DirectoryInfo(app).SetAccessControl(security);
            File.WriteAllText(file, "modify only");
            var own = new System.Security.AccessControl.FileSecurity();
            own.SetAccessRuleProtection(true, false);
            own.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinAdministratorsSid, null),
                System.Security.AccessControl.FileSystemRights.FullControl, System.Security.AccessControl.AccessControlType.Allow));
            new FileInfo(file).SetAccessControl(own);
            File.SetAttributes(file, attributes);
            var acl = Acl(file);
            var folderAcl = new DirectoryInfo(app).GetAccessControl().GetSecurityDescriptorSddlForm(System.Security.AccessControl.AccessControlSections.Access);
            var review = Path.Combine(root, "review.json");
            var journal = Path.Combine(root, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [app], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var gone = !Directory.Exists(app);
            var restored = engine.Restore(journal);
            var found = File.Exists(file) ? File.GetAttributes(file) : (FileAttributes?)null;
            var back = found == attributes && File.ReadAllText(file) == "modify only" && Acl(file) == acl &&
                new DirectoryInfo(app).GetAccessControl().GetSecurityDescriptorSddlForm(System.Security.AccessControl.AccessControlSections.Access) == folderAcl;
            var left = Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories)
                .Where(path => Path.GetFileName(path).StartsWith(".roo-industries-restore-", StringComparison.Ordinal) || path.EndsWith(".lock", StringComparison.OrdinalIgnoreCase)).Select(Path.GetFileName).ToArray();
            check(applied.Status == "applied" && gone && restored.Status == "restored" && back && left.Length == 0,
                "A reviewed cleanup of a folder whose own permissions give administrators only Modify, holding a read-only hidden file with its own permissions, removes both, and Undo puts the folder and the file back with their attributes and permissions, leaving no restore file or operation lock behind: applied " +
                applied.Status + ", gone " + gone + ", undo " + restored.Status + ", back " + back + ", attributes after undo " + found + ", left " + string.Join(", ", left) +
                ", reason " + string.Join("; ", applied.Entries.Select(entry => entry.Error).Where(error => error is not null)) + ", undo reason " + string.Join(" | ", restored.Entries.Select(entry => entry.Error).OfType<string>()));
        }
        finally
        {
            if (Directory.Exists(app))
            {
                var open = new System.Security.AccessControl.DirectorySecurity();
                open.SetAccessRuleProtection(false, false);
                new DirectoryInfo(app).SetAccessControl(open);
            }
            foreach (var path in Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories)) File.SetAttributes(path, File.GetAttributes(path).HasFlag(FileAttributes.Directory) ? FileAttributes.Directory : FileAttributes.Normal);
            Directory.Delete(root, true);
        }
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);

    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    static extern bool FreeLibrary(IntPtr module);

    static bool PosixDelete(string path) => GetVolumeInformationW(Path.GetPathRoot(Path.GetFullPath(path))!, null, 0, out _, out _, out var flags, null, 0) && (flags & 0x400) != 0;

    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    static extern bool GetVolumeInformationW(string root, System.Text.StringBuilder? name, int nameSize, out uint serial, out uint length, out uint flags, System.Text.StringBuilder? fileSystem, int fileSystemSize);

    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
}
