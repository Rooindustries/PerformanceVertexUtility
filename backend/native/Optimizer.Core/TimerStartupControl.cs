#nullable enable
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Microsoft.Win32;
using System.Security.Principal;

namespace RooIndustries.Optimizer;

public sealed record TimerStartupReceipt([property: JsonRequired] OperationOwner Owner, [property: JsonRequired] string TaskName, [property: JsonRequired] string Phase, [property: JsonRequired] string DefinitionHash, [property: JsonRequired] string ScriptHash, [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Next = null);

public static class TimerStartupControl
{
#if GOVERNOR_TEST_HOOKS
    private static Action? RefreshCheckingForTest { get; set; }
    private static Action? GuardHeldForTest { get; set; }
    private static Action? GuardWaitingForTest { get; set; }
    private static Action<string>? PublishingForTest { get; set; }
#endif
    private static void Step(string name)
    {
#if GOVERNOR_TEST_HOOKS
        PublishingForTest?.Invoke(name);
#endif
    }
    private const string Busy = "Another timer startup change is still running. Try again in a moment.";
    private static TimeSpan guardWait = TimeSpan.FromSeconds(30);
    private static (string Root, string Name) Target(ControlAddress address)
    {
        if (address.Property != "enabled") throw new InvalidDataException("Unknown timer startup control.");
        var root = TimerControl.Root(new("timer", address.Target, "half-millisecond"));
        var name = address.Target == "system" ? "RooIndustries.Timer." + OperationFiles.Hash(Encoding.UTF8.GetBytes(OperationOwner.Current().UserSid))[..16]
            : "RooIndustriesTweakProbe_ec3d917cb672498785218eb3d0aa790f";
        return (root, name);
    }
    private static string ReceiptPath(string root) => Path.Combine(root, "startup.json");
    private static readonly Regex ScriptShape = new(@"^startup(-[0-9A-F]{16})?\.ps1$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static string ScriptName(string hash) => "startup-" + hash[..16].ToUpperInvariant() + ".ps1";
    private static TweakResourceChangedException Changed() => new("The timer startup task or its script changed and was left intact.");
    private static FileStream Guard(string root)
    {
        for (var waited = Stopwatch.StartNew(); ; Thread.Sleep(100))
        {
            try
            {
                var guard = OperationFiles.Lock(Path.Combine(root, "startup"));
#if GOVERNOR_TEST_HOOKS
                GuardHeldForTest?.Invoke();
#endif
                return guard;
            }
            catch (IOException error) when (error.HResult == unchecked((int)0x80070020))
            {
#if GOVERNOR_TEST_HOOKS
                GuardWaitingForTest?.Invoke();
#endif
                if (waited.Elapsed >= guardWait) throw new IOException(Busy, error);
            }
        }
    }
    private static TimerStartupReceipt? Receipt(string root, string name)
    {
        TimerStartupReceipt receipt;
        try { receipt = OperationFiles.Read<TimerStartupReceipt>(ReceiptPath(root)); }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
        receipt.Owner.Verify();
        if (receipt.TaskName != name || receipt.Phase is not ("creating" or "created") || !Digest(receipt.ScriptHash) || receipt.Next is not null && !Digest(receipt.Next) ||
            (receipt.Phase == "created" ? !Digest(receipt.DefinitionHash) : receipt.DefinitionHash != "")) throw new InvalidDataException("Timer startup ownership is incomplete.");
        return receipt with { DefinitionHash = receipt.DefinitionHash.ToUpperInvariant(), ScriptHash = receipt.ScriptHash.ToUpperInvariant(), Next = receipt.Next?.ToUpperInvariant() };
    }
    private static bool Digest(string value) => value is { Length: 64 } && value.All(char.IsAsciiHexDigit);
    private static object ConnectScheduler()
    {
        var scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        try { CallTaskMember(scheduler, "Connect"); return scheduler; }
        catch { Marshal.FinalReleaseComObject(scheduler); throw; }
    }
    internal static string StartupScript(string assembly, string launcher, bool bundled, string root) => Script(assembly, launcher, bundled, root, value => value.All(char.IsAscii)
        ? RuntimeEnvironment.PowerShellLiteral(value) : "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value)) + "')))");
    private static string EarlierStartupScript(string assembly, string launcher, bool bundled, string root) =>
        Script(assembly, launcher, bundled, root, value => "'" + value.Replace("'", "''", StringComparison.Ordinal) + "'");
    private static string Script(string assembly, string launcher, bool bundled, string root, Func<string, string> literal)
    {
        string Verify(string file) => "if((Get-FileHash -LiteralPath " + literal(file) + " -Algorithm SHA256).Hash -cne " + literal(OperationFiles.HashFile(file)) + "){throw 'The timer helper changed; review its startup registration again.'}\n";
        return "$ErrorActionPreference='Stop'\n" + Verify(assembly) + (bundled ? Verify(launcher) : "") + "& " + literal(launcher) + (bundled ? "" : " " + literal(assembly)) + " '--timer-autostart' " + literal(root) + "\nexit $LASTEXITCODE\n";
    }
    private static object? Find(object scheduler, string name)
    {
        object? folder = null;
        try { folder = CallTaskMember(scheduler, "GetFolder", @"\")!; return CallTaskMember(folder, "GetTask", name); }
        catch (FileNotFoundException) { return null; }
        catch (COMException error) when (error.HResult == unchecked((int)0x80070002)) { return null; }
        finally { if (folder is not null) Marshal.FinalReleaseComObject(folder); }
    }
    private static string Fingerprint(object registered)
    {
        var xml = XDocument.Parse((string)GetTaskProperty(registered, "Xml")!); var ns = xml.Root!.Name.Namespace;
        xml.Root.Element(ns + "Settings")?.Element(ns + "Enabled")?.Remove();
        return OperationFiles.Hash(Encoding.UTF8.GetBytes(xml.ToString(SaveOptions.DisableFormatting) + "\n" + (string)CallTaskMember(registered, "GetSecurityDescriptor", 7)!));
    }
    public static string[] RemoveInstalled() => RemoveForInstall(Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..")));

    public static string[] RemoveForInstall(string install)
    {
        if (!PolicyRootSecurity.Elevated()) throw new UnauthorizedAccessException(OperationsFolder.NotAdministrator);
        install = PolicyRootSecurity.Normalize(install);
        using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey);
        var roots = (markers?.GetValueNames() ?? []).Where(root => !root.Contains('|') && Path.IsPathFullyQualified(root) &&
            (string.Equals(Path.GetFileName(root), BrandCompatibility.LegacyDataFolder, StringComparison.OrdinalIgnoreCase) || string.Equals(Path.GetFileName(root), "RooIndustriesOptimizationSuite", StringComparison.OrdinalIgnoreCase)))
            .Select(root => (Root: root, Sid: markers!.GetValue(root, null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string)).Where(row => row.Sid is not null).ToArray();
        var messages = new List<string>();
        var scheduler = ConnectScheduler();
        object folder = CallTaskMember(scheduler, "GetFolder", @"\")!;
        object tasks = CallTaskMember(folder, "GetTasks", 1)!;
        try
        {
            for (var index = 1; index <= (int)GetTaskProperty(tasks, "Count")!; index++)
            {
                object found = GetTaskProperty(tasks, "Item", index)!;
                try
                {
                    var name = (string)GetTaskProperty(found, "Name")!;
                    if (!name.StartsWith("RooIndustries.Timer.", StringComparison.Ordinal)) continue;
                    var candidates = roots.Where(row => name == "RooIndustries.Timer." + OperationFiles.Hash(Encoding.UTF8.GetBytes(row.Sid!))[..16]).ToArray();
                    var removed = false;
                    var older = candidates.Length == 0;
                    foreach (var candidate in candidates)
                    {
                        try
                        {
                            var dataRoot = PolicyRootSecurity.CanonicalPath(candidate.Root);
                            using var rootLease = PolicyRootLease.Acquire(dataRoot, DataFolder.Kind, deep: false);
                            var operations = Path.Combine(dataRoot, "operations");
                            var root = Path.Combine(operations, OperationsFolder.TimerFolder);
                            if (!PolicyRootSecurity.AdministratorOnlyEntry(operations, true) || !PolicyRootSecurity.AdministratorOnlyEntry(root, true)) { older = true; continue; }
                            using var operationLease = PolicyRootLease.Acquire(operations, OperationsFolder.Kind, deep: false);
                            using var guard = Guard(root);
                            var receiptPath = ReceiptPath(root);
                            if (!File.Exists(receiptPath) || !PolicyRootSecurity.AdministratorOnlyEntry(receiptPath, false)) { older = true; continue; }
                            var receipt = OperationFiles.Read<TimerStartupReceipt>(receiptPath);
                            if (receipt.Owner.Machine != Environment.MachineName || receipt.Owner.UserSid != candidate.Sid || receipt.TaskName != name || receipt.Phase is not ("creating" or "created") || !Digest(receipt.ScriptHash) || receipt.Next is not null && !Digest(receipt.Next) || receipt.Phase == "created" && !Digest(receipt.DefinitionHash)) throw new InvalidDataException("The timer receipt does not match its Windows owner and task.");
                            var (scriptPath, owned) = Owned(found, root, receipt, candidate.Sid);
                            if (!PolicyRootSecurity.AdministratorOnlyEntry(scriptPath, false)) { older = true; continue; }
                            var binary = Path.Combine(install, "backend", "bin", "optimizer");
                            var assembly = Path.Combine(binary, "Optimizer.Host.dll"); var launcher = Path.Combine(binary, "Optimizer.Host.exe");
                            if (!PolicyRootSecurity.AdministratorOnlyEntry(install, true) || !PolicyRootSecurity.AdministratorOnlyEntry(binary, true) || !PolicyRootSecurity.AdministratorOnlyEntry(assembly, false) || !PolicyRootSecurity.AdministratorOnlyEntry(launcher, false)) throw new InvalidDataException("The installed timer helper files are not administrator-owned plain files.");
                            using var scriptFile = NativeFiles.OpenFile(scriptPath);
                            if (NativeFiles.Info(scriptFile).Links != 1) throw new InvalidDataException("The timer startup script has another hard link.");
                            using var receiptFile = NativeFiles.OpenFile(receiptPath);
                            if (NativeFiles.Info(receiptFile).Links != 1) throw new InvalidDataException("The timer startup receipt has another hard link.");
                            var bytes = OperationFiles.ReadAllBytes(scriptPath);
                            if (!string.Equals(OperationFiles.Hash(bytes), owned.ScriptHash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The timer startup script hash differs from its receipt.");
                            var startupRoot = Path.GetDirectoryName(scriptPath)!;
                            if (!new[] { StartupScript(assembly, launcher, true, startupRoot), EarlierStartupScript(assembly, launcher, true, startupRoot) }.Any(script => bytes.AsSpan().SequenceEqual(new UTF8Encoding(false).GetBytes(script))))
                                throw new InvalidDataException("The timer startup script bytes differ from this install.");
                            if (!string.Equals(Fingerprint(found), owned.DefinitionHash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The timer task fingerprint differs from its receipt.");
                            if (rootLease.Moved || operationLease.Moved) throw new IOException("The timer recovery folder moved while its ownership was checked.");
                            CallTaskMember(folder, "DeleteTask", name, 0);
                            var remaining = Find(scheduler, name);
                            if (remaining is not null) { Marshal.FinalReleaseComObject(remaining); throw new IOException("The owned timer task remains after removal."); }
                            messages.Add("removed: timer task " + name); removed = true; break;
                        }
                        catch (Exception error) when (error.Message != Busy && error is IOException or InvalidDataException or UnauthorizedAccessException or InvalidOperationException or JsonException or ArgumentException or COMException or IdentityNotMappedException)
                        { messages.Add("kept: timer task " + name + ": " + error.Message); }
                    }
                    if (!removed) messages.Add((older ? "kept: older-version timer task " : "kept: timer task with different ownership ") + name);
                }
                finally { Marshal.FinalReleaseComObject(found); }
            }
            return messages.ToArray();
        }
        finally { Marshal.FinalReleaseComObject(tasks); Marshal.FinalReleaseComObject(folder); Marshal.FinalReleaseComObject(scheduler); }
    }

    private static string Native(object found, string root, string sid)
    {
        var com = new List<object>();
        object Get(object target, string member, params object[] arguments)
        {
            var value = GetTaskProperty(target, member, arguments);
            if (value is null) return null!;
            if (Marshal.IsComObject(value) && !com.Any(prior => ReferenceEquals(prior, value))) com.Add(value);
            return value;
        }
        try
        {
            var definition = Get(found, "Definition");
            var principal = Get(definition, "Principal");
            var registration = Get(definition, "RegistrationInfo");
            var actions = Get(definition, "Actions");
            var triggers = Get(definition, "Triggers");
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            static string Sid(string value)
            {
                try { return new SecurityIdentifier(value).Value; }
                catch (ArgumentException) { return ((SecurityIdentifier)new NTAccount(value).Translate(typeof(SecurityIdentifier))).Value; }
            }
            if ((string)Get(registration, "Description") != "Roo Industries timer request at Windows sign-in" || Sid((string)Get(principal, "UserId")) != sid || (int)Get(principal, "LogonType") != 3 || (int)Get(principal, "RunLevel") != 0 || (int)Get(actions, "Count") != 1 || (int)Get(triggers, "Count") != 1) throw Changed();
            var action = Get(actions, "Item", 1); var trigger = Get(triggers, "Item", 1);
            var prefix = "--headless \"" + Path.Combine(system, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"";
            var arguments = (string)Get(action, "Arguments") ?? "";
            var script = arguments.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && arguments.EndsWith('"') ? arguments[prefix.Length..^1] : "";
            if ((int)Get(action, "Type") != 0 || !string.Equals((string)Get(action, "Path"), Path.Combine(system, "conhost.exe"), StringComparison.OrdinalIgnoreCase) || !string.IsNullOrEmpty((string)Get(action, "WorkingDirectory")) || (int)Get(trigger, "Type") != 9 || Sid((string)Get(trigger, "UserId")) != sid ||
                !string.Equals(Path.GetDirectoryName(script), root, StringComparison.OrdinalIgnoreCase) || !ScriptShape.IsMatch(Path.GetFileName(script))) throw Changed();
            return script;
        }
        finally { for (var member = com.Count - 1; member >= 0; member--) Marshal.FinalReleaseComObject(com[member]); }
    }
    private static (string Script, TimerStartupReceipt Receipt) Owned(object found, string root, TimerStartupReceipt receipt, string sid)
    {
        var script = Native(found, root, sid);
        string hash;
        try { hash = OperationFiles.HashFile(script); }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { throw Changed(); }
        if (receipt.Phase == "created" && string.Equals(hash, receipt.ScriptHash, StringComparison.OrdinalIgnoreCase) && string.Equals(Fingerprint(found), receipt.DefinitionHash, StringComparison.OrdinalIgnoreCase)) return (script, receipt);
        if (string.Equals(hash, receipt.Next ?? (receipt.Phase == "creating" ? receipt.ScriptHash : null), StringComparison.OrdinalIgnoreCase) && string.Equals(Path.GetFileName(script), ScriptName(hash), StringComparison.OrdinalIgnoreCase))
            return (script, receipt with { Phase = "recovered", DefinitionHash = Fingerprint(found), ScriptHash = hash, Next = null });
        throw Changed();
    }
    private static void Sweep(string root, params string?[] keep)
    {
        foreach (var file in Directory.EnumerateFiles(root, "startup*.ps1").Where(file => ScriptShape.IsMatch(Path.GetFileName(file))))
        {
            try { if (!keep.Contains(OperationFiles.HashFile(file), StringComparer.OrdinalIgnoreCase)) File.Delete(file); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    private static object? GetTaskProperty(object target, string member, params object[] arguments) => InvokeTaskMember(target, member, BindingFlags.GetProperty, arguments);
    private static object? CallTaskMember(object target, string member, params object[] arguments) => InvokeTaskMember(target, member, BindingFlags.InvokeMethod, arguments);
    private static object? InvokeTaskMember(object target, string member, BindingFlags kind, params object[] arguments)
    {
        try { return target.GetType().InvokeMember(member, kind | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }

    public static TweakControlRead Read(ControlAddress address) => Read(address, out _);
    private static TweakControlRead Read(ControlAddress address, out TimerStartupReceipt? snapshot)
    {
        var target = Target(address); var receipt = Receipt(target.Root, target.Name); snapshot = receipt;
        var scheduler = ConnectScheduler(); object? found = null;
        try
        {
            found = Find(scheduler, target.Name); dynamic task = found!;
            if (found is not null)
            {
                if (receipt is null) throw new InvalidDataException("The timer startup task exists without confirmed ownership and was left intact.");
                snapshot = Owned(found, target.Root, receipt, receipt.Owner.UserSid).Receipt;
            }
            return new(address, "timer-startup:" + target.Name, OperationOwner.Current().UserSid, ControlValues.From(found is not null && (bool)task.Enabled),
                "Start the timer request at Windows sign-in", LostLease: found is null && receipt is not null);
        }
        finally { if (found is not null) Marshal.FinalReleaseComObject(found); Marshal.FinalReleaseComObject(scheduler); }
    }
    private static (string Root, string Name) Prepare(ControlAddress address)
    {
        var target = Target(address);
        if (address.Target == "system") OperationsFolder.Ensure(Path.GetDirectoryName(target.Root)!);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(target.Root);
#endif
        Directory.CreateDirectory(target.Root);
        if (address.Target == "system") OperationsFolder.RequireControlFolder(target.Root);
        return target;
    }
    public static void Write(TweakControlRead before, JsonElement desired)
    {
        var target = Prepare(before.Address);
        using var guard = Guard(target.Root);
        if (!Read(before.Address, out var snapshot).Same(before)) throw new InvalidDataException("Timer startup state changed after review.");
        Change(target, desired.GetBoolean(), snapshot);
    }
    private static void Change((string Root, string Name) target, bool enabled, TimerStartupReceipt? snapshot)
    {
        var scheduler = ConnectScheduler(); dynamic service = scheduler; object? found = null;
        try
        {
            found = Find(scheduler, target.Name);
            if (found is not null && snapshot is not { Phase: "created" or "recovered" }) throw new InvalidDataException("Timer startup ownership is incomplete.");
            if (!enabled)
            {
                var owned = found is not null;
                if (found is not null) { service.GetFolder(@"\").DeleteTask(target.Name, 0); Marshal.FinalReleaseComObject(found); found = null; }
                var retained = Find(scheduler, target.Name);
                if (retained is not null) { Marshal.FinalReleaseComObject(retained); throw new IOException("The owned startup task remains after removal."); }
                File.Delete(ReceiptPath(target.Root));
                if (owned) Sweep(target.Root);
                return;
            }
            var (assembly, dotnet, bundled) = StartupLauncher();
            if (File.Exists(Path.Combine(Path.GetDirectoryName(assembly)!, "uninstalling"))) throw new InvalidOperationException("The app is being uninstalled, so timer startup was not turned on.");
            var script = new UTF8Encoding(false).GetBytes(StartupScript(assembly, dotnet, bundled, target.Root)); var hash = OperationFiles.Hash(script);
            if (found is not null && string.Equals(snapshot!.ScriptHash, hash, StringComparison.OrdinalIgnoreCase))
            {
                if (snapshot is not { Phase: "created", Next: null }) OperationFiles.Write(ReceiptPath(target.Root), snapshot with { Phase = "created", Next = null });
                ((dynamic)found).Enabled = true; return;
            }
            var scriptPath = Path.Combine(target.Root, ScriptName(hash));
            if (!File.Exists(scriptPath)) OperationFiles.WriteBytes(scriptPath, script, replace: false);
            if (OperationFiles.HashFile(scriptPath) != hash) throw new InvalidDataException("The startup script has outside changes and was retained.");
            Step("script");
            var receipt = found is null ? new TimerStartupReceipt(OperationOwner.Current(), target.Name, "creating", "", hash) : snapshot! with { Phase = "created", Next = hash };
            OperationFiles.Write(ReceiptPath(target.Root), receipt);
            Step("receipt");
            dynamic definition = service.NewTask(0);
            try
            {
                definition.RegistrationInfo.Description = "Roo Industries timer request at Windows sign-in";
                definition.Principal.UserId = receipt.Owner.UserSid; definition.Principal.LogonType = 3; definition.Principal.RunLevel = 0;
                definition.Settings.Enabled = true; definition.Settings.ExecutionTimeLimit = "PT0S"; definition.Settings.MultipleInstances = 2;
                definition.Settings.DisallowStartIfOnBatteries = false; definition.Settings.StopIfGoingOnBatteries = false; definition.Settings.StartWhenAvailable = true;
                dynamic trigger = definition.Triggers.Create(9); trigger.UserId = receipt.Owner.UserSid;
                dynamic action = definition.Actions.Create(0);
                var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
                action.Path = Path.Combine(system, "conhost.exe");
                action.Arguments = "--headless \"" + Path.Combine(system, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + scriptPath + "\"";
                object created = service.GetFolder(@"\").RegisterTaskDefinition(target.Name, definition, found is null ? 2 : 6, receipt.Owner.UserSid, null, 3, null);
                try
                {
                    Step("task");
                    OperationFiles.Write(ReceiptPath(target.Root), receipt with { Phase = "created", DefinitionHash = Fingerprint(created), ScriptHash = hash, Next = null });
                }
                finally { Marshal.FinalReleaseComObject(created); }
            }
            finally { Marshal.FinalReleaseComObject(definition); }
            Step("commit");
            Sweep(target.Root, hash, snapshot?.ScriptHash);
        }
        finally { if (found is not null) Marshal.FinalReleaseComObject(found); Marshal.FinalReleaseComObject(scheduler); }
    }
    private static (string Assembly, string DotNet, bool Bundled) StartupLauncher()
    {
        var assembly = Assembly.GetEntryAssembly()?.Location ?? throw new InvalidDataException("The timer startup helper assembly is missing.");
        var dotnet = Environment.ProcessPath!;
        var bundled = Path.GetFileNameWithoutExtension(dotnet).Equals(Path.GetFileNameWithoutExtension(assembly), StringComparison.OrdinalIgnoreCase) && File.Exists(Path.Combine(Path.GetDirectoryName(assembly)!, "hostpolicy.dll"));
        if (!bundled && !Path.GetFileNameWithoutExtension(dotnet).Equals("dotnet", StringComparison.OrdinalIgnoreCase)) dotnet = Path.Combine(Environment.GetEnvironmentVariable("DOTNET_ROOT") ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".dotnet"), "dotnet.exe");
        if (!File.Exists(dotnet)) throw new FileNotFoundException("Install the .NET runtime or provide DOTNET_ROOT before configuring timer startup.", dotnet);
        return (assembly, dotnet, bundled);
    }
    public static string RefreshInstalled()
    {
        if (!PolicyRootSecurity.Elevated()) throw new UnauthorizedAccessException(OperationsFolder.NotAdministrator);
        return Refresh(new ControlAddress("timer-startup", "system", "enabled"));
    }
    internal static string Refresh(ControlAddress address)
    {
        var target = Target(address);
        if (!File.Exists(ReceiptPath(target.Root)) && !File.Exists(Path.Combine(target.Root, "startup.lock"))) return "timer startup is not set up";
        if (address.Target == "system") OperationsFolder.RequireControlFolder(target.Root);
        using var guard = Guard(target.Root);
        if (!File.Exists(ReceiptPath(target.Root))) return "timer startup is not set up";
        if (!Read(address, out var receipt).Value.GetBoolean()) return "timer startup is off";
        var (assembly, dotnet, bundled) = StartupLauncher();
#if GOVERNOR_TEST_HOOKS
        RefreshCheckingForTest?.Invoke();
#endif
        if (receipt is { Phase: "created", Next: null } && receipt.ScriptHash == OperationFiles.Hash(new UTF8Encoding(false).GetBytes(StartupScript(assembly, dotnet, bundled, target.Root)))) return "timer startup is current";
        Change(Prepare(address), true, receipt);
        return "refreshed: timer startup " + target.Name;
    }
    public static void RequireOwned(string root)
    {
        var address = new ControlAddress("timer-startup", TimerControl.IsSystemControl(root) ? "system" : "fixture:" + root, "enabled");
        if (!Read(address).Value.GetBoolean()) throw new InvalidDataException("An owned enabled startup task is required to start this timer session.");
    }
}
