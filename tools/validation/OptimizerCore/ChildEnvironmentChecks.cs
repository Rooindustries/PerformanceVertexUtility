using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class ChildEnvironmentChecks
{
    public static readonly string[] InProcess = ["control-helper", "restart", "hibernation", "cleanup-temp-root", "data-folder-schtasks", "leftover-temp", "data-root-profile"];

    public static async Task Run(Action<bool, string> check, string scenario, string mode, string? directory)
    {
        string Required() => directory ?? throw new ArgumentException("This scenario needs a fixture or binaries directory.");
        switch (scenario)
        {
            case "control-helper": ControlHelper(check, mode); break;
            case "restart": Restart(check, mode); break;
            case "hibernation": Hibernation(check, mode); break;
            case "cleanup-temp-root": CleanupTempRoot(check, mode); break;
            case "data-folder-schtasks": DataFolderSchtasks(check, mode); break;
            case "leftover-temp": LeftoverTemp(check, mode); break;
            case "data-root-profile": DataRootProfile(check, mode); break;
            case "registry-hook": RegistryHook(check, mode); break;
            case "test-modules": TestModules(check); break;
            case "firmware-provider": FirmwareProvider(check, mode, Required()); break;
            case "firmware-extractor": await FirmwareExtractor(check, mode, Required()); break;
            case "host-script": HostScript(check, mode, Required()); break;
            case "host-watcher": Watcher(check, mode, Required(), false); break;
            case "session-host-watcher": Watcher(check, mode, Required(), true); break;
            default: throw new ArgumentException("Unknown child-environment scenario " + scenario);
        }
    }

    static string Temporary(string label) => Path.Combine(Path.GetTempPath(), "roo-industries-child-env-" + label + "-" + Guid.NewGuid().ToString("N"));

    static List<string> Verify(ChildEnv env, ChildObservation seen, string? image, IEnumerable<KeyValuePair<string, string?>>? product = null, params string[] tolerated)
    {
        var failures = env.Verify(seen, product ?? [], tolerated);
        if (image is not null && ChildEnv.ImageFailure(seen, image) is { } wrong) failures.Add(wrong);
        if (seen.ProcessId == Environment.ProcessId) failures.Add("the report came from the test process itself");
        return failures;
    }

    static List<string> VerifyFromPoisonedHost(ChildEnv env, ChildObservation seen, string? image, IEnumerable<KeyValuePair<string, string?>>? product = null, params string[] tolerated)
    {
        var failures = env.Verify(seen, product ?? [], true, tolerated);
        if (image is not null && ChildEnv.ImageFailure(seen, image) is { } wrong) failures.Add(wrong);
        if (seen.ProcessId == Environment.ProcessId) failures.Add("the report came from the test process itself");
        return failures;
    }

    static void ForRelease(ProcessStartInfo start)
    {
        if (!RuntimeEnvironment.Release) return;
        foreach (var name in start.Environment.Keys.Where(name => RuntimeEnvironment.ClearPrefixes.Any(prefix => name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))).ToArray()) start.Environment.Remove(name);
    }

    static void ControlHelper(Action<bool, string> check, string mode)
    {
        var address = new ControlAddress("filesystem", "ntfs", "last-access");
        var baseline = PowerShellControls.Read(address);
        var lastAccess = baseline.Value.GetInt32();
        check(lastAccess is >= 0 and <= 3, "The real file-system control reads the NTFS last-access mode without markers: " + lastAccess);
        ChildEnv.Run(check, mode, null, env =>
        {
            var real = PowerShellControls.Launcher;
            ChildObservation? seen = null;
            string? captureError = null;
            PowerShellControls.Launcher = request =>
            {
                var process = real(request);
                try { seen = ProcessEnvironmentReader.Read(process.Id); }
                catch (Exception error) when (error is Win32Exception or InvalidOperationException) { captureError = error.Message; }
                return process;
            };
            TweakControlRead? marked = null;
            string? readError = null;
            try { marked = PowerShellControls.Read(address); }
            catch (Exception error) { readError = error.Message; }
            finally { PowerShellControls.Launcher = real; }
            check(readError is null, "The real file-system control read still works while windir and SystemRoot point at a marker folder" + (readError is null ? "" : ": " + readError));
            check(seen is not null, "The live Windows control helper's environment could be read from outside" + (captureError is null ? "" : ": " + captureError));
            var request = Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(new { action = "read", address }, OperationFiles.Json));
            var failures = Verify(env, seen!, ChildEnv.PowerShell, [new("ROO_INDUSTRIES_CONTROL_REQUEST", request), new("ROO_INDUSTRIES_CONTROL_HELPER", null)]);
            if (seen!.Variables.TryGetValue("ROO_INDUSTRIES_CONTROL_HELPER", out var helper) && helper.Length < 1000) failures.Add("the control helper payload is only " + helper.Length + " characters");
            ChildEnv.Report(check, "Windows control helper child", env, seen, failures);
            check(marked is not null && marked.Value.GetRawText() == baseline.Value.GetRawText() && marked.Binding == baseline.Binding && marked.Identity == baseline.Identity,
                "A status read returns the same value, binding and identity with the markers set as without them (" + marked?.Value.GetRawText() + " vs " + baseline.Value.GetRawText() + ")");
        });
    }

    static void CleanupTempRoot(Action<bool, string> check, string mode)
    {
        var isProtected = typeof(FileCleanupEngine).GetMethod("IsProtectedPath", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new MissingMethodException("FileCleanupEngine.IsProtectedPath");
        var userTemp = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Temp");
        ChildEnv.Run(check, mode, null, env =>
        {
            check(!string.Equals(Path.GetTempPath().TrimEnd('\\'), userTemp, StringComparison.OrdinalIgnoreCase), "The test process temp folder points away from the user's temp folder, as the protected temp of a Host started by the app does");
            check((bool)isProtected.Invoke(null, [userTemp])!, "The user's temp folder stays a protected cleanup root while TEMP points at another folder");
            check((bool)isProtected.Invoke(null, [Path.GetTempPath().TrimEnd('\\')])!, "The folder TEMP points at is a protected cleanup root as well");
        });
    }

    static void DataFolderSchtasks(Action<bool, string> check, string mode)
    {
        var run = typeof(DataFolder).GetMethod("Schtasks", BindingFlags.NonPublic | BindingFlags.Static, [typeof(string[])]) ?? throw new MissingMethodException("DataFolder.Schtasks");
        ChildEnv.Run(check, mode, null, env =>
        {
            using var stop = new CancellationTokenSource();
            ChildObservation? seen = null;
            var watcher = Task.Run(() => Capture(stop.Token, "schtasks", observed => seen = observed));
            var completed = 0;
            try
            {
                for (; completed < 300 && seen is null; completed++)
                    run.Invoke(null, [new[] { "/Query", "/TN", "\\RooIndustriesNoSuchTask-" + Guid.NewGuid().ToString("N") }]);
            }
            finally { stop.Cancel(); watcher.Wait(); }
            check(completed > 0, "The data folder move's schtasks launch ran to completion while the markers were set (" + completed + " launches)");
            check(seen is not null, "A live schtasks child's environment could be read from outside");
            ChildEnv.Report(check, "Data folder schtasks child", env, seen!, Verify(env, seen!, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "schtasks.exe")));
        });
    }

    static void DataRootProfile(Action<bool, string> check, string mode)
    {
        var root = BrandCompatibility.LocalDataRoot;
        var local = Path.Combine(RuntimeEnvironment.Profile, "AppData", "Local");
        var marker = Temporary("profile");
        Directory.CreateDirectory(Path.Combine(marker, "profile", "AppData", "Local"));
        try
        {
            var cases = new (string Label, Dictionary<string, string> Environment)[]
            {
                ("USERPROFILE and LOCALAPPDATA pointing at an existing folder", new() { ["USERPROFILE"] = Path.Combine(marker, "profile"), ["LOCALAPPDATA"] = Path.Combine(marker, "profile", "AppData", "Local"), ["APPDATA"] = Path.Combine(marker, "roaming") }),
                ("USERPROFILE and LOCALAPPDATA pointing at a folder that does not exist", new() { ["USERPROFILE"] = Path.Combine(marker, "missing"), ["LOCALAPPDATA"] = Path.Combine(marker, "missing", "local"), ["APPDATA"] = Path.Combine(marker, "missing", "roaming") }),
                ("USERPROFILE, LOCALAPPDATA and APPDATA empty", new() { ["USERPROFILE"] = "", ["LOCALAPPDATA"] = "", ["APPDATA"] = "" }),
            };
            foreach (var (label, variables) in cases)
                foreach (var order in new[] { "resolve-first", "pin-first" })
                {
                    var (exit, output) = H.Child(["--child-data-root", order], variables);
                    var lines = output.Split('\n', StringSplitOptions.TrimEntries);
                    check(exit == 0 && lines.Contains("ROOT " + root), "A process with " + label + " resolves the real data folder (" + order + "): " + output.Replace("\n", " | "));
                    if (order == "pin-first") check(lines.Contains("LOCAL " + local), "After the app pins the profile, the known-folder lookup agrees with the real profile (" + label + ")");
                }
        }
        finally { Directory.Delete(marker, true); }
        check(!Directory.Exists(marker), "The data root scenario leaves no folder behind");
    }

    static void LeftoverTemp(Action<bool, string> check, string mode)
    {
        var name = "roo-industries-leftover-" + Guid.NewGuid().ToString("N");
        var realTemp = Path.Combine(RuntimeEnvironment.LocalAppData, "Temp");
        var folder = Path.Combine(realTemp, name);
        var keyPath = "Software\\RooIndustriesLeftoverTemp-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(folder);
        try
        {
            using (var key = Registry.CurrentUser.CreateSubKey(keyPath))
            {
                key.SetValue("Referencing", "%TEMP%\\" + name + "\\program.exe", RegistryValueKind.ExpandString);
                key.SetValue("Absolute", folder + "\\data", RegistryValueKind.String);
            }
            ChildEnv.Run(check, mode, null, env =>
            {
                var profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                var scope = new RegistryAddress("CurrentUser", "Registry64", keyPath, "key", null);
                var inventoryName = "Roo Industries Leftover Temp Fixture " + Guid.NewGuid().ToString("N");
                var uninstallKey = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\RooIndustriesLeftoverTemp-" + Guid.NewGuid().ToString("N");
                try
                {
                    using (var registration = Registry.CurrentUser.CreateSubKey(uninstallKey))
                    {
                        registration.SetValue("DisplayName", inventoryName);
                        registration.SetValue("InstallLocation", "%TEMP%\\" + name, RegistryValueKind.ExpandString);
                    }
                    var inventory = new ProcessStartInfo(ChildEnv.PowerShell) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
                    RuntimeEnvironment.Apply(inventory);
                    foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts", "Get-InstalledAppInventory.ps1") }) inventory.ArgumentList.Add(argument);
                    using var listing = RooIndustriesJobChild.Start(inventory);
                    listing.Finish(300000, "The installed app inventory");
                    if (listing.ExitCode != 0) throw new InvalidOperationException("The installed app inventory failed: " + listing.Output + listing.Error);
                    var found = JsonDocument.Parse(listing.Output).RootElement.GetProperty("apps").EnumerateArray().FirstOrDefault(app => app.GetProperty("displayName").GetString() == inventoryName);
                    check(found.ValueKind == JsonValueKind.Object && string.Equals(found.GetProperty("installLocation").GetString(), folder, StringComparison.OrdinalIgnoreCase), "The installed app inventory reports an install location of %TEMP%\\name as the user's real temp folder, not the protected temp of the script (" + (found.ValueKind == JsonValueKind.Object ? found.GetProperty("installLocation").GetString() : "app not found: " + listing.Error) + ")");
                }
                finally { Registry.CurrentUser.DeleteSubKeyTree(uninstallKey, false); }
                foreach (var (label, install, wanted) in new[] { ("an absolute install location and a registry value that names %TEMP%", folder, "Referencing"), ("an install location that names %TEMP% and an absolute registry value", "%TEMP%\\" + name, "Absolute") })
                {
                    var app = new CleanupApplication { AppId = "leftover-temp", DisplayName = "Roo Industries Leftover Temp Fixture", Publisher = null, InstallLocation = install, PackageFamilyName = null };
                    var result = new LeftoverDiscovery(app, []).Scan(CancellationToken.None, [], [scope]);
                    var values = result.Candidates.Where(candidate => candidate.Kind == "registryValue").Select(candidate => candidate.Registry!.ValueName).ToArray();
                    check(values.Contains(wanted), "A leftover under the user's real temp folder is discovered for " + label + " (found: " + string.Join(", ", values) + ")");
                }
                var expected = string.Join("|", Path.Combine(profile, "AppData", "Roaming"), Path.Combine(profile, "AppData", "Local"), profile, env.Values["ProgramData"], realTemp, realTemp, env.Windows, env.Windows, "%UNDEFINED_ROO_INDUSTRIES_VARIABLE%");
                var expanded = RuntimeEnvironment.ExpandUserVariables("%APPDATA%|%LOCALAPPDATA%|%USERPROFILE%|%ProgramData%|%TEMP%|%TMP%|%SystemRoot%|%windir%|%UNDEFINED_ROO_INDUSTRIES_VARIABLE%");
                check(expanded == expected, "Uninstall data expands user-profile variables against the real user's folders, not the process block: " + expanded);
                check(!string.Equals(Path.GetTempPath().TrimEnd('\\'), realTemp, StringComparison.OrdinalIgnoreCase), "The process TEMP points away from the user's real temp folder, as in a Host the app started");
                var script = Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts", "BrandCompatibility.Common.ps1");
                var shell = new ProcessStartInfo(ChildEnv.PowerShell) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
                RuntimeEnvironment.Apply(shell);
                foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", ". " + RooIndustriesPowerShellText.Literal(script) + "; Expand-RooIndustriesUserVariables '%TEMP%\\x|%tmp%\\y|%LOCALAPPDATA%\\z'" }) shell.ArgumentList.Add(argument);
                using (var child = RooIndustriesJobChild.Start(shell))
                {
                    child.Finish(120000, "The variable expansion script");
                    if (child.ExitCode != 0) throw new InvalidOperationException("The variable expansion script failed: " + child.Output + child.Error);
                    var (answer, problem) = (child.Output.Trim(), child.Error.Trim());
                    check(answer == string.Join("|", Path.Combine(realTemp, "x"), Path.Combine(realTemp, "y"), Path.Combine(profile, "AppData", "Local", "z")), "A script the Host starts expands %TEMP% and %TMP% in uninstall data to the user's real temp folder, not its own protected temp: " + answer + " " + problem);
                }
            });
        }
        finally
        {
            Registry.CurrentUser.DeleteSubKeyTree(keyPath, false);
            Directory.Delete(folder, true);
        }
        check(!Directory.Exists(folder), "The leftover scenario leaves no folder behind");
    }

    static void Restart(Action<bool, string> check, string mode)
    {
        var root = Temporary("restart");
        Directory.CreateDirectory(root);
        try
        {
            var dump = Path.Combine(root, "restart-env.txt");
            ChildEnv.Run(check, mode, null, env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                SystemRestart.Run(new RestartCommand(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe"), ["/d", "/c", "set", ">", dump], false));
                var seen = ChildEnv.ReadDump(dump, started, "cmd.exe set output");
                ChildEnv.Report(check, "System restart command child", env, seen, Verify(env, seen, null, null, "PROMPT"));
            });
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The restart scenario leaves no files behind");
    }

    static void Hibernation(Action<bool, string> check, string mode)
    {
        var run = typeof(HibernationControl).GetMethod("Run", BindingFlags.NonPublic | BindingFlags.Static, [typeof(string[])]) ?? throw new MissingMethodException("HibernationControl.Run");
        ChildEnv.Run(check, mode, null, env =>
        {
            using var stop = new CancellationTokenSource();
            ChildObservation? seen = null;
            var watcher = Task.Run(() => Capture(stop.Token, "powercfg", observed => seen = observed));
            var completed = 0;
            try
            {
                for (; completed < 60 && seen is null; completed++)
                {
                    try { run.Invoke(null, [new[] { "/list" }]); }
                    catch (TargetInvocationException error) { throw new InvalidOperationException("powercfg did not run with the markers set: " + error.InnerException?.Message, error); }
                }
            }
            finally { stop.Cancel(); watcher.Wait(); }
            check(completed > 0, "The real powercfg launch ran to completion with exit code 0 while the markers were set (" + completed + " launches)");
            check(seen is not null, "A live powercfg child's environment could be read from outside");
            ChildEnv.Report(check, "Hibernation powercfg child", env, seen!, Verify(env, seen!, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "powercfg.exe")));
        });
    }

    static void RegistryHook(Action<bool, string> check, string mode)
    {
        var flag = Temporary("hang") + ".flag";
        File.WriteAllText(flag, "");
        var overrides = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_FEATURE_HANG"] = flag };
        try
        {
            ChildEnv.Run(check, mode, overrides, env =>
            {
                var read = new RegistryTweakStore().ReadControlsAsync([new ControlAddress("windows-features", "NetFx3", "enabled")]);
                ChildObservation? seen = null;
                using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(10));
                Capture(stop.Token, "PING", observed => seen = observed);
                try
                {
                    check(!read.IsCompleted, "The test hook held the feature read open (build the validation project with -p:RooIndustriesTestHooks=true)");
                    check(seen is not null, "The hook's long-lived ping child's environment could be read from outside");
                    ChildEnv.Report(check, "Registry test-hook child", env, seen!, Verify(env, seen!, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "PING.EXE")));
                }
                finally
                {
                    foreach (var process in Process.GetProcessesByName("PING"))
                        using (process)
                            if (ProcessEnvironmentReader.ParentOf(process.Id) == Environment.ProcessId) process.Kill();
                }
            });
        }
        finally { File.Delete(flag); }
    }

    static void TestModules(Action<bool, string> check)
    {
        var root = Temporary("test-modules");
        var module = Path.Combine(root, "O\u2019Neil caf\u00e9", "RooIndustriesFixtureCim.psm1");
        var marker = Path.Combine(RuntimeEnvironment.ChildEnvironment()["USERPROFILE"], "roo-industries-injected-" + Guid.NewGuid().ToString("N"));
        var modulePath = "x\u2019; New-Item -ItemType File -Path $HOME -Name " + Path.GetFileName(marker) + "; \u2019";
        Directory.CreateDirectory(Path.GetDirectoryName(module)!);
        File.WriteAllText(module, "function Get-CimInstance { param([string]$ClassName) [pscustomobject]@{UUID='5f0c7b8e-8d0a-4c55-9a43-0d5c1c6b2f11';" +
            "Manufacturer='Board';Product='Fixture';Version=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($env:PSModulePath));" +
            "SMBIOSBIOSVersion='1';ReleaseDate=[datetime]::UtcNow;LastBootUpTime=[datetime]::UtcNow} }\n");
        var saved = new[] { "ROO_INDUSTRIES_TEST_MODULES", "ROO_INDUSTRIES_TEST_MODULE_PATH" }.ToDictionary(name => name, Environment.GetEnvironmentVariable);
        try
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_MODULES", "Microsoft.PowerShell.Management;Microsoft.PowerShell.Utility;" + module);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_MODULE_PATH", modulePath);
            var identity = ScewinProvider.CurrentIdentity();
            check(!File.Exists(marker), "A module path with a typographic apostrophe runs no command in the PowerShell prelude");
            check(identity.Board == "Board Fixture " + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(modulePath)),
                "The prelude imports a module from a folder named with a typographic apostrophe and sets the module path byte for byte (build with -p:RooIndustriesTestHooks=true): " + identity.Board);
        }
        finally
        {
            foreach (var (name, value) in saved) Environment.SetEnvironmentVariable(name, value);
            Directory.Delete(root, true);
            File.Delete(marker);
        }
        check(!Directory.Exists(root), "The test module scenario leaves no files behind");
    }

    static void Capture(CancellationToken stop, string name, Action<ChildObservation> found)
    {
        while (!stop.IsCancellationRequested)
            foreach (var process in Process.GetProcessesByName(name))
                using (process)
                {
                    if (ProcessEnvironmentReader.ParentOf(process.Id) != Environment.ProcessId) continue;
                    try { found(ProcessEnvironmentReader.Read(process.Id)); return; }
                    catch (Exception error) when (error is Win32Exception or InvalidOperationException) { }
                }
    }

    static void FirmwareProvider(Action<bool, string> check, string mode, string fixture)
    {
        var root = Temporary("firmware");
        try
        {
            var selected = Path.Combine(root, "O\u2019Neil caf\u00e9");
            Directory.CreateDirectory(selected);
            foreach (var file in Directory.GetFiles(fixture)) File.Copy(file, Path.Combine(selected, Path.GetFileName(file)));
            var marker = Path.Combine(RuntimeEnvironment.ChildEnvironment()["USERPROFILE"], "roo-industries-injected-" + Guid.NewGuid().ToString("N"));
            var crafted = "x\u2019; New-Item -ItemType File -Path $HOME -Name " + Path.GetFileName(marker) + "; \u2019.dll";
            File.WriteAllText(Path.Combine(selected, crafted), "fixture");
            var components = Enumerable.Range(1, 200).Select(index => "O\u2019Neil caf\u00e9 vendor component " + index.ToString("D3") + ".dll").ToArray();
            foreach (var component in components) File.WriteAllText(Path.Combine(selected, component), "fixture");
            try
            {
                var inspected = ScewinProvider.Inspect(selected);
                check(!File.Exists(marker), "A package file named with a typographic apostrophe runs no command during the signature check");
                check(inspected.Files.Select(file => file.Name).Order(StringComparer.Ordinal).SequenceEqual(components.Append("SCEWIN64.exe").Append(crafted).Order(StringComparer.Ordinal)),
                    "The signature check reads all " + (components.Length + 2) + " package files byte for byte from a folder named with a typographic apostrophe: " + string.Join(" | ", inspected.Files.Select(file => file.Name).Take(5)));
            }
            finally { File.Delete(marker); }
            var package = ScewinProvider.Inspect(fixture);
            var directory = ScewinProvider.SetUp(fixture, package, Path.Combine(root, "packages"));
            File.WriteAllText(Path.Combine(directory, "fixture-authority.txt"), "roo-industries-firmware-cli-fixture/v1");
            var provider = new ScewinProvider(directory);
            var identity = provider.ReadIdentity();
            check(!string.IsNullOrWhiteSpace(identity.Board) && !string.IsNullOrWhiteSpace(identity.Bios), "The provider reads motherboard and BIOS identity without markers");
            var report = Path.Combine(directory, "env-report.txt");
            ChildEnv.Run(check, mode, null, env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                provider.Export(directory);
                var seen = ChildEnv.ReadDump(report, started, "the SCEWIN fixture's own report");
                ChildEnv.Report(check, "SCEWIN provider child", env, seen, Verify(env, seen, Path.Combine(directory, "SCEWIN64.exe")));
                var marked = provider.ReadIdentity();
                check(marked.Board == identity.Board && marked.Bios == identity.Bios, "The provider's PowerShell identity read returns the same board and BIOS with the markers set");
            });
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The firmware provider scenario leaves no files behind");
    }

    static async Task FirmwareExtractor(Action<bool, string> check, string mode, string fixture)
    {
        var root = Temporary("extractor");
        Directory.CreateDirectory(Path.Combine(root, "tools"));
        try
        {
            var extractor = Path.Combine(root, "tools", "innoextract.exe");
            File.Copy(Path.Combine(fixture, "EnvironmentReporter.exe"), extractor);
            var installer = Path.Combine(root, "installer.exe");
            File.WriteAllText(installer, "not an installer");
            var method = typeof(ScewinSetup).GetMethod("ExtractInstallerAsync", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new MissingMethodException("ScewinSetup.ExtractInstallerAsync");
            await ChildEnv.RunAsync(check, mode, null, async env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                await (Task)method.Invoke(null, [extractor, installer, Path.Combine(root, "out"), "app/Lib", CancellationToken.None])!;
                var seen = ChildEnv.ReadDump(Path.Combine(root, "tools", "env-report.txt"), started, "the extractor fixture's own report");
                ChildEnv.Report(check, "SCEWIN package extractor child", env, seen, Verify(env, seen, extractor));
            });
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "The extractor scenario leaves no files behind");
    }

    static void HostScript(Action<bool, string> check, string mode, string hostDirectory)
    {
        string? NameRefusal(string name)
        {
            try { RuntimeEnvironment.PowerShellScript(new ProcessStartInfo(), "fixture.ps1", [(name, "value")]); return null; }
            catch (InvalidDataException error) { return error.Message; }
        }
        check(NameRefusal("-AppId\n") == "Invalid PowerShell parameter name." && NameRefusal("-ReviewSha256") is null, "A parameter name with a trailing line break is refused and a name with digits is accepted");
        var root = Temporary("host-script");
        var fixture = Path.Combine(root, "O\u2019Neil caf\u00e9");
        var marker = Path.Combine(RuntimeEnvironment.ChildEnvironment()["USERPROFILE"], "roo-industries-injected-" + Guid.NewGuid().ToString("N"));
        var appId = "x\u2019; New-Item -ItemType File -Path $HOME -Name " + Path.GetFileName(marker) + "; \u2019";
        var queue = Path.Combine(fixture, "removal journal.json");
        var values = Path.Combine(fixture, "backend", "scripts", "values.txt");
        Directory.CreateDirectory(Path.Combine(fixture, "backend", "profiles"));
        Directory.CreateDirectory(Path.Combine(fixture, "backend", "scripts"));
        try
        {
            File.Copy(Path.Combine(ChildEnv.RepoRoot(), "backend", "profiles", "protected-processes.json"), Path.Combine(fixture, "backend", "profiles", "protected-processes.json"));
            var installed = Path.Combine(fixture, "backend", "bin", "optimizer");
            foreach (var file in Directory.EnumerateFiles(hostDirectory, "*", SearchOption.AllDirectories))
            {
                var target = Path.Combine(installed, Path.GetRelativePath(hostDirectory, file));
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                File.Copy(file, target);
            }
            hostDirectory = installed;
            var owner = OperationOwner.Current();
            var answer = JsonSerializer.Serialize(new CleanupAuthority { AppId = appId, ProviderIdentityHash = "fixture-hash", Owner = owner, ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true }, OperationFiles.Json);
            var script = Path.Combine(fixture, "backend", "scripts", "Get-CleanupAuthority.ps1");
            File.WriteAllText(script, "param([string]$QueueJournalPath,[string]$AppId)\n" + ChildEnv.DumpScript("(Join-Path $PSScriptRoot 'env-Get-CleanupAuthority.txt')") +
                "[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'values.txt'),($QueueJournalPath+[char]10+$AppId),[Text.UTF8Encoding]::new($false))\n" +
                "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(answer)) + "'))\n");
            var request = Path.Combine(root, "request.json");
            File.WriteAllText(request, JsonSerializer.Serialize(new { schemaVersion = 1, repoRoot = fixture, queueJournalPath = queue, appId }));
            ChildEnv.Run(check, mode, null, env =>
            {
                var started = DateTime.UtcNow.AddSeconds(-1);
                var start = new ProcessStartInfo(ChildEnv.DotNetMuxer()) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
                ForRelease(start);
                foreach (var argument in new[] { Path.Combine(hostDirectory, "Optimizer.Host.dll"), "cleanup-authority", "-" }) start.ArgumentList.Add(argument);
                using var host = RooIndustriesJobChild.Start(start);
                host.Input.Write(File.ReadAllText(request));
                host.Input.Close();
                host.Finish(120000, "The published Host");
                var text = host.Output;
                check(host.ExitCode == 0 && JsonDocument.Parse(text).RootElement.GetProperty("data").GetProperty("appId").GetString() == appId, "The real Host accepted the provider script's answer through its RunScript path: " + text.Trim() + host.Error.Trim());
                check(!File.Exists(marker), "A value with a typographic apostrophe runs no command through the Host's RunScript path");
                check(File.ReadAllText(values) == queue + "\n" + appId, "The Host's RunScript path delivers the script path and every value byte for byte from a folder named with a typographic apostrophe");
                var seen = ChildEnv.ReadDump(Path.Combine(fixture, "backend", "scripts", "env-Get-CleanupAuthority.txt"), started, "the provider script's own report");
                ChildEnv.Report(check, "Host RunScript child", env, seen, VerifyFromPoisonedHost(env, seen, ChildEnv.PowerShell, null, ChildEnv.PowerShellAdds));
                foreach (var (label, unsafeId) in new[] { ("a NUL character", "fixture\0" + appId), ("40,000 characters", new string('x', 40000)) })
                {
                    File.Delete(values);
                    var unsafeStart = new ProcessStartInfo(ChildEnv.DotNetMuxer()) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
                    ForRelease(unsafeStart);
                    foreach (var argument in new[] { Path.Combine(hostDirectory, "Optimizer.Host.dll"), "cleanup-authority", "-" }) unsafeStart.ArgumentList.Add(argument);
                    using var refused = RooIndustriesJobChild.Start(unsafeStart);
                    refused.Input.Write(JsonSerializer.Serialize(new { schemaVersion = 1, repoRoot = fixture, queueJournalPath = queue, appId = unsafeId }));
                    refused.Input.Close();
                    refused.Finish(120000, "The published Host");
                    var reply = refused.Output.Trim();
                    check(refused.ExitCode != 0 && reply.Contains("A value for the PowerShell helper contains a NUL character or is longer than one Windows environment variable can hold.", StringComparison.Ordinal) && !File.Exists(values) && !File.Exists(marker),
                        "The Host refuses an app ID with " + label + " before its PowerShell helper starts: " + (reply.Length > 300 ? reply[..300] : reply));
                }
            });
        }
        finally { Directory.Delete(root, true); File.Delete(marker); }
        check(!Directory.Exists(root), "The Host script scenario leaves no files behind");
    }

    static void Watcher(Action<bool, string> check, string mode, string binaries, bool sessionHost)
    {
        var kind = sessionHost ? "SessionHost" : "Host";
        var root = Temporary("watcher");
        var operations = Path.Combine(root, "operations");
        Process? launcher = null;
        RooIndustriesJobChild? runner = null;
        Directory.CreateDirectory(root);
        try
        {
            OperationsFolder.Secure(operations);
            OperationsFolder.Ensure(operations);
            var session = Path.Combine(operations, "session-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(session);
            var game = Path.Combine(root, "EnvGame.exe");
            File.Copy(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "whoami.exe"), game);
            var probe = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
            probe.ArgumentList.Add("--probe");
            launcher = Process.Start(probe)!;
            var preview = new ProtectedSessions(_ => false).Preview(launcher.Id, game, new() { ["priorityBoost"] = JsonSerializer.SerializeToElement(true) }, true);
            var previewPath = Path.Combine(operations, "preview.json");
            OperationFiles.Write(previewPath, preview);
            var install = Path.GetFullPath(Path.Combine(binaries, sessionHost ? @"..\..\..\.." : @"..\..\.."));
            Directory.CreateDirectory(Path.Combine(install, "backend", "profiles"));
            File.Copy(Path.Combine(ChildEnv.RepoRoot(), "backend", "profiles", "protected-processes.json"), Path.Combine(install, "backend", "profiles", "protected-processes.json"), true);
            var requestPath = Path.Combine(operations, "request.json");
            var common = new Dictionary<string, object?> { ["schemaVersion"] = 1, ["repoRoot"] = install + "\\", ["sessionRoot"] = session, ["confirm"] = true, ["previewPath"] = previewPath, ["reviewHash"] = OperationFiles.HashFile(previewPath) };
            OperationFiles.Write(requestPath, common);
            var other = Path.Combine(root, "other");
            Directory.CreateDirectory(Path.Combine(other, "backend", "profiles"));
            File.WriteAllText(Path.Combine(other, "backend", "profiles", "protected-processes.json"), "{\"protectedProcesses\":[]}");
            var otherSession = Path.Combine(operations, "session-other");
            Directory.CreateDirectory(otherSession);
            var otherRequest = Path.Combine(operations, "other-request.json");
            OperationFiles.Write(otherRequest, new { schemaVersion = 1, repoRoot = other, sessionRoot = otherSession, confirm = true });
            const string otherRoot = "The request names a folder other than this helper's installation folder.";
            RooIndustriesJobChild Start(string action, string request, string? backend = null)
            {
                var start = new ProcessStartInfo(sessionHost ? Path.Combine(binaries, "RooIndustries.SessionHost.exe") : ChildEnv.DotNetMuxer()) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
                ForRelease(start);
                if (!sessionHost) start.ArgumentList.Add(Path.Combine(binaries, "Optimizer.Host.dll"));
                start.ArgumentList.Add(action);
                start.ArgumentList.Add(request);
                if (backend is not null) start.ArgumentList.Add(backend);
                var child = RooIndustriesJobChild.Start(start);
                child.Finish(120000, "The " + kind);
                return child;
            }
            void Case(string name, Action body)
            {
                try { body(); }
                catch (Exception error) { check(false, name + ": " + error.Message); }
            }
            string Note(string path) => File.Exists(path) ? File.ReadAllText(path) : "no " + Path.GetFileName(path);
            int Tool(string name, params string[] arguments)
            {
                var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, name)) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
                foreach (var argument in arguments) start.ArgumentList.Add(argument);
                using var process = Process.Start(start)!;
                process.StandardOutput.ReadToEnd(); process.StandardError.ReadToEnd();
                process.WaitForExit();
                return process.ExitCode;
            }
            using (var otherRun = Start(sessionHost ? "run" : "protected-session-run", otherRequest))
            {
                var refusedOther = otherRun.ExitCode != 0 && (otherRun.Output + otherRun.Error).Contains(otherRoot, StringComparison.Ordinal);
                check(RuntimeEnvironment.Release ? refusedOther : !refusedOther, "An " + (RuntimeEnvironment.Release ? "installed " + kind + " refuses" : "unreleased " + kind + " still accepts") + " a session request that names another folder: " + otherRun.Output.Trim() + otherRun.Error.Trim());
            }
            if (RuntimeEnvironment.Release)
            {
                Case("An installed " + kind + " watcher refuses a request that names another folder", () =>
                {
                    var watchSession = Path.Combine(operations, "session-watch-other");
                    Directory.CreateDirectory(watchSession);
                    var watchRequest = Path.Combine(watchSession, "watch-request.json");
                    OperationFiles.Write(watchRequest, new { schemaVersion = 1, repoRoot = other, sessionRoot = watchSession, operationId = "fixture", confirm = true });
                    using var refused = Start(sessionHost ? "watch" : "protected-session-watch", watchRequest);
                    var note = Note(Path.Combine(watchSession, "watch-error.json"));
                    check(refused.ExitCode != 0 && note.Contains(otherRoot, StringComparison.Ordinal) && !File.Exists(Path.Combine(watchSession, "watch.json")) && !File.Exists(Path.Combine(watchSession, "session.json")), "An installed " + kind + " watcher refuses a request that names another folder and tells its starter why: exit " + refused.ExitCode + ", " + note);
                });
            }
            if (RuntimeEnvironment.Release && sessionHost)
            {
                Case("An installed SessionHost keeps the start task when it refuses another folder", () =>
                {
                    var taskSession = Path.Combine(operations, "session-scheduled-other");
                    Directory.CreateDirectory(taskSession);
                    var workerRequest = Path.Combine(taskSession, "worker-request.json");
                    OperationFiles.Write(workerRequest, new { schemaVersion = 1, repoRoot = other, sessionRoot = taskSession, confirm = true });
                    var task = ProtectedSessions.StartTaskName(taskSession);
                    check(Tool("schtasks.exe", "/Create", "/TN", task, "/TR", Path.Combine(Environment.SystemDirectory, "whoami.exe"), "/SC", "ONLOGON", "/F") == 0, "The disposable start task was registered");
                    try
                    {
                        using var refused = Start("run", workerRequest);
                        check(refused.ExitCode != 0 && ScheduledTasks.Registered(task) == true, "An installed SessionHost keeps the start task when it refuses another folder: exit " + refused.ExitCode + ", task " + (ScheduledTasks.Registered(task) == true ? "kept" : "gone"));
                        var note = Note(Path.Combine(taskSession, "worker-error.json"));
                        check(note.Contains(otherRoot, StringComparison.Ordinal), "An installed SessionHost tells the session starter why it refused another folder: " + note);
                    }
                    finally { Tool("schtasks.exe", "/Delete", "/TN", task, "/F"); }
                });
                Case("An installed SessionHost recovers no request before it accepts it", () =>
                {
                    var recoverSession = Path.Combine(operations, "session-recover-other");
                    Directory.CreateDirectory(recoverSession);
                    var missing = Path.Combine(recoverSession, "worker-request.json");
                    var temporary = Path.Combine(recoverSession, OperationFiles.TemporaryPrefix(missing) + "0123abcd.tmp");
                    File.WriteAllText(temporary, JsonSerializer.Serialize(new { schemaVersion = 1, repoRoot = other, sessionRoot = recoverSession, confirm = true }, OperationFiles.Json));
                    File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddDays(-1));
                    using var refused = Start("run", missing);
                    var note = Note(Path.Combine(recoverSession, "worker-error.json"));
                    check(refused.ExitCode != 0 && File.Exists(temporary) && !File.Exists(missing) && note.Contains(nameof(FileNotFoundException), StringComparison.Ordinal), "An installed SessionHost recovers no request before it accepts it: exit " + refused.ExitCode + ", temporary " + (File.Exists(temporary) ? "kept" : "gone") + ", request " + (File.Exists(missing) ? "published" : "absent") + ", " + note);
                });
            }
            if (RuntimeEnvironment.Release)
            {
                Case("An installed " + kind + " refuses a request file other users can change", () =>
                {
                    var sharedSession = Path.Combine(operations, "session-shared");
                    Directory.CreateDirectory(sharedSession);
                    var sharedRequest = Path.Combine(sharedSession, sessionHost ? "worker-request.json" : "watch-request.json");
                    OperationFiles.Write(sharedRequest, new { schemaVersion = 1, repoRoot = install, sessionRoot = sharedSession, operationId = "fixture", confirm = true });
                    check(Tool("icacls.exe", sharedRequest, "/grant", "*S-1-5-32-545:(M)", "/q") == 0, "The shared request fixture lets other users change it");
                    var task = ProtectedSessions.StartTaskName(sharedSession);
                    if (sessionHost) check(Tool("schtasks.exe", "/Create", "/TN", task, "/TR", Path.Combine(Environment.SystemDirectory, "whoami.exe"), "/SC", "ONLOGON", "/F") == 0, "The disposable start task was registered");
                    try
                    {
                        using var refused = Start(sessionHost ? "run" : "protected-session-watch", sharedRequest);
                        var note = Note(Path.Combine(sharedSession, sessionHost ? "worker-error.json" : "watch-error.json"));
                        var kept = !sessionHost || ScheduledTasks.Registered(task) == true;
                        check(refused.ExitCode != 0 && note.Contains("The request file is a link or someone other than an administrator can change it, so it is not used.", StringComparison.Ordinal) && kept, "An installed " + kind + " refuses a request file other users can change and tells its starter why: exit " + refused.ExitCode + ", task " + (kept ? "kept" : "gone") + ", " + note);
                    }
                    finally { if (sessionHost) Tool("schtasks.exe", "/Delete", "/TN", task, "/F"); }
                });
            }
            if (RuntimeEnvironment.Release && !sessionHost)
            {
                Case("An installed Host refuses a fixture path or another backend in a session file before it leases the folder", () =>
                {
                    var fixtureStore = Path.Combine(root, "fixture-store.json");
                    var fixtureRequest = Path.Combine(operations, "fixture-request.json");
                    OperationFiles.Write(fixtureRequest, new { schemaVersion = 1, repoRoot = install, sessionRoot = session, confirm = true, fixturePath = fixtureStore });
                    using var holder = NativeFiles.OpenDirectory(operations, forDelete: true);
                    var leased = false;
                    try { using (OperationsFolder.Lease(operations)) leased = true; }
                    catch (IOException) { }
                    check(!leased, "Holding the operations folder stops a lease on it");
                    using (var fixtureRun = Start("protected-session-run", fixtureRequest))
                        check(fixtureRun.ExitCode != 0 && fixtureRun.Output.Contains("An installed helper does not use test fixture files.", StringComparison.Ordinal) && !File.Exists(fixtureStore), "An installed Host refuses a fixture path in a session file before it leases the folder: " + fixtureRun.Output.Trim() + fixtureRun.Error.Trim());
                    using (var thirdRun = Start("protected-session-run", requestPath, other))
                        check(thirdRun.ExitCode != 0 && thirdRun.Output.Contains(otherRoot, StringComparison.Ordinal), "An installed Host refuses another selected backend for a session file before it leases the folder: " + thirdRun.Output.Trim() + thirdRun.Error.Trim());
                });
            }
            if (!sessionHost)
            {
                Case("A session start shows the reason its recovery watcher stopped", () =>
                {
                    var starterSession = Path.Combine(operations, "session-starter");
                    Directory.CreateDirectory(starterSession);
                    var starterPreview = Path.Combine(operations, "starter-preview.json");
                    OperationFiles.Write(starterPreview, new ProtectedSessions(_ => false).Preview(launcher!.Id, game, new() { ["priorityBoost"] = JsonSerializer.SerializeToElement(true) }, true));
                    var stopped = new ProtectedSessions(_ => false).Run(starterPreview, OperationFiles.HashFile(starterPreview), starterSession, (directory, _) => OperationFiles.Write(Path.Combine(directory, "watch-error.json"), new { error = "fixture reason" }), CancellationToken.None);
                    check(stopped.Errors.Contains("The recovery watcher stopped: fixture reason"), "A session start shows the reason its recovery watcher stopped: " + string.Join("; ", stopped.Errors));
                });
            }
            ChildEnv.Run(check, mode, null, env =>
            {
                try
                {
                    var expectedImage = sessionHost ? Path.Combine(binaries, "RooIndustries.SessionHost.exe") : ChildEnv.DotNetMuxer();
                    var start = new ProcessStartInfo(expectedImage) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
                    ForRelease(start);
                    if (!sessionHost) start.ArgumentList.Add(Path.Combine(binaries, "Optimizer.Host.dll"));
                    foreach (var argument in sessionHost ? new[] { "run", requestPath } : ["protected-session-run", requestPath]) start.ArgumentList.Add(argument);
                    runner = RooIndustriesJobChild.Start(start);
                    var watchPath = Path.Combine(session, "watch.json");
                    ProtectedWatchReady? ready = null;
                    for (var waited = Stopwatch.StartNew(); ready is null && waited.Elapsed < TimeSpan.FromSeconds(90) && !runner.HasExited; Thread.Sleep(100))
                        try { if (File.Exists(watchPath)) ready = OperationFiles.Read<ProtectedWatchReady>(watchPath); }
                        catch (Exception error) when (error is IOException or JsonException or InvalidDataException) { }
                    check(ready is not null, "The " + kind + " session started its recovery watcher" + (ready is null ? " (" + (runner.HasExited ? "the " + kind + " exited " + runner.ExitCode + ": " + runner.Output + runner.Error : "no watch.json: " + runner.Output + runner.Error) + ")" : ""));
                    var handed = OperationFiles.Read<JsonElement>(Path.Combine(session, "watch-request.json")).GetProperty("repoRoot").GetString();
                    check(handed == (RuntimeEnvironment.Release ? install : install + "\\"), "The " + kind + " hands its recovery watcher " + (RuntimeEnvironment.Release ? "its own installation folder" : "the requested folder") + ": " + handed);
                    var own = ProcessEnvironmentReader.Read(runner.Id);
                    ChildEnv.Report(check, kind + " own environment", env, own, Verify(env, own, expectedImage));
                    var seen = ProcessEnvironmentReader.Read(ready!.Watcher.ProcessId);
                    var failures = VerifyFromPoisonedHost(env, seen, expectedImage);
                    if (!string.Equals(ready.Watcher.ExecutablePath, expectedImage, StringComparison.OrdinalIgnoreCase)) failures.Add("the watcher identity records '" + ready.Watcher.ExecutablePath + "' instead of '" + expectedImage + "'");
                    ChildEnv.Report(check, kind + " session watcher child", env, seen, failures);
                    using var watcher = Process.GetProcessById(ready.Watcher.ProcessId);
                    launcher!.Kill();
                    var ended = runner.WaitForExit(90000);
                    var clean = ended && runner.ExitCode == 0;
                    check(clean, "The " + kind + " session ended with exit 0 after its launcher exited" + (clean ? "" : ": " + (ended ? "exit " + runner.ExitCode : "the 90 s wait expired") + ": " + runner.Output + runner.Error));
                    var watcherEnded = watcher.WaitForExit(60000);
                    check(watcherEnded, "The recovery watcher exited after the " + kind + " session ended" + (watcherEnded ? "" : ": the 60 s wait expired: " + runner.Output + runner.Error));
                }
                finally
                {
                    if (launcher is not null && !launcher.HasExited) launcher.Kill(true);
                    runner?.Kill();
                }
            });
        }
        finally
        {
            if (launcher is not null) { if (!launcher.HasExited) launcher.Kill(true); launcher.Dispose(); }
            runner?.Dispose();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "The " + kind + " watcher scenario leaves no session files behind");
    }
}
