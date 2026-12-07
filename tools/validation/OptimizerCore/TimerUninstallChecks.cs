using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static partial class DataFolderChecks
{
    private static void TimerUninstall(Action<bool, string> check)
    {
        var parent = Path.Combine(H.Local, H.Name("timer-uninstall"));
        var root = Path.Combine(parent, "RooIndustriesOptimizationSuite");
        var install = Path.Combine(parent, "O\u2019Neil caf\u00e9 install");
        var binary = Path.Combine(install, "backend", "bin", "optimizer");
        var timer = Path.Combine(root, "operations", "windows-timer");
        var owner = OperationOwner.Current();
        var name = "RooIndustries.Timer." + OperationFiles.Hash(Encoding.UTF8.GetBytes(owner.UserSid))[..16];
        _ = DataFolder.Root;
        Directory.CreateDirectory(parent);
        object scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        object folder;
        try { CallTaskMember(scheduler, "Connect"); folder = CallTaskMember(scheduler, "GetFolder", @"\")!; }
        catch { Marshal.FinalReleaseComObject(scheduler); throw; }
        object? Find()
        {
            try { return CallTaskMember(folder, "GetTask", name); }
            catch (COMException error) when (error.HResult == unchecked((int)0x80070002)) { return null; }
            catch (FileNotFoundException) { return null; }
        }
        object? existing;
        try { existing = Find(); }
        catch { Marshal.FinalReleaseComObject(folder); Marshal.FinalReleaseComObject(scheduler); throw; }
        if (existing is not null) { Marshal.FinalReleaseComObject(existing); Marshal.FinalReleaseComObject(folder); Marshal.FinalReleaseComObject(scheduler); throw new InvalidOperationException("The exact timer fixture name was already present; it was left intact."); }
        var registered = false;
        Exception? originalFailure = null;
        try
        {
            // Task Scheduler resolves dispatch type information through HKLM. Load the interfaces
            // against real HKLM before the private-hive fixture hides that registration information.
            WarmTimerUninstallDispatch(scheduler, folder, name, owner.UserSid, parent, ref registered);
            using var isolated = new DataRootPrivateHive(Path.Combine(parent, "machine.hive"));
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            OperationsFolder.Secure(Path.Combine(root, "operations"));
            Directory.CreateDirectory(timer);
            PolicyRootSecurity.Secure(install, DataFolder.Kind);
            Directory.CreateDirectory(binary);
            var assembly = Path.Combine(binary, "Optimizer.Host.dll");
            var launcher = Path.Combine(binary, "Optimizer.Host.exe");
            File.Copy(Assembly.GetEntryAssembly()!.Location, assembly);
            File.Copy(Environment.ProcessPath!, launcher);
            foreach (var file in Directory.GetFiles(AppContext.BaseDirectory, "*", SearchOption.AllDirectories))
            {
                var copy = Path.Combine(binary, Path.GetRelativePath(AppContext.BaseDirectory, file));
                Directory.CreateDirectory(Path.GetDirectoryName(copy)!); File.Copy(file, copy, true);
            }
            var generate = typeof(TimerStartupControl).GetMethod("StartupScript", BindingFlags.NonPublic | BindingFlags.Static)!;
            var fingerprint = typeof(TimerStartupControl).GetMethod("Fingerprint", BindingFlags.NonPublic | BindingFlags.Static)!;
            var script = (string)generate.Invoke(null, [assembly, launcher, true, timer])!;
            var earlier = (string)typeof(TimerStartupControl).GetMethod("EarlierStartupScript", BindingFlags.NonPublic | BindingFlags.Static)!.Invoke(null, [assembly, launcher, true, timer])!;
            check(earlier != script, "The earlier timer script format differs from the current one for an install folder named with a typographic apostrophe");
            var outcomes = new List<(bool Passed, string Name)>();
            foreach (var scenario in new[] { "exact", "earlier-format", "different-byte", "unprotected-receipt", "different-root", "older-version", "setup-refresh", "setup-waited", "setup-stopped", "setup-busy" })
            {
                var scriptPath = Path.Combine(timer, "startup.ps1");
                File.WriteAllText(scriptPath, scenario switch { "different-byte" => script + "\n", "earlier-format" => earlier, _ => script }, new UTF8Encoding(false));
                var parts = new List<object>();
                object Own(object value) { if (!parts.Any(item => ReferenceEquals(item, value))) parts.Add(value); return value; }
                object Part(object target, string member) => Own(GetTaskProperty(target, member)!);
                object task;
                try
                {
                    var definition = Own(CallTaskMember(scheduler, "NewTask", 0)!);
                    SetTaskProperty(Part(definition, "RegistrationInfo"), "Description", "Roo Industries timer request at Windows sign-in");
                    var principal = Part(definition, "Principal");
                    SetTaskProperty(principal, "UserId", owner.UserSid); SetTaskProperty(principal, "LogonType", 3); SetTaskProperty(principal, "RunLevel", 0);
                    var settings = Part(definition, "Settings");
                    SetTaskProperty(settings, "Enabled", false); SetTaskProperty(settings, "ExecutionTimeLimit", "PT0S"); SetTaskProperty(settings, "MultipleInstances", 2);
                    SetTaskProperty(settings, "DisallowStartIfOnBatteries", false); SetTaskProperty(settings, "StopIfGoingOnBatteries", false); SetTaskProperty(settings, "StartWhenAvailable", true);
                    var trigger = Own(CallTaskMember(Part(definition, "Triggers"), "Create", 9)!); SetTaskProperty(trigger, "UserId", owner.UserSid);
                    var action = Own(CallTaskMember(Part(definition, "Actions"), "Create", 0)!);
                    var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
                    SetTaskProperty(action, "Path", Path.Combine(system, "conhost.exe"));
                    var selected = scenario is "different-root" or "older-version" ? Path.Combine(parent, scenario, "startup.ps1") : scriptPath;
                    SetTaskProperty(action, "Arguments", "--headless \"" + Path.Combine(system, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + selected + "\"");
                    task = CallTaskMember(folder, "RegisterTaskDefinition", name, definition, 2, owner.UserSid, null, 3, null)!;
                    registered = true;
                }
                finally { foreach (var part in parts.AsEnumerable().Reverse()) Marshal.FinalReleaseComObject(part); }
                var receiptPath = Path.Combine(timer, "startup.json");
                string originalXml, originalSddl;
                try
                {
                    OperationFiles.Write(receiptPath, new TimerStartupReceipt(owner, name, "created", (string)fingerprint.Invoke(null, [task])!, OperationFiles.HashFile(scriptPath)));
                    originalXml = (string)GetTaskProperty(task, "Xml")!;
                    originalSddl = (string)CallTaskMember(task, "GetSecurityDescriptor", 7)!;
                    if (scenario == "exact")
                    {
                        parts.Clear();
                        try
                        {
                            var actual = Own(GetTaskProperty(task, "Definition")!);
                            var principal = Part(actual, "Principal");
                            var trigger = Own(GetTaskProperty(Part(actual, "Triggers"), "Item", 1)!);
                            Console.WriteLine("MEASURE native principal=" + (string)GetTaskProperty(principal, "UserId")! + " logon=" + (int)GetTaskProperty(principal, "LogonType")! + " level=" + (int)GetTaskProperty(principal, "RunLevel")! + " trigger=" + (string)GetTaskProperty(trigger, "UserId")!);
                            Console.WriteLine("MEASURE canonical script equal=" + (script == (string)generate.Invoke(null, [assembly, launcher, true, PolicyRootSecurity.CanonicalPath(timer)])!));
                            Console.WriteLine("MEASURE install protection=" + PolicyRootSecurity.Problem(install, DataFolder.Kind, false) + " operations protection=" + PolicyRootSecurity.Problem(Path.Combine(root, "operations"), OperationsFolder.Kind, false));
                        }
                        finally { foreach (var part in parts.AsEnumerable().Reverse()) Marshal.FinalReleaseComObject(part); }
                    }
                }
                finally { Marshal.FinalReleaseComObject(task); }
                if (scenario == "older-version") File.Delete(receiptPath);
                if (scenario == "unprotected-receipt")
                {
                    var acl = new FileInfo(receiptPath).GetAccessControl();
                    acl.AddAccessRule(new FileSystemAccessRule(WindowsIdentity.GetCurrent().User!, FileSystemRights.Modify, AccessControlType.Allow));
                    new FileInfo(receiptPath).SetAccessControl(acl);
                }
                var messages = Array.Empty<string>(); Exception? thrown = null; var changeKept = false;
                var receiptBytes = File.ReadAllBytes(receiptPath); var scriptBytes = File.ReadAllBytes(scriptPath);
                if (scenario.StartsWith("setup", StringComparison.Ordinal)) thrown = SetupRemove(scenario, parent, launcher, timer, out messages, out changeKept);
                else messages = H.Has(typeof(TimerStartupControl), "RemoveForInstall") ? (string[])H.Api(typeof(TimerStartupControl), "RemoveForInstall", install)! : Array.Empty<string>();
                foreach (var message in messages) Console.WriteLine("MEASURE " + scenario + " " + message);
                Console.WriteLine("MEASURE " + scenario + " thrown=" + thrown?.Message);
                var remaining = Find();
                try
                {
                    var removes = scenario is "exact" or "earlier-format" or "setup-refresh" or "setup-waited";
                    outcomes.Add((removes ? remaining is null && thrown is null : remaining is not null, "Timer uninstall " + scenario + (removes ? " removes the exact protected task" : " keeps the task")));
                    var waited = messages.Contains("Waiting for a change the app started to finish (" + (scenario == "setup-refresh" ? "timer-refresh-installed" : "tweak-apply") + ").");
                    var ended = messages.Any(message => message.StartsWith("Ended a timer startup change from the app folder: ", StringComparison.Ordinal));
                    if (scenario == "setup-refresh") outcomes.Add((waited && ended, "Setup uninstall ends a timer startup refresh still running past its wait, then removes the task"));
                    if (scenario == "setup-waited") outcomes.Add((waited && !ended && changeKept, "Setup uninstall waits out a Windows Tweaks change that finishes within its wait, then removes the task"));
                    if (scenario == "setup-stopped") outcomes.Add((thrown?.Message == "A change the app started is still running (tweak-apply)." && changeKept && !ended && !File.Exists(Path.Combine(binary, "uninstalling")) &&
                        File.ReadAllBytes(receiptPath).SequenceEqual(receiptBytes) && File.ReadAllBytes(scriptPath).SequenceEqual(scriptBytes),
                        "Setup uninstall stops with the cause when a Windows Tweaks change is still running past its wait, and leaves the change, the task, its receipt and its script untouched"));
                    if (scenario == "setup-busy") outcomes.Add((thrown?.Message == "timer-remove-installed failed (exit 1): Another timer startup change is still running. Try again in a moment." && !messages.Any(message => message.StartsWith("kept", StringComparison.Ordinal)),
                        "Setup uninstall stops with the cause instead of reporting the task as kept when another timer startup change holds its guard past the wait"));
                    if (scenario == "older-version") outcomes.Add((messages.Any(message => message.Contains("kept: older-version timer task", StringComparison.Ordinal)), "An older-version timer task is explicitly logged as kept"));
                    if (remaining is not null && ((string)GetTaskProperty(remaining, "Xml")! != originalXml || (string)CallTaskMember(remaining, "GetSecurityDescriptor", 7)! != originalSddl)) throw new InvalidOperationException("The timer fixture changed unexpectedly; cleanup refused.");
                }
                finally { if (remaining is not null) Marshal.FinalReleaseComObject(remaining); }
                if (remaining is not null) CallTaskMember(folder, "DeleteTask", name, 0);
                registered = false;
                File.Delete(receiptPath); File.Delete(scriptPath);
            }
            foreach (var outcome in outcomes) check(outcome.Passed, outcome.Name);
        }
        catch (Exception error)
        {
            originalFailure = error;
            throw;
        }
        finally
        {
            Marshal.FinalReleaseComObject(folder); Marshal.FinalReleaseComObject(scheduler);
            if (registered)
            {
                if (originalFailure is not null) Console.Error.WriteLine(originalFailure);
                throw new InvalidOperationException("An incomplete timer fixture needs receipt-based recovery: " + parent);
            }
            H.Delete(parent);
        }
        check(!Directory.Exists(parent) && FindTaskAbsent(name), "Timer uninstall fixtures, private hive and exact task are removed");
    }

    private static Exception? SetupRemove(string scenario, string parent, string launcher, string timer, out string[] messages, out bool changeKept)
    {
        var files = Path.Combine(parent, scenario);
        var start = new ProcessStartInfo(scenario == "setup-busy" ? Environment.ProcessPath! : launcher) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var argument in new[] { scenario == "setup-refresh" ? "timer-refresh-installed" : "tweak-apply", timer, files }) start.ArgumentList.Add(argument);
        using var held = Process.Start(start)!;
        try
        {
            for (var clock = Stopwatch.StartNew(); !File.Exists(files + ".held"); Thread.Sleep(50))
                if (held.HasExited || clock.Elapsed > TimeSpan.FromSeconds(60)) throw new TimeoutException("The held helper never took the timer startup guard.");
            var script = Path.Combine(parent, "setup-remove.ps1");
            File.WriteAllText(script, SetupRemoveScript, new UTF8Encoding(true));
            var scripts = Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts");
            var run = H.Run(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"), "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -Setup \"" + Path.Combine(scripts, "Invoke-GovernorSetup.ps1") +
                "\" -Common \"" + Path.Combine(scripts, "BrandCompatibility.Common.ps1") + "\" -HostExe \"" + launcher + "\" -WaitSeconds " + (scenario == "setup-waited" ? "120" : "3") + (scenario == "setup-waited" ? " -Release \"" + files + ".release\"" : ""), 300000);
            var lines = run.Output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            foreach (var line in lines) Console.WriteLine("MEASURE " + scenario + " setup " + line);
            messages = lines.Where(line => !line.StartsWith("RESULT ", StringComparison.Ordinal)).ToArray();
            var result = lines.LastOrDefault(line => line.StartsWith("RESULT ", StringComparison.Ordinal));
            var kept = !held.HasExited;
            File.WriteAllBytes(files + ".release", []);
            changeKept = scenario == "setup-refresh" || held.WaitForExit(60000) && held.ExitCode == 0 && (kept || scenario == "setup-waited");
            return result == "RESULT completed" ? null : new InvalidOperationException(result?["RESULT ".Length..] ?? "The setup check printed no result (exit " + run.Exit + ").");
        }
        finally
        {
            File.WriteAllBytes(files + ".release", []);
            if (!held.WaitForExit(60000)) held.Kill(true);
            File.Delete(Path.Combine(Path.GetDirectoryName(launcher)!, "uninstalling"));
        }
    }

    private const string SetupRemoveScript = """
        param([string]$Setup,[string]$Common,[string]$HostExe,[int]$WaitSeconds,[string]$Release)
        $ErrorActionPreference='Stop'
        . $Common
        $names='Remove-TimerStartup','Stop-ChangeHelpers','Get-ChangeHelpers','Get-GovernorArguments','Stop-GovernorIdentity','Invoke-Host','Start-HostProcess','New-AdminOnlyDirectory'
        $tree=[Management.Automation.Language.Parser]::ParseFile($Setup,[ref]$null,[ref]$null)
        $found=$tree.FindAll({param($n)($n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names) -or ($n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:ChangeActions')},$false)
        . ([scriptblock]::Create((@($found|ForEach-Object {$_.Extent.Text}) -join "`n")))
        $hostExe=$HostExe
        $AppRoot=Split-Path (Split-Path (Split-Path (Split-Path $HostExe -Parent) -Parent) -Parent) -Parent
        function Write-Log([string]$Text){
            [Console]::WriteLine($Text)
            if($Release -and $Text.StartsWith('Waiting for a change the app started to finish')){[IO.File]::WriteAllBytes($Release,[byte[]]@())}
        }
        try {Remove-TimerStartup $WaitSeconds;[Console]::WriteLine('RESULT completed')}
        catch {[Console]::WriteLine('RESULT '+$_.Exception.Message)}
        """;

    public static void HeldHelper(string root, string files)
    {
        using var guard = OperationFiles.Lock(Path.Combine(root, "startup"));
        File.WriteAllText(files + ".held", Environment.ProcessId.ToString());
        while (!File.Exists(files + ".release")) Thread.Sleep(50);
    }

    public static void SetupRemoveHelper()
    {
        Console.In.ReadToEnd();
        var name = "RooIndustries.Timer." + OperationFiles.Hash(Encoding.UTF8.GetBytes(OperationOwner.Current().UserSid))[..16];
        var scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        CallTaskMember(scheduler, "Connect");
        var tasks = CallTaskMember(CallTaskMember(scheduler, "GetFolder", @"\")!, "GetTasks", 1)!;
        for (var index = 1; index <= (int)GetTaskProperty(tasks, "Count")!; index++)
        {
            var item = GetTaskProperty(tasks, "Item", index)!;
            if ((string)GetTaskProperty(item, "Name")! != name) continue;
            _ = GetTaskProperty(item, "Xml"); _ = CallTaskMember(item, "GetSecurityDescriptor", 7);
            TouchTimerTask(item, (target, member, arguments) => GetTaskProperty(target, member, arguments)!);
        }
        var parent = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", ".."));
        using var isolated = new DataRootPrivateHive(Path.Combine(parent, "helper.hive"));
        PolicyRootSecurity.Secure(Path.Combine(parent, "RooIndustriesOptimizationSuite"), DataFolder.Kind);
        typeof(TimerStartupControl).GetField("guardWait", BindingFlags.NonPublic | BindingFlags.Static)!.SetValue(null, TimeSpan.FromSeconds(2));
        try { Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { schemaVersion = 1, status = "completed", data = new { messages = TimerStartupControl.RemoveInstalled() } })); }
        catch (Exception error) { Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { schemaVersion = 1, status = "failed", error = new { message = error.Message } })); Environment.ExitCode = 1; }
    }

    private static void WarmTimerUninstallDispatch(object scheduler, object folder, string name, string sid, string parent, ref bool registered)
    {
        var parts = new List<object>();
        object Own(object value) { if (!parts.Any(item => ReferenceEquals(item, value))) parts.Add(value); return value; }
        object Part(object target, string member, params object?[] arguments) => Own(GetTaskProperty(target, member, arguments)!);
        try
        {
            var definition = Own(CallTaskMember(scheduler, "NewTask", 0)!);
            SetTaskProperty(Part(definition, "RegistrationInfo"), "Description", "Roo Industries timer fixture metadata warm-up");
            var principal = Part(definition, "Principal");
            SetTaskProperty(principal, "UserId", sid); SetTaskProperty(principal, "LogonType", 3); SetTaskProperty(principal, "RunLevel", 0);
            var settings = Part(definition, "Settings");
            SetTaskProperty(settings, "Enabled", false); SetTaskProperty(settings, "ExecutionTimeLimit", "PT0S"); SetTaskProperty(settings, "MultipleInstances", 2);
            SetTaskProperty(settings, "DisallowStartIfOnBatteries", false); SetTaskProperty(settings, "StopIfGoingOnBatteries", false); SetTaskProperty(settings, "StartWhenAvailable", true);
            var trigger = Own(CallTaskMember(Part(definition, "Triggers"), "Create", 9)!); SetTaskProperty(trigger, "UserId", sid);
            var action = Own(CallTaskMember(Part(definition, "Actions"), "Create", 0)!);
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            SetTaskProperty(action, "Path", Path.Combine(system, "cmd.exe")); SetTaskProperty(action, "Arguments", "/d /c exit 0"); SetTaskProperty(action, "WorkingDirectory", system);
            registered = true;
            var task = Own(CallTaskMember(folder, "RegisterTaskDefinition", name, definition, 2, sid, null, 3, null)!);
            if ((bool)GetTaskProperty(task, "Enabled")!) throw new InvalidOperationException("The metadata warm-up task was enabled unexpectedly.");
            var xml = (string)GetTaskProperty(task, "Xml")!;
            var sddl = (string)CallTaskMember(task, "GetSecurityDescriptor", 7)!;
            File.WriteAllText(Path.Combine(parent, "metadata-task.json"), System.Text.Json.JsonSerializer.Serialize(new { taskName = name, xml, sddl, disabled = true }));
            var tasks = Own(CallTaskMember(folder, "GetTasks", 1)!);
            object? listed = null;
            for (var index = 1; index <= (int)GetTaskProperty(tasks, "Count")!; index++)
            {
                var item = Part(tasks, "Item", index);
                if ((string)GetTaskProperty(item, "Name")! == name) { listed = item; break; }
            }
            if (listed is null) throw new InvalidOperationException("The metadata warm-up task was not in its native collection.");
            TouchTimerTask(listed, Part);
            var live = Own(CallTaskMember(folder, "GetTask", name)!);
            if ((string)GetTaskProperty(live, "Xml")! != xml || (string)CallTaskMember(live, "GetSecurityDescriptor", 7)! != sddl)
                throw new InvalidOperationException("The metadata warm-up task changed; cleanup refused.");
            CallTaskMember(folder, "DeleteTask", name, 0);
            try
            {
                Own(CallTaskMember(folder, "GetTask", name)!);
                throw new InvalidOperationException("The metadata warm-up task remains after removal.");
            }
            catch (COMException error) when (error.HResult == unchecked((int)0x80070002)) { }
            catch (FileNotFoundException) { }
            registered = false;
        }
        finally { foreach (var part in parts.AsEnumerable().Reverse()) Marshal.FinalReleaseComObject(part); }
    }

    private static void TouchTimerTask(object listed, Func<object, string, object?[], object> part)
    {
        var actual = part(listed, "Definition", []);
        _ = GetTaskProperty(part(actual, "RegistrationInfo", []), "Description");
        var actualPrincipal = part(actual, "Principal", []);
        foreach (var property in new[] { "UserId", "LogonType", "RunLevel" }) _ = GetTaskProperty(actualPrincipal, property);
        var actions = part(actual, "Actions", []); var triggers = part(actual, "Triggers", []);
        _ = GetTaskProperty(actions, "Count"); _ = GetTaskProperty(triggers, "Count");
        var actualAction = part(actions, "Item", [1]); var actualTrigger = part(triggers, "Item", [1]);
        foreach (var property in new[] { "Type", "Path", "Arguments", "WorkingDirectory" }) _ = GetTaskProperty(actualAction, property);
        foreach (var property in new[] { "Type", "UserId" }) _ = GetTaskProperty(actualTrigger, property);
        _ = GetTaskProperty(part(actual, "Settings", []), "Enabled");
    }

    private static object? GetTaskProperty(object target, string member, params object?[] arguments) => InvokeTaskMember(target, member, BindingFlags.GetProperty, arguments);
    private static object? SetTaskProperty(object target, string member, object value) => InvokeTaskMember(target, member, BindingFlags.SetProperty, value);
    private static object? CallTaskMember(object target, string member, params object?[] arguments) => InvokeTaskMember(target, member, BindingFlags.InvokeMethod, arguments);
    private static object? InvokeTaskMember(object target, string member, BindingFlags kind, params object?[] arguments)
    {
        try { return target.GetType().InvokeMember(member, kind | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }

    private static bool FindTaskAbsent(string name)
    {
        var run = H.Run("powershell.exe", "-NoProfile -NonInteractive -Command \"if(Get-ScheduledTask -TaskName '" + name + "' -ErrorAction SilentlyContinue){exit 1}\"");
        return run.Exit == 0;
    }
}
