using System.Diagnostics;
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
            finally { capturing.SetValue(null, null); leaseHeld.SetValue(null, null); opened.SetValue(null, null); }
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
        (string Folder, string Session, string Id) Profiled(string label)
        {
            var folder = Path.Combine(root, label);
            var session = Directory.CreateDirectory(Path.Combine(folder, "session")).FullName;
            var id = Guid.NewGuid().ToString("N");
            File.WriteAllText(Path.Combine(folder, LaunchProfileMarker.Name), id);
            return (folder, session, id);
        }
        string Settings(string label, bool paused)
        {
            var path = Path.Combine(root, label, "governor.json");
            OperationFiles.Write(path, new GovernorSettings(1, paused));
            return path;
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
            Order("Pausing the governor while setup holds governor.json open saves the pause, and setup reads the earlier value", () =>
            {
                var path = Settings("setup-held", false);
                Exception? writeError = null;
                var read = SetupRead(path, () =>
                {
                    try { OperationFiles.Write(path, new GovernorSettings(1, true)); } catch (Exception error) { writeError = error; }
                });
                return read == "held paused=False" && writeError is null && OperationFiles.Read<GovernorSettings>(path).Paused ? ""
                    : "setup=" + read + " write=" + (writeError?.Message ?? "saved") + " paused=" + OperationFiles.Read<GovernorSettings>(path).Paused;
            });
            Order("Setup reading governor.json after the governor was paused reads the pause", () =>
            {
                var read = SetupRead(Settings("setup-after", true), () => { });
                return read == "held paused=True" ? "" : "setup=" + read;
            });
        }
        finally { Directory.Delete(root, true); }
        foreach (var (passed, name) in outcomes) check(passed, name);
        check(!Directory.Exists(root), "Shared-read fixtures leave no files, reviews or journals");
    }

    private static string SetupRead(string path, Action whileHeld)
    {
        var setup = RooIndustriesPowerShellText.Literal(Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts", "Invoke-GovernorSetup.ps1"));
        var text = "$ErrorActionPreference='Stop'\n$full=$true\n"
            + ". ([scriptblock]::Create([Management.Automation.Language.Parser]::ParseFile(" + setup + ",[ref]$null,[ref]$null).Find({param($a) "
            + "$a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Read-SetupCopy'},$true).Extent.Text))\n"
            + "$null=Set-PSBreakpoint -Variable reader -Mode Write -Action {[Console]::Out.WriteLine('held');$null=[Console]::In.ReadLine()}\n"
            + "[Console]::Out.WriteLine('paused='+(Read-SetupCopy " + RooIndustriesPowerShellText.Literal(path) + "|ConvertFrom-Json).paused)";
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"))
        {
            UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true,
            ArgumentList = { "-NoProfile", "-NonInteractive", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(text)) },
        };
        using var child = Process.Start(start) ?? throw new InvalidOperationException("Windows PowerShell did not start.");
        try
        {
            var held = "";
            while (true)
            {
                var reading = child.StandardOutput.ReadLineAsync();
                if (!reading.Wait(TimeSpan.FromSeconds(120))) return held + "no answer within 120 seconds";
                if (reading.Result is not { } line) return held + "exit " + (child.WaitForExit(30000) ? child.ExitCode : -1);
                if (line != "held") return held + line;
                held = "held ";
                whileHeld();
                child.StandardInput.WriteLine();
            }
        }
        finally
        {
            if (!child.HasExited) child.Kill();
            child.WaitForExit(30000);
        }
    }

    private static PropertyInfo Hook(Type type, string name) => type.GetProperty(name, BindingFlags.NonPublic | BindingFlags.Static)
        ?? throw new InvalidOperationException("Shared-read checks require GovernorTestHooks=true.");
}
