using System.Reflection;
using System.Text;
using RooIndustries.Optimizer;

static class SharedReadChecks
{
    public static void Run(Action<bool, string> check)
    {
        var capturing = Hook(typeof(FileCleanupEngine), "CapturingForTest");
        var leaseHeld = Hook(typeof(HostsControl), "LeaseHeldForTest");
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
            finally { capturing.SetValue(null, null); leaseHeld.SetValue(null, null); }
            Console.WriteLine((detail == "" ? "ORDER PASS " : "ORDER FAIL ") + name + (detail == "" ? "" : ": " + detail));
            outcomes.Add((detail == "", name));
        }
        (string File, string Review, string Journal) Reviewed(string label)
        {
            var folder = Path.Combine(root, label);
            Directory.CreateDirectory(folder);
            var file = Path.Combine(folder, "leftover.bin");
            File.WriteAllBytes(file, [1, 2, 3, 4]);
            var review = Path.Combine(root, label + "-review.json");
            OperationFiles.Write(review, new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [file], true));
            return (FileLease.NormalizePath(file), review, Path.Combine(root, label + "-journal.json"));
        }
        string Applied(FileCleanupJournal? journal, string file)
            => journal?.Status == "applied" && !File.Exists(file) ? "" : "apply=" + journal?.Status + " kept=" + File.Exists(file) + " error=" + journal?.Entries.FirstOrDefault(entry => entry.Error is not null)?.Error;
        (ControlAddress Address, TweakControlRead Before, System.Text.Json.JsonElement Desired) Hosts(string label)
        {
            var path = Path.Combine(root, label + "-hosts");
            File.WriteAllBytes(path, Encoding.ASCII.GetBytes("127.0.0.1 localhost\r\n# fixture"));
            var address = new ControlAddress("hosts", "fixture:" + path, "adobe-block");
            var before = HostsControl.Read(address);
            var claim = new ControlClaim("hosts", "on", before, before.Expand(ControlValues.From(new { enabled = true })), true);
            return (address, before, ControlComposition.Resolve(before, null, [], [claim]).Desired);
        }
        try
        {
            Order("A cleanup preview of a file whose reviewed delete handle is open captures it, and the apply still removes it", () =>
            {
                var (file, review, journal) = Reviewed("apply-first");
                var armed = false; var calls = 0;
                Exception? previewError = null;
                var engine = new FileCleanupEngine(() =>
                {
                    if (armed && ++calls == 2)
                        try { new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [file], true); }
                        catch (Exception error) { previewError = error; }
                    return authority;
                });
                armed = true;
                var result = engine.Apply(review, OperationFiles.HashFile(review), journal);
                return calls >= 2 && previewError is null ? Applied(result, file) : "preview=" + previewError?.Message + " " + Applied(result, file);
            });
            Order("A reviewed cleanup applied while another preview holds the same file open removes it", () =>
            {
                var (file, review, journal) = Reviewed("preview-first");
                FileCleanupJournal? result = null;
                capturing.SetValue(null, (Action<string>)(path =>
                {
                    if (!string.Equals(path, file, StringComparison.OrdinalIgnoreCase) || result is not null) return;
                    result = new FileCleanupEngine(() => authority).Apply(review, OperationFiles.HashFile(review), journal);
                }));
                try { new FileCleanupEngine(() => authority).Preview(authority.AppId, authority.ProviderIdentityHash, [file], true); }
                catch (Exception error) { Console.WriteLine("Preview after the delete: " + error.Message); }
                return Applied(result, file);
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
        }
        finally { Directory.Delete(root, true); }
        foreach (var (passed, name) in outcomes) check(passed, name);
        check(!Directory.Exists(root), "Shared-read fixtures leave no files, reviews or journals");
    }

    private static PropertyInfo Hook(Type type, string name) => type.GetProperty(name, BindingFlags.NonPublic | BindingFlags.Static)
        ?? throw new InvalidOperationException("Shared-read checks require GovernorTestHooks=true.");
}
