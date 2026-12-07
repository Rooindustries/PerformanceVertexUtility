using System.Reflection;
using System.Text;
using RooIndustries.Optimizer;
using RooIndustries.OptimizationSuite.Services;

static class SharedReadChecks
{
    public static void Run(Action<bool, string> check)
    {
        var capturing = Hook(typeof(FileCleanupEngine), "CapturingForTest");
        var leaseHeld = Hook(typeof(HostsControl), "LeaseHeldForTest");
        var opened = Hook(typeof(OperationFiles), "OpenedForTest");
        var posixDeclined = Hook(typeof(FileLease), "PosixDeclinedForTest");
        var root = TestFixtures.InheritingRoot("file-controls");
        var authority = new CleanupAuthority
        {
            AppId = "fixture:shared-reads", ProviderIdentityHash = new string('D', 64), Owner = OperationOwner.Current(),
            ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
        };
        var outcomes = new List<(bool Passed, string Name)>();
        void Order(string name, Func<string> run)
        {
            string detail;
            try { detail = run(); }
            catch (Exception error) { detail = "unexpected " + error.GetType().Name + ": " + error.Message; }
            finally { capturing.SetValue(null, null); leaseHeld.SetValue(null, null); opened.SetValue(null, null); posixDeclined.SetValue(null, false); }
            Console.WriteLine((detail == "" ? "ORDER PASS " : "ORDER FAIL ") + name + (detail == "" ? "" : ": " + detail));
            outcomes.Add((detail == "", name));
        }
        (string Folder, string File, string Review, string Journal) Reviewed(string label)
        {
            var folder = FileLease.NormalizePath(Path.Combine(root, label));
            Directory.CreateDirectory(folder);
            var file = Path.Combine(folder, "leftover.bin");
            File.WriteAllBytes(file, [1, 2, 3, 4]);
            var review = Path.Combine(root, label + "-review.json");
            OperationFiles.Write(review, new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [folder], true));
            return (folder, file, review, Path.Combine(root, label + "-journal.json"));
        }
        string Applied(string journalPath, string folder, string file)
        {
            var journal = File.Exists(journalPath) ? OperationFiles.Read<FileCleanupJournal>(journalPath) : null;
            return journal?.Status == "applied" && !File.Exists(file) && !Directory.Exists(folder) ? ""
                : "apply=" + journal?.Status + " file=" + File.Exists(file) + " folder=" + Directory.Exists(folder) + " error=" + journal?.Entries.FirstOrDefault(entry => entry.Error is not null)?.Error;
        }
        (ControlAddress Address, TweakControlRead Before, System.Text.Json.JsonElement Desired) Hosts(string label)
        {
            var path = Path.Combine(root, label + "-hosts");
            File.WriteAllBytes(path, Encoding.ASCII.GetBytes("127.0.0.1 localhost\r\n# fixture"));
            var address = new ControlAddress("hosts", "fixture:" + path, "adobe-block");
            var before = HostsControl.Read(address);
            var claim = new ControlClaim("hosts", "on", before, before.Expand(ControlValues.From(new { enabled = true })), true);
            return (address, before, ControlComposition.Resolve(before, null, [], [claim]).Desired);
        }
        (string Folder, string Session, string Id) Profiled(string label)
        {
            var folder = Path.Combine(root, label);
            var session = Directory.CreateDirectory(Path.Combine(folder, "session")).FullName;
            var id = Guid.NewGuid().ToString("N");
            File.WriteAllText(Path.Combine(folder, LaunchProfileMarker.Name), id);
            return (folder, session, id);
        }
        try
        {
            Order("A cleanup preview of a file whose reviewed delete handle is open captures it, and the apply still removes it", () =>
            {
                var (folder, file, review, journal) = Reviewed("apply-first");
                var armed = false; var calls = 0;
                Exception? previewError = null;
                var engine = new FileCleanupEngine(() =>
                {
                    if (armed && ++calls == 2)
                        try { new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [folder], true); }
                        catch (Exception error) { previewError = error; }
                    return authority;
                });
                armed = true;
                engine.Apply(review, OperationFiles.HashFile(review), journal);
                return calls >= 2 && previewError is null ? Applied(journal, folder, file) : "preview=" + previewError?.Message + " " + Applied(journal, folder, file);
            });
            Order("A reviewed cleanup applied while another preview holds a file in its folder open removes the file and the folder before the preview closes", () =>
            {
                var (folder, file, review, journal) = Reviewed("preview-first");
                string? held = null;
                capturing.SetValue(null, (Action<string>)(path =>
                {
                    if (!string.Equals(path, file, StringComparison.OrdinalIgnoreCase) || held is not null) return;
                    try { new FileCleanupEngine(() => authority).Apply(review, OperationFiles.HashFile(review), journal); held = Applied(journal, folder, file); }
                    catch (Exception error) { held = "apply threw " + error.Message; }
                }));
                try { new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [folder], true); }
                catch (Exception error) { Console.WriteLine("Preview after the delete: " + error.Message); }
                return held ?? "the preview never held the file";
            });
            Order("A delete left pending behind a held preview is not recorded deleted, and the held file, folder or nested file is the entry named", () =>
            {
                posixDeclined.SetValue(null, true);
                var failures = new List<string>();
                foreach (var (label, nested) in new[] { ("pending-file", ""), ("pending-folder", "empty"), ("pending-tree", Path.Combine("nested", "held.bin")) })
                {
                    var folder = FileLease.NormalizePath(Path.Combine(root, label));
                    Directory.CreateDirectory(folder);
                    var reviewed = label == "pending-file" ? Path.Combine(folder, "leftover.bin") : Path.Combine(folder, "target");
                    var heldPath = label == "pending-file" ? reviewed : Path.Combine(reviewed, nested);
                    if (label == "pending-file") File.WriteAllBytes(reviewed, [1, 2, 3]);
                    else if (label == "pending-folder") Directory.CreateDirectory(heldPath);
                    else { Directory.CreateDirectory(Path.GetDirectoryName(heldPath)!); File.WriteAllBytes(heldPath, [4, 5, 6]); }
                    var review = Path.Combine(root, label + "-review.json"); var journalPath = Path.Combine(root, label + "-journal.json");
                    OperationFiles.Write(review, new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [label == "pending-folder" ? heldPath : reviewed], true));
                    FileCleanupJournal? journal = null;
                    capturing.SetValue(null, (Action<string>)(path =>
                    {
                        if (!string.Equals(path, heldPath, StringComparison.OrdinalIgnoreCase) || journal is not null) return;
                        try { journal = new FileCleanupEngine(() => authority).Apply(review, OperationFiles.HashFile(review), journalPath); }
                        catch (Exception error) { failures.Add(label + " apply threw " + error.Message); }
                    }));
                    try { new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [label == "pending-folder" ? heldPath : reviewed], true); }
                    catch (Exception error) { Console.WriteLine("Preview after the delete: " + error.Message); }
                    capturing.SetValue(null, null);
                    var named = journal?.Entries.Where(entry => entry.Error is not null).Select(entry => entry.Original.Path).ToArray() ?? [];
                    var claimed = journal?.Entries.Where(entry => entry.Status == "deleted" && string.Equals(entry.Original.Path, heldPath, StringComparison.OrdinalIgnoreCase)).Any() ?? false;
                    if (journal is null) failures.Add(label + " the preview never held " + heldPath);
                    else if (journal.Status != "needsReconciliation" || claimed || named.Length != 1 || !string.Equals(named[0], heldPath, StringComparison.OrdinalIgnoreCase))
                        failures.Add(label + " apply=" + journal.Status + " heldDeleted=" + claimed + " named=" + string.Join("|", named));
                }
                return string.Join("; ", failures);
            });
            Order("A cleanup refused because a nested folder gained an entry after review names that folder", () =>
            {
                var folder = FileLease.NormalizePath(Path.Combine(root, "gained"));
                var nested = Path.Combine(folder, "nested");
                Directory.CreateDirectory(nested);
                File.WriteAllBytes(Path.Combine(nested, "reviewed.bin"), [7]);
                var review = Path.Combine(root, "gained-review.json"); var journalPath = Path.Combine(root, "gained-journal.json");
                OperationFiles.Write(review, new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [folder], true));
                File.WriteAllBytes(Path.Combine(nested, "unreviewed.bin"), [8]);
                var journal = new FileCleanupEngine(() => authority).Apply(review, OperationFiles.HashFile(review), journalPath);
                var named = journal.Entries.Where(entry => entry.Error is not null).Select(entry => entry.Original.Path).ToArray();
                return journal.Status == "needsReconciliation" && named.Length == 1 && string.Equals(named[0], nested, StringComparison.OrdinalIgnoreCase) && File.Exists(Path.Combine(nested, "reviewed.bin"))
                    ? "" : "apply=" + journal.Status + " named=" + string.Join("|", named);
            });
            Order("A hosts status read while the product writes the hosts file reads it, and the write completes", () =>
            {
                var (address, before, desired) = Hosts("write-first");
                Exception? readError = null; var read = false;
                leaseHeld.SetValue(null, (Action<bool>)(writing =>
                {
                    if (!writing) return;
                    leaseHeld.SetValue(null, null);
                    try { HostsControl.Read(address); read = true; } catch (Exception error) { readError = error; }
                }));
                HostsControl.Write(before, desired);
                return read && ControlValues.Equal(HostsControl.Read(address).Value, desired) ? "" : "read=" + (readError?.Message ?? "not reached");
            });
            Order("The product's hosts write during a held hosts status read completes", () =>
            {
                var (address, before, desired) = Hosts("read-first");
                Exception? writeError = null; var wrote = false;
                leaseHeld.SetValue(null, (Action<bool>)(writing =>
                {
                    if (writing) return;
                    leaseHeld.SetValue(null, null);
                    try { HostsControl.Write(before, desired); wrote = true; } catch (Exception error) { writeError = error; }
                }));
                HostsControl.Read(address);
                return wrote && ControlValues.Equal(HostsControl.Read(address).Value, desired) ? "" : "write=" + (writeError?.Message ?? "not reached");
            });
            Order("A hosts undo during a held hosts status read restores the earlier hosts file", () =>
            {
                var (address, before, desired) = Hosts("undo-held");
                HostsControl.Write(before, desired);
                Exception? undoError = null; var undone = false;
                leaseHeld.SetValue(null, (Action<bool>)(writing =>
                {
                    if (writing) return;
                    leaseHeld.SetValue(null, null);
                    try { HostsControl.Rollback(new ControlMutation(before, desired)); undone = true; } catch (Exception error) { undoError = error; }
                }));
                HostsControl.Read(address);
                return undone && ControlValues.Equal(HostsControl.Read(address).Value, before.Value) ? "" : "undo=" + (undoError?.Message ?? "not reached");
            });
            Order("Removing an old session folder while the session list holds its launch profile marker open removes the whole folder", () =>
            {
                var (folder, session, id) = Profiled("profile-held");
                var marker = Path.Combine(folder, LaunchProfileMarker.Name);
                Exception? deleteError = null; var held = false;
                opened.SetValue(null, (Action<string>)(path =>
                {
                    if (held || !string.Equals(path, marker, StringComparison.OrdinalIgnoreCase)) return;
                    held = true;
                    try { Directory.Delete(folder, true); } catch (Exception error) { deleteError = error; }
                }));
                var read = LaunchProfileMarker.Read(session);
                return held && deleteError is null && !Directory.Exists(folder) && read == id ? ""
                    : "held=" + held + " read=" + read + " kept=" + Directory.Exists(folder) + " delete=" + deleteError?.Message;
            });
            Order("A session folder removed before the session list reads its marker lists the session without a launch profile", () =>
            {
                var (folder, session, _) = Profiled("profile-gone");
                Directory.Delete(folder, true);
                var read = LaunchProfileMarker.Read(session);
                return read is null ? "" : "read=" + read;
            });
        }
        finally { Directory.Delete(root, true); }
        foreach (var (passed, name) in outcomes) check(passed, name);
        check(!Directory.Exists(root), "Shared-read fixtures leave no files, reviews or journals");
    }

    private static PropertyInfo Hook(Type type, string name) => type.GetProperty(name, BindingFlags.NonPublic | BindingFlags.Static)
        ?? throw new InvalidOperationException("Shared-read checks require GovernorTestHooks=true.");
}
