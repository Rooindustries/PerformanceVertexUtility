using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.OptimizationSuite.Services;

static class ToolLauncherChecks
{
    [DllImport("user32.dll")]
    private static extern IntPtr GetShellWindow();

    public static void Run(Action<bool, string> check, string fixture)
    {
        if (Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TOOL_LAUNCHER_SCENARIO") == "fallback") { UtilitiesFallback(check, fixture); return; }
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-tool-launcher-" + Guid.NewGuid().ToString("N"));
        var id = "fixture-" + Guid.NewGuid().ToString("N");
        var cacheRoot = Path.Combine(Path.GetTempPath(), "roo-industries-tool-cache-" + Guid.NewGuid().ToString("N"));
        var cache = Path.Combine(cacheRoot, id);
        var oldRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT");
        var relative = "Utilities/Other/Fixture/SCEWIN64.exe";
        var tool = new ToolDefinition(id, "File fixture", "File-only CLI", "Diagnostics", "https://example.invalid/", relative, [], "open", null);
        var authority = Path.Combine(fixture, "fixture-authority.txt");
        if (!File.Exists(authority) || File.ReadAllText(authority) != "roo-industries-firmware-cli-fixture/v1") throw new InvalidDataException("Tool launch requires the disposable CLI fixture.");
        var leftovers = new List<Exception>();
        Exception? failure = null;
        try
        {
            Directory.CreateDirectory(Path.Combine(root, "vendor"));
            Directory.CreateDirectory(Path.Combine(root, "modules"));
            File.WriteAllText(Path.Combine(root, "modules", "tool-launchers.json"), JsonSerializer.Serialize(new { tools = new[] { tool } }));
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", Path.Combine(root, "absent"));
            var service = new ToolLauncherService(root, cacheRoot, () => RooIndustries.Optimizer.OperationsFolder.Ensure(cacheRoot));
            check(service.ReadAsync().GetAwaiter().GetResult().Single().Name == "File fixture", "Tool launcher reads the named tool from its package catalog");
            check(service.Resolve(tool).Action == "Get", "A missing tool offers its download page rather than pretending to be installed");
            var archive = Path.Combine(root, "vendor", "Utilities.zip");
            void Bundle(bool invalid)
            {
                File.Delete(archive);
                using var zip = ZipFile.Open(archive, ZipArchiveMode.Create);
                zip.CreateEntryFromFile(Path.Combine(fixture, "SCEWIN64.exe"), relative);
                zip.CreateEntryFromFile(authority, "Utilities/Other/Fixture/fixture-authority.txt");
                using var writer = new StreamWriter(zip.CreateEntry(invalid ? "Utilities/Other/Fixture/../../../../escaped.txt" : "Utilities/Other/Fixture/dependency.txt").Open());
                writer.Write("fixture dependency");
            }
            Bundle(true);
            var rejected = false;
            try { service.OpenAsync(tool).GetAwaiter().GetResult(); } catch (InvalidDataException) { rejected = true; }
            check(rejected && !Directory.Exists(cache), "A malformed archive cannot escape its folder or publish a partially extracted tool");
            Bundle(false);
            check(service.Resolve(tool with { ArchivePath = "Utilities/absent.exe" }).Action == "Get", "A missing archive entry is not advertised as an available bundled tool");
            check(service.Resolve(tool).FromArchive && service.Resolve(tool with { BundleAction = "install" }).Action == "Install", "Bundled executables distinguish opening a tool from starting an installer");
            var userCopy = Path.Combine(root, "user-utilities", "Other", "Fixture", "SCEWIN64.exe");
            Directory.CreateDirectory(Path.GetDirectoryName(userCopy)!);
            File.Copy(Path.Combine(fixture, "SCEWIN64.exe"), userCopy);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", Path.Combine(root, "user-utilities"));
            check(service.Resolve(tool).FromArchive, "A user-writable Utilities copy is not launched when the shipped archive has the tool");
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", Path.Combine(root, "absent"));
            service.OpenAsync(tool).GetAwaiter().GetResult();
            var folder = Path.Combine(cache, "Utilities", "Other", "Fixture");
            check(WaitForFixture(folder, RooIndustriesJobChild.ChildDeadline) && File.Exists(Path.Combine(folder, "dependency.txt")), "Open launches the disposable executable with its companion files after extraction completes");
            check(!service.Resolve(tool).FromArchive && service.Resolve(tool).Action == "Open", "A completely extracted portable tool is reused without a download");
            ClickDuringStart(check, () => service.OpenAsync(tool), folder);
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", oldRoot);
            foreach (var folder in new[] { cacheRoot, root })
                try { if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true); } catch (Exception error) { leftovers.Add(error); }
            if (failure is not null && leftovers.Count != 0) throw new AggregateException("The tool launcher checks failed and their cleanup was not complete.", leftovers.Prepend(failure));
        }
        if (leftovers.Count != 0) throw new AggregateException("Tool launcher cleanup was not complete.", leftovers);
        check(!Directory.Exists(cacheRoot) && !Directory.Exists(root), "Tool launcher verification removes its executable, cache and package fixture");
        PlainErrors(check);
        HeldMove(check, fixture);
        UtilitiesFallback(check, fixture);
    }

    private static void ClickDuringStart(Action<bool, string> check, Func<Task<string>> open, string folder)
    {
        var starting = typeof(System.Diagnostics.Process).GetField("s_createProcessLock", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)?.GetValue(null)
            ?? throw new InvalidOperationException("This .NET version has no process start lock to hold.");
        Thread.Sleep(1000);
        File.Delete(Path.Combine(folder, "calls.log"));
        Task<string>? opening = null;
        Task<string>? again = null;
        var click = new Thread(() => { opening = open(); again = open(); });
        bool returned, waiting;
        lock (starting)
        {
            click.Start();
            returned = click.Join(5000);
            waiting = opening is { IsCompleted: false } && again is { IsCompleted: false };
        }
        click.Join();
        var status = opening!.GetAwaiter().GetResult();
        again!.GetAwaiter().GetResult();
        var opened = WaitForFixture(folder, RooIndustriesJobChild.ChildDeadline);
        check(returned && waiting, "A click on Open returns at once while another process start is running");
        check(status == "Opened File fixture." && opened, "The clicked tool opens as soon as the other start finishes");
        Thread.Sleep(1000);
        check(File.ReadAllLines(Path.Combine(folder, "calls.log")).Length == 1, "A double click on Open starts the tool once");
        ClicksDuringStart(check, starting, folder);
    }

    private static void ClicksDuringStart(Action<bool, string> check, object starting, string folder)
    {
        const int rounds = 150;
        var calls = Path.Combine(folder, "calls.log");
        File.Delete(calls);
        Task Start(int round, string arguments = "")
        {
            var start = new System.Diagnostics.ProcessStartInfo(Path.Combine(folder, "SCEWIN64.exe")) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = folder };
            if (arguments.Length > 0) start.Arguments = arguments; else start.ArgumentList.Add("round-" + round);
            return RooIndustries.Optimizer.RuntimeEnvironment.StartOnce(start);
        }
        var usable = 0;
        for (var round = 0; round < rounds; round++)
        {
            Task[] clicks;
            lock (starting)
            {
                clicks = Enumerable.Range(0, 6).Select(_ => Start(round)).ToArray();
                Thread.Sleep(20);
            }
            Task.WaitAll(clicks);
            var process = ((Task<System.Diagnostics.Process?>)clicks[0]).Result!;
            if (!process.WaitForExit(RooIndustriesJobChild.ChildDeadline)) throw new TimeoutException("The clicked tool fixture did not exit.");
            Thread.Sleep(120);
            if (process.HasExited) usable++;
        }
        var lines = File.ReadAllLines(calls);
        check(lines.Length == rounds && lines.Distinct().Count() == rounds, "Six clicks while a start is held open the tool once, in each of " + rounds + " rounds");
        check(usable == rounds, "Repeat clicks never close the started program's handle under each other");
        Task first, second;
        lock (starting)
        {
            first = Start(0, "first");
            second = Start(0, "second");
        }
        foreach (var start in new[] { first, second })
            if (!((Task<System.Diagnostics.Process?>)start).GetAwaiter().GetResult()!.WaitForExit(RooIndustriesJobChild.ChildDeadline)) throw new TimeoutException("A tool fixture with other arguments did not exit.");
        check(!ReferenceEquals(first, second), "The same program with other arguments starts on its own");
    }

    private static void HeldMove(Action<bool, string> check, string fixture)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-tool-held-" + Guid.NewGuid().ToString("N"));
        var cacheRoot = Path.Combine(Path.GetTempPath(), "roo-industries-tool-held-cache-" + Guid.NewGuid().ToString("N"));
        var id = "fixture-" + Guid.NewGuid().ToString("N");
        var relative = "Utilities/Other/Fixture/SCEWIN64.exe";
        var tool = new ToolDefinition(id, "File fixture", "File-only CLI", "Diagnostics", "https://example.invalid/", relative, [], "open", null);
        var oldRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT");
        var (held, waited, release) = (false, false, false);
        Task? holder = null;
        try
        {
            Directory.CreateDirectory(Path.Combine(root, "vendor"));
            Directory.CreateDirectory(Path.Combine(root, "modules"));
            File.WriteAllText(Path.Combine(root, "modules", "tool-launchers.json"), JsonSerializer.Serialize(new { tools = new[] { tool } }));
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", Path.Combine(root, "absent"));
            using (var zip = ZipFile.Open(Path.Combine(root, "vendor", "Utilities.zip"), ZipArchiveMode.Create))
            {
                zip.CreateEntryFromFile(Path.Combine(fixture, "SCEWIN64.exe"), relative);
                zip.CreateEntryFromFile(Path.Combine(fixture, "fixture-authority.txt"), "Utilities/Other/Fixture/fixture-authority.txt");
                using var padding = zip.CreateEntry("Utilities/Other/Fixture/padding.bin", CompressionLevel.Fastest).Open();
                var block = new byte[1 << 20];
                for (var index = 0; index < 256; index++) padding.Write(block);
            }
            var service = new ToolLauncherService(root, cacheRoot, () => RooIndustries.Optimizer.OperationsFolder.Ensure(cacheRoot));
            holder = Task.Run(() =>
            {
                var until = DateTime.UtcNow.AddSeconds(60);
                while (!release && DateTime.UtcNow < until)
                {
                    var staging = Directory.Exists(cacheRoot) ? Directory.GetDirectories(cacheRoot, id + ".*.tmp").FirstOrDefault() : null;
                    FileStream open;
                    try { open = new FileStream(Path.Combine(staging ?? cacheRoot, "Utilities", "Other", "Fixture", "fixture-authority.txt"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite); }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Thread.Sleep(1); continue; }
                    using (open)
                    {
                        held = true;
                        var complete = Path.Combine(staging!, ".complete");
                        while (!release && DateTime.UtcNow < until && !File.Exists(complete)) Thread.Sleep(1);
                        if (release || DateTime.UtcNow >= until || !File.Exists(complete)) return;
                        Thread.Sleep(500);
                        waited = Directory.Exists(staging);
                    }
                    return;
                }
            });
            string outcome;
            try { service.OpenAsync(tool).GetAwaiter().GetResult(); outcome = "opened"; }
            catch (Exception error) { outcome = error.GetType().Name + " 0x" + error.HResult.ToString("X8") + ": " + error.Message; }
            release = true;
            holder.Wait(60000);
            var folder = Path.Combine(cacheRoot, id, "Utilities", "Other", "Fixture");
            var launched = outcome == "opened" && WaitForFixture(folder, 10000);
            check(held && waited && launched && File.Exists(Path.Combine(folder, "padding.bin")),
                "A tool whose extracted folder Windows refuses to move into place while a file inside it is open waits and opens once the file closes: held " + held + ", still waiting after 500 ms " + waited + ", " + outcome);
        }
        finally
        {
            release = true;
            holder?.ContinueWith(_ => { }).Wait(60000);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", oldRoot);
            if (Directory.Exists(cacheRoot)) Directory.Delete(cacheRoot, recursive: true);
            if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
        }
        check(!Directory.Exists(cacheRoot) && !Directory.Exists(root), "The held tool folder check removes its cache and package fixture");
    }

    private static bool WaitForFixture(string folder, int launchTimeout)
    {
        var calls = Path.Combine(folder, "calls.log");
        var until = DateTime.UtcNow.AddMilliseconds(launchTimeout);
        while (!File.Exists(calls) && DateTime.UtcNow < until) Thread.Sleep(50);
        if (!File.Exists(calls)) return false;
        var report = Path.Combine(folder, "env-report.txt");
        var pid = int.Parse(File.ReadLines(report).First(line => line.StartsWith("#PID=", StringComparison.Ordinal))[5..]);
        foreach (var child in System.Diagnostics.Process.GetProcessesByName("SCEWIN64"))
            using (child)
                if (child.Id == pid && StartedBefore(child, File.GetLastWriteTimeUtc(report)) && !child.WaitForExit(RooIndustriesJobChild.ChildDeadline))
                    throw new TimeoutException("The launched tool fixture did not exit within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s (" + RooIndustriesJobChild.Ended(child) + ")");
        return true;
    }

    private static bool StartedBefore(System.Diagnostics.Process process, DateTime reportWrittenUtc)
    {
        try { _ = process.SafeHandle; return process.StartTime.ToUniversalTime() <= reportWrittenUtc; }
        catch (InvalidOperationException) { return false; }
        catch (System.ComponentModel.Win32Exception) when (process.HasExited) { return false; }
    }

    private static void PlainErrors(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-tool-words-" + Guid.NewGuid().ToString("N"));
        var cacheRoot = Path.Combine(root, "cache");
        var oldRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT");
        var tool = new ToolDefinition("fixture-" + Guid.NewGuid().ToString("N"), "Fixture Tool", "Plain words fixture", "Diagnostics", "https://example.invalid/", "Utilities/Other/Fixture/Broken.exe", [], "open", null);
        var archive = Path.Combine(root, "vendor", "Utilities.zip");
        Exception Failure(Func<Task> action)
        {
            try { action().GetAwaiter().GetResult(); }
            catch (Exception error) { return error; }
            throw new InvalidOperationException("The fixture failure did not happen.");
        }
        void Plain(string shown, Exception error, string expected, string label)
        {
            var raw = error.Message.Length > 0 && shown.Contains(error.Message, StringComparison.Ordinal);
            check(shown == expected && !raw && !shown.Contains("Exception", StringComparison.Ordinal) && !shown.Contains(":\\", StringComparison.Ordinal)
                && !shown.Contains(tool.Id, StringComparison.Ordinal) && !shown.Contains("Utilities.zip", StringComparison.Ordinal),
                label + " (" + error.GetType().Name + ") shows \"" + shown + "\" instead of the raw error");
        }
        var leftovers = new List<Exception>();
        Exception? failure = null;
        try
        {
            Directory.CreateDirectory(Path.Combine(root, "vendor"));
            Directory.CreateDirectory(Path.Combine(root, "modules"));
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", Path.Combine(root, "absent"));
            var service = new ToolLauncherService(root, cacheRoot, () => RooIndustries.Optimizer.OperationsFolder.Ensure(cacheRoot));

            var missing = Failure(() => service.ReadAsync());
            Plain(ToolLauncherService.ExplainList(missing), missing, ToolLauncherService.MissingFiles, "A missing tool list");
            File.WriteAllText(Path.Combine(root, "modules", "tool-launchers.json"), "{ \"tools\": [ { \"id\": ");
            var damagedList = Failure(() => service.ReadAsync());
            Plain(ToolLauncherService.ExplainList(damagedList), damagedList, "The tool list is damaged. Reinstall the app to fix it.", "A damaged tool list");

            File.WriteAllText(archive, "not a zip archive");
            var damagedPack = Failure(() => Task.Run(() => service.Resolve(tool)));
            Plain(ToolLauncherService.ExplainList(damagedPack), damagedPack, "The tool list is damaged. Reinstall the app to fix it.", "A damaged tool pack while the list loads");
            Plain(ToolLauncherService.Explain(tool, damagedPack), damagedPack, "The app's copy of Fixture Tool is damaged. Reinstall the app to fix it.", "A damaged tool pack when a tool opens");

            File.Delete(archive);
            var link = Failure(() => service.OpenAsync(tool with { Website = "http://example.invalid/" }));
            Plain(ToolLauncherService.Explain(tool, link), link, "Fixture Tool's download link is broken. Update the app to fix it.", "A tool with a broken download link");

            using (var zip = ZipFile.Open(archive, ZipArchiveMode.Create))
            using (var writer = new StreamWriter(zip.CreateEntry(tool.ArchivePath).Open())) writer.Write("not a program");
            var locked = new ToolLauncherService(root, cacheRoot, () => throw new UnauthorizedAccessException(RooIndustries.Optimizer.DataFolder.NotProtected + " (Access to the path 'C:\\ProgramData\\fixture' is denied.)"));
            var admin = Failure(() => locked.OpenAsync(tool));
            Plain(ToolLauncherService.Explain(tool, admin), admin, "Fixture Tool needs admin rights. Reopen the app as an administrator, then try again.", "A tool the app can't unpack without admin rights");

            var broken = Failure(() => service.OpenAsync(tool));
            check(broken is System.ComponentModel.Win32Exception, "A damaged tool file fails to start (" + broken.GetType().Name + ": " + broken.Message + ")");
            Plain(ToolLauncherService.Explain(tool, broken), broken, "The app's copy of Fixture Tool is damaged. Reinstall the app to fix it.", "A damaged tool file");

            var blocked = new System.ComponentModel.Win32Exception(225);
            Plain(ToolLauncherService.Explain(tool, blocked), blocked, "Your antivirus or Windows Security blocked Fixture Tool. Allow it there, then try again.", "A tool blocked by antivirus");
            var policy = new System.ComponentModel.Win32Exception(1260);
            Plain(ToolLauncherService.Explain(tool, policy), policy, "A Windows policy on this PC blocks Fixture Tool. Ask whoever manages this PC to allow it.", "A tool blocked by a Windows policy");
            var appControl = new System.ComponentModel.Win32Exception(4551);
            Plain(ToolLauncherService.Explain(tool, appControl), appControl, "Windows app control blocked Fixture Tool. Check Smart App Control in Windows Security, or ask whoever manages this PC.", "A tool blocked by Smart App Control or an app control policy");
            var full = new IOException("There is not enough space on the disk.", unchecked((int)0x80070070));
            Plain(ToolLauncherService.Explain(tool, full), full, "Couldn't unpack Fixture Tool. Your drive is full. Free up some space, then try again.", "A tool unpacked onto a full drive");
            var stuck = new IOException("Cannot create a file when that file already exists.", unchecked((int)0x800700B7));
            Plain(ToolLauncherService.Explain(tool, stuck), stuck, "Couldn't unpack Fixture Tool. Details are in the app log (Settings, Open logs folder).", "A tool that can't replace its old unpacked copy");
            var elevation = new System.ComponentModel.Win32Exception(740);
            Plain(ToolLauncherService.Explain(tool, elevation), elevation, "Fixture Tool needs admin rights. Reopen the app as an administrator, then try again.", "A tool that needs admin rights");
            var noShell = new InvalidOperationException(RooIndustries.Optimizer.RuntimeEnvironment.ExplorerNotRunning);
            Plain(ToolLauncherService.Explain(tool, noShell), noShell, "Windows Explorer isn't running. Sign in to Windows, then try again.", "A tool opened while Windows Explorer isn't running");
            var noExplorer = new InvalidOperationException("Windows Explorer did not start.");
            Plain(ToolLauncherService.Explain(tool, noExplorer), noExplorer, "Couldn't open Fixture Tool. Details are in the app log (Settings, Open logs folder).", "Windows Explorer failing to start");
            var unknown = new NotSupportedException("Fixture raw failure text");
            Plain(ToolLauncherService.Explain(tool, unknown), unknown, "Couldn't open Fixture Tool. Details are in the app log (Settings, Open logs folder).", "Any other tool failure");
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", oldRoot);
            try { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); } catch (Exception error) { leftovers.Add(error); }
            if (failure is not null && leftovers.Count != 0) throw new AggregateException("The plain error checks failed and their cleanup was not complete.", leftovers.Prepend(failure));
        }
        if (leftovers.Count != 0) throw new AggregateException("Plain error check cleanup was not complete.", leftovers);
        check(!Directory.Exists(root), "The plain error check removes its tool pack, cache and package fixture");
    }

    private static void UtilitiesFallback(Action<bool, string> check, string fixture)
    {
        var probe = Path.Combine(fixture, "IntegrityProbe.exe");
        if (!File.Exists(probe)) throw new InvalidDataException("The fallback check requires the compiled integrity probe.");
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-utilities-" + Guid.NewGuid().ToString("N"));
        var utilities = Path.Combine(root, "Utilities Folder");
        var copy = Path.Combine(utilities, "Other", "Probe", "IntegrityProbe.exe");
        var report = Path.Combine(Path.GetDirectoryName(copy)!, "probe-report.txt");
        var evidence = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TOOL_LAUNCHER_EVIDENCE") is { Length: > 0 } named ? named : Path.Combine(fixture, "tool-launcher-evidence.txt");
        var oldRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT");
        var tool = new ToolDefinition("probe-" + Guid.NewGuid().ToString("N"), "Integrity probe", "Token probe", "Diagnostics", "https://example.invalid/", "Utilities/Other/Probe/IntegrityProbe.exe", [], "open", null);
        using var policy = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System");
        var enableLua = policy?.GetValue("EnableLUA") is int lua ? lua : 1;
        var elevated = RooIndustries.Optimizer.PolicyRootSecurity.Elevated();
        var shell = GetShellWindow() != IntPtr.Zero;
        var lines = new List<string>
        {
            "Tool launcher fallback evidence " + DateTime.UtcNow.ToString("u"),
            "pc=" + Environment.MachineName + " user=" + Environment.UserName + " session=" + System.Diagnostics.Process.GetCurrentProcess().SessionId,
            "uac: EnableLUA=" + enableLua + " ConsentPromptBehaviorAdmin=" + (policy?.GetValue("ConsentPromptBehaviorAdmin") ?? "unset") + " FilterAdministratorToken=" + (policy?.GetValue("FilterAdministratorToken") ?? "unset"),
            "test host elevated=" + elevated + " explorer shell window present=" + shell
        };
        try
        {
            if (enableLua == 0 || !elevated)
            {
                var reason = enableLua == 0 ? "UAC is off (EnableLUA=0), so every process an administrator starts already has the full token and a normal-rights start cannot be told apart from an elevated one"
                    : "the test host is not elevated, so a child started without elevation cannot be told apart from a normal start";
                lines.Add("not meaningful on this PC: " + reason);
                Console.WriteLine("NOTE The Utilities fallback elevation check is not meaningful on this PC: " + reason);
            }
            else
            {
                Directory.CreateDirectory(Path.GetDirectoryName(copy)!);
                File.Copy(probe, copy);
                Directory.CreateDirectory(Path.Combine(root, "package"));
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", utilities);
                var service = new ToolLauncherService(Path.Combine(root, "package"), Path.Combine(root, "tool-cache"));
                lines.Add("route: " + service.Resolve(tool).Path + " (user-writable fallback folder, no shipped archive)");
                Exception? refused = null;
                try { service.OpenAsync(tool).GetAwaiter().GetResult(); } catch (InvalidOperationException error) { refused = error; }
                var until = DateTime.UtcNow.AddMilliseconds(shell ? RooIndustriesJobChild.ChildDeadline : 3000);
                while (!File.Exists(report) && DateTime.UtcNow < until) Thread.Sleep(50);
                var text = File.Exists(report) ? File.ReadAllText(report).TrimEnd() : "";
                lines.Add(text.Length > 0 ? "probe report:" : "probe report: none (the probe never ran)");
                if (text.Length > 0) lines.Add(text);
                if (refused is not null) lines.Add("launcher refused: " + refused.Message);
                if (shell && text.Contains("elevated=true") && text.Contains("elevationType=Default"))
                {
                    const string unsplit = "the signed-in user's token is never split (elevationType=Default, for example the built-in Administrator with FilterAdministratorToken=0), so the Windows shell has no normal-rights token to hand the tool";
                    lines.Add("not meaningful on this PC: " + unsplit);
                    Console.WriteLine("NOTE The Utilities fallback elevation check is not meaningful on this PC: " + unsplit);
                }
                else
                {
                    var expected = shell ? text.Contains("elevated=false") && !text.Contains("integrity=0x3") && !text.Contains("integrity=0x4") : text.Length == 0 && refused is not null;
                    lines.Add("verdict: " + (expected ? "PASS" : "FAIL"));
                    check(expected, shell ? "A tool started from the user-writable Utilities fallback runs without the app's elevated token" : "With no Windows shell to hand the start to, the launcher refuses instead of starting the user-writable tool elevated");
                }
            }
        }
        finally
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_UTILITIES_ROOT", oldRoot);
            File.WriteAllLines(evidence, lines);
            foreach (var line in lines) Console.WriteLine("NOTE " + line);
            for (var attempt = 0; attempt < 25 && Directory.Exists(root); attempt++)
            {
                try { Directory.Delete(root, recursive: true); } catch (IOException) { Thread.Sleep(200); } catch (UnauthorizedAccessException) { Thread.Sleep(200); }
            }
        }
        check(!Directory.Exists(root), "The fallback check removes its temporary Utilities folder");
    }
}
