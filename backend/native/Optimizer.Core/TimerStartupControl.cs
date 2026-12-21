#nullable enable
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

public sealed record TimerStartupFile([property: JsonRequired] string Location, [property: JsonRequired] string Hash);

public sealed record TimerStartupReceipt([property: JsonRequired] OperationOwner Owner, [property: JsonRequired] string TaskName, [property: JsonRequired] string Phase, [property: JsonRequired] string DefinitionHash, [property: JsonRequired] string ScriptHash,
    string? Script = null, string[]? Command = null, TimerStartupFile[]? Verify = null, TimerStartupReceipt? Replaces = null);

public static class TimerStartupControl
{
    private const string TaskDescription = "Roo Industries timer request at Windows sign-in";
    private const string RepairMessage = "The timer's sign-in files in the app's install folder are missing or not protected. Install the app again to repair it.";
    private static string SystemFolder => Environment.GetFolderPath(Environment.SpecialFolder.System);
    private static string LegacyPrefix => "--headless \"" + Path.Combine(SystemFolder, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"";

    private static (string Root, string Name) Target(ControlAddress address)
    {
        if (address.Property != "enabled") throw new InvalidDataException("Unknown timer startup control.");
        var root = TimerControl.Root(new("timer", address.Target, "half-millisecond"));
        var name = address.Target == "system" ? "RooIndustries.Timer." + OperationFiles.Hash(Encoding.UTF8.GetBytes(OperationOwner.Current().UserSid))[..16]
            : "RooIndustriesTweakProbe_ec3d917cb672498785218eb3d0aa790f";
        return (root, name);
    }
    private static string ReceiptPath(string root) => Path.Combine(root, "startup.json");
    private static TimerStartupReceipt? Receipt(string root, string name)
    {
        TimerStartupReceipt receipt;
        try { receipt = OperationFiles.Read<TimerStartupReceipt>(ReceiptPath(root)); }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
        receipt.Owner.Verify();
        return Valid(receipt, name);
    }
    private static TimerStartupReceipt Valid(TimerStartupReceipt receipt, string name)
    {
        static bool Complete(TimerStartupReceipt receipt, string name) => receipt.TaskName == name && receipt.Phase is "creating" or "created" or "removing" && Digest(receipt.ScriptHash) &&
            (receipt.Phase == "created" ? Digest(receipt.DefinitionHash) : receipt.DefinitionHash == "");
        if (!Complete(receipt, name) || receipt.Replaces is { } prior && (receipt.Phase == "created" || prior.Phase != "created" || prior.Replaces is not null || prior.Owner != receipt.Owner || !Complete(prior, name)))
            throw new InvalidDataException("Timer startup ownership is incomplete.");
        static TimerStartupReceipt Upper(TimerStartupReceipt receipt) => receipt with { DefinitionHash = receipt.DefinitionHash.ToUpperInvariant(), ScriptHash = receipt.ScriptHash.ToUpperInvariant() };
        return Upper(receipt) with { Replaces = receipt.Replaces is { } replaced ? Upper(replaced) : null };
    }
    private static bool Digest(string value) => value is { Length: 64 } && value.All(char.IsAsciiHexDigit);
    private static object ConnectScheduler()
    {
        var scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        try { CallTaskMember(scheduler, "Connect"); return scheduler; }
        catch { Marshal.FinalReleaseComObject(scheduler); throw; }
    }

    internal static string ShippedScript(string install) => Path.Combine(install, "backend", "scripts", "Start-RooIndustriesTimer.ps1");
    private static string? NeedsRepair(string script, IEnumerable<string> helpers)
    {
        if (!File.Exists(script) || !helpers.All(File.Exists)) return RepairMessage;
        try { RuntimeEnvironment.RequireProtectedScript(script); return null; }
        catch (UnauthorizedAccessException) { return RepairMessage; }
    }
    internal static string TaskArguments(string script) => string.Join(' ', new[] { "--headless", RuntimeEnvironment.PowerShellExecutable, "-WindowStyle", "Hidden" }
        .Concat(RuntimeEnvironment.PowerShellArguments(script)).Select(value => value.Contains(' ') ? "\"" + value + "\"" : value));
    internal static string RootArgument(string root) => Convert.ToHexString(Encoding.BigEndianUnicode.GetBytes(root));
    private static string TaskArguments(string script, string root) => TaskArguments(script) + " " + RootArgument(root);

    private static string LegacyScript(string assembly, string launcher, bool bundled, string root, bool earlier, Func<string, string> digest)
    {
        Func<string, string> literal = earlier ? value => "'" + value.Replace("'", "''", StringComparison.Ordinal) + "'"
            : value => value.All(char.IsAscii) ? RuntimeEnvironment.PowerShellLiteral(value) : "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value)) + "')))";
        string Verify(string file) => "if((Get-FileHash -LiteralPath " + literal(file) + " -Algorithm SHA256).Hash -cne " + digest(file) + "){throw 'The timer helper changed; review its startup registration again.'}\n";
        return "$ErrorActionPreference='Stop'\n" + Verify(assembly) + (bundled ? Verify(launcher) : "") + "& " + literal(launcher) + (bundled ? "" : " " + literal(assembly)) + " '--timer-autostart' " + literal(root) + "\nexit $LASTEXITCODE\n";
    }
    private static (string[] Command, string[] Verify) Shape((string Assembly, string Launcher, bool Bundled) host) =>
        host.Bundled ? ([host.Launcher], [host.Assembly, host.Launcher]) : ([host.Launcher, host.Assembly], [host.Assembly]);
    private static bool LegacyBytes(byte[] bytes, (string Assembly, string Launcher, bool Bundled) host, string root)
    {
        string text;
        try { text = new UTF8Encoding(false, true).GetString(bytes); }
        catch (DecoderFallbackException) { return false; }
        return new[] { false, true }.Any(earlier => Regex.IsMatch(text, "^" + Regex.Escape(LegacyScript(host.Assembly, host.Launcher, host.Bundled, root, earlier, _ => "\u0001"))
            .Replace("\u0001", "'[0-9A-F]{64}'", StringComparison.Ordinal) + "\\z", RegexOptions.CultureInvariant));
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

    private static TimerStartupReceipt CheckOwnership(object registered, TimerStartupReceipt receipt, string root, string sid, string install, (string Assembly, string Launcher, bool Bundled)? host)
    {
        if (receipt.Replaces is { } prior && string.Equals(Fingerprint(registered), prior.DefinitionHash, StringComparison.OrdinalIgnoreCase)) receipt = prior;
        var confirmed = receipt.Phase == "created";
        if (receipt.Owner.Machine != Environment.MachineName || receipt.Owner.UserSid != sid || receipt.TaskName != (string)GetTaskProperty(registered, "Name")!)
            throw new InvalidDataException("The timer receipt does not match its Windows owner and task.");
        using (new RooIndustries.Storage.Publication(ReceiptPath(root)))
        using (var receiptFile = NativeFiles.OpenFile(ReceiptPath(root)))
            if (NativeFiles.Info(receiptFile).Links != 1) throw new InvalidDataException("The timer startup receipt has another hard link.");
        var com = new List<object>();
        object ReadCom(object target, string member, params object[] arguments)
        {
            var value = GetTaskProperty(target, member, arguments);
            if (value is null) return null!;
            if (Marshal.IsComObject(value) && !com.Any(prior => ReferenceEquals(prior, value))) com.Add(value);
            return value;
        }
        string arguments;
        try
        {
            var definition = ReadCom(registered, "Definition");
            var principal = ReadCom(definition, "Principal");
            var actions = ReadCom(definition, "Actions");
            var triggers = ReadCom(definition, "Triggers");
            static string Sid(string value)
            {
                try { return new SecurityIdentifier(value).Value; }
                catch (ArgumentException) { return ((SecurityIdentifier)new NTAccount(value).Translate(typeof(SecurityIdentifier))).Value; }
            }
            if ((string)ReadCom(ReadCom(definition, "RegistrationInfo"), "Description") != TaskDescription || Sid((string)ReadCom(principal, "UserId")) != sid || (int)ReadCom(principal, "LogonType") != 3 || (int)ReadCom(principal, "RunLevel") != 0 || (int)ReadCom(actions, "Count") != 1 || (int)ReadCom(triggers, "Count") != 1) throw new InvalidDataException("The timer principal or description differs from the native definition.");
            var action = ReadCom(actions, "Item", 1); var trigger = ReadCom(triggers, "Item", 1);
            arguments = (string)ReadCom(action, "Arguments");
            if ((int)ReadCom(action, "Type") != 0 || !string.Equals((string)ReadCom(action, "Path"), Path.Combine(SystemFolder, "conhost.exe"), StringComparison.OrdinalIgnoreCase) || !string.IsNullOrEmpty((string)ReadCom(action, "WorkingDirectory")) || (int)ReadCom(trigger, "Type") != 9 || Sid((string)ReadCom(trigger, "UserId")) != sid) throw new InvalidDataException("The timer action or trigger differs from the native definition.");
        }
        finally { for (var member = com.Count - 1; member >= 0; member--) Marshal.FinalReleaseComObject(com[member]); }
        var helper = host ?? StartupLauncher();
        if (receipt.Script is null)
        {
            var scriptPath = Path.Combine(root, "startup.ps1");
            if (!string.Equals(arguments, LegacyPrefix + scriptPath + "\"", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The timer action or trigger differs from the native definition.");
            using var publication = new RooIndustries.Storage.Publication(scriptPath);
            using var scriptFile = NativeFiles.OpenFile(scriptPath);
            if (NativeFiles.Info(scriptFile).Links != 1) throw new InvalidDataException("The timer startup script has another hard link.");
            var bytes = File.ReadAllBytes(scriptPath);
            if (!string.Equals(OperationFiles.Hash(bytes), receipt.ScriptHash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The timer startup script hash differs from its receipt.");
            if (!LegacyBytes(bytes, helper, Path.GetDirectoryName(arguments[LegacyPrefix.Length..^1])!)) throw new InvalidDataException("The timer startup script bytes differ from this install.");
        }
        else
        {
            var prefix = TaskArguments(receipt.Script) + " ";
            string? named = null;
            try { if (arguments.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) named = new UnicodeEncoding(true, false, true).GetString(Convert.FromHexString(arguments[prefix.Length..])); }
            catch (Exception error) when (error is FormatException or DecoderFallbackException) { }
            var shape = Shape(helper);
            if (!string.Equals(receipt.Script, ShippedScript(install), StringComparison.OrdinalIgnoreCase) || receipt.Command is not { } command || !command.SequenceEqual(shape.Command, StringComparer.OrdinalIgnoreCase) ||
                receipt.Verify is not { } verify || !verify.Select(file => file?.Location).SequenceEqual(shape.Verify, StringComparer.OrdinalIgnoreCase) || !verify.All(file => Digest(file.Hash)) || !string.Equals(named, root, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("The timer action differs from this install's startup script.");
        }
        if (confirmed && !string.Equals(Fingerprint(registered), receipt.DefinitionHash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("The timer task fingerprint differs from its receipt.");
        return receipt;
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
                            using var guard = OperationFiles.Lock(Path.Combine(root, "startup"));
                            var receiptPath = ReceiptPath(root);
                            if (!File.Exists(receiptPath) || !PolicyRootSecurity.AdministratorOnlyEntry(receiptPath, false)) { older = true; continue; }
                            var receipt = Valid(OperationFiles.Read<TimerStartupReceipt>(receiptPath), name);
                            var scriptPath = Path.Combine(root, "startup.ps1");
                            if ((receipt.Script is null || receipt.Replaces is { Script: null } && File.Exists(scriptPath)) && !PolicyRootSecurity.AdministratorOnlyEntry(scriptPath, false)) { older = true; continue; }
                            var binary = Path.Combine(install, "backend", "bin", "optimizer");
                            var assembly = Path.Combine(binary, "Optimizer.Host.dll"); var launcher = Path.Combine(binary, "Optimizer.Host.exe");
                            if (!PolicyRootSecurity.AdministratorOnlyEntry(install, true) || !PolicyRootSecurity.AdministratorOnlyEntry(binary, true) || !PolicyRootSecurity.AdministratorOnlyEntry(assembly, false) || !PolicyRootSecurity.AdministratorOnlyEntry(launcher, false)) throw new InvalidDataException("The installed timer helper files are not administrator-owned plain files.");
                            CheckOwnership(found, receipt, root, candidate.Sid!, install, (assembly, launcher, true));
                            if (rootLease.Moved || operationLease.Moved) throw new IOException("The timer recovery folder moved while its ownership was checked.");
                            CallTaskMember(folder, "DeleteTask", name, 0);
                            var remaining = Find(scheduler, name);
                            if (remaining is not null) { Marshal.FinalReleaseComObject(remaining); throw new IOException("The owned timer task remains after removal."); }
                            messages.Add("removed: timer task " + name); removed = true; break;
                        }
                        catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or InvalidOperationException or JsonException or ArgumentException or COMException or IdentityNotMappedException)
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

    private static object? GetTaskProperty(object target, string member, params object[] arguments) => InvokeTaskMember(target, member, BindingFlags.GetProperty, arguments);
    private static object? CallTaskMember(object target, string member, params object[] arguments) => InvokeTaskMember(target, member, BindingFlags.InvokeMethod, arguments);
    private static object? InvokeTaskMember(object target, string member, BindingFlags kind, params object[] arguments)
    {
        try { return target.GetType().InvokeMember(member, kind | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }

    public static TweakControlRead Read(ControlAddress address)
    {
        var target = Target(address); var receipt = Receipt(target.Root, target.Name);
        var scheduler = ConnectScheduler(); object? found = null; var incomplete = false; TimerStartupReceipt? proof = null;
        try
        {
            found = Find(scheduler, target.Name); dynamic task = found!;
            if (found is not null)
            {
                if (receipt is null) throw new InvalidDataException("The timer startup task exists without confirmed ownership and was left intact.");
                incomplete = receipt.Phase != "created";
                try { proof = CheckOwnership(found, receipt, target.Root, OperationOwner.Current().UserSid, RuntimeEnvironment.InstallFolder(), null); }
                catch (Exception error) when (error is InvalidDataException or FileNotFoundException or DirectoryNotFoundException or IdentityNotMappedException)
                {
                    if (incomplete) throw new InvalidDataException("The timer startup task exists without confirmed ownership and was left intact.");
                    throw new TweakResourceChangedException("The timer startup task or its script changed and was left intact.");
                }
            }
            var on = found is not null && !incomplete && (bool)task.Enabled;
            return new(address, "timer-startup:" + target.Name, OperationOwner.Current().UserSid, ControlValues.From(on),
                "Start the timer request at Windows sign-in", LostLease: (found is null && receipt is not null) || incomplete,
                NeedsRepair: on && proof is { Script: { } script, Verify: { } verify } ? NeedsRepair(script, verify.Select(file => file.Location)) : null);
        }
        finally { if (found is not null) Marshal.FinalReleaseComObject(found); Marshal.FinalReleaseComObject(scheduler); }
    }
    private static TimerStartupReceipt Planned(string name, string root)
    {
        var script = ShippedScript(RuntimeEnvironment.InstallFolder());
        if (!File.Exists(script)) throw new InvalidDataException(RepairMessage);
        RuntimeEnvironment.RequireProtectedScript(script);
        if (TaskArguments(script).Count(character => character == '%') > 1) throw new InvalidDataException("The app's install folder " + Path.GetDirectoryName(script) + " has more than one % sign, which Windows reads as a variable when the sign-in task starts. Install the app again into a folder without them.");
        var shape = Shape(StartupLauncher());
        return new(OperationOwner.Current(), name, "creating", "", OperationFiles.HashFile(script), script, shape.Command, shape.Verify.Select(file => new TimerStartupFile(file, OperationFiles.HashFile(file))).ToArray());
    }
    private static bool Current(TimerStartupReceipt? existing, TimerStartupReceipt planned) => existing is { Phase: "created", Script: { } script, Command: { } command, Verify: { } verify } &&
        string.Equals(script, planned.Script, StringComparison.OrdinalIgnoreCase) && existing.ScriptHash == planned.ScriptHash && command.SequenceEqual(planned.Command!) && verify.SequenceEqual(planned.Verify!);
    private static FileStream Lock(ControlAddress address, string root)
    {
        if (address.Target == "system") OperationsFolder.Ensure(Path.GetDirectoryName(root)!);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(root);
#endif
        Directory.CreateDirectory(root);
        if (address.Target == "system") OperationsFolder.RequireControlFolder(root);
        return OperationFiles.Lock(Path.Combine(root, "startup"));
    }
    public static void Write(TweakControlRead before, JsonElement desired)
    {
        var unwritten = true;
        try
        {
            var target = Target(before.Address);
            var planned = desired.GetBoolean() ? Planned(target.Name, target.Root) : null;
            using var guard = Lock(before.Address, target.Root);
            var now = Read(before.Address);
            if (!now.Unchanged(before)) throw new InvalidDataException("Timer startup state changed after review.");
            unwritten = false;
            Change(target, planned);
        }
        catch (Exception error) when (unwritten) { error.Data[ControlExecution.Unwritten] = true; throw; }
    }
    private static void Change((string Root, string Name) target, TimerStartupReceipt? planned)
    {
        var existing = Receipt(target.Root, target.Name);
        var receiptPath = ReceiptPath(target.Root);
        var scheduler = ConnectScheduler(); dynamic service = scheduler; object? found = null;
        try
        {
            found = Find(scheduler, target.Name);
            var proof = found is null ? null : CheckOwnership(found, existing!, target.Root, OperationOwner.Current().UserSid, RuntimeEnvironment.InstallFolder(), null);
            var prior = existing?.Phase == "created" ? existing : existing?.Replaces;
            var legacy = existing is { Script: null } ? existing : existing?.Replaces;
            var scriptPath = Path.Combine(target.Root, "startup.ps1");
            void Delete()
            {
                if (found is null) return;
                service.GetFolder(@"\").DeleteTask(target.Name, 0); Marshal.FinalReleaseComObject(found); found = null;
                var retained = Find(scheduler, target.Name);
                if (retained is not null) { Marshal.FinalReleaseComObject(retained); throw new IOException("The owned startup task remains after removal."); }
            }
            if (planned is not null && found is not null && proof!.Phase == "created" && string.Equals(proof.Script, planned.Script, StringComparison.OrdinalIgnoreCase))
            {
                ((dynamic)found).Enabled = true;
                if (!Current(existing, planned)) OperationFiles.Write(receiptPath, planned with { Phase = "created", DefinitionHash = Fingerprint(found) });
                return;
            }
            using var script = File.Exists(scriptPath) ? FileLease.Open(scriptPath, writable: true) : null;
            var removable = script is { HasExtraData: false } ? script : null;
            if (removable is not null && (legacy is not { Script: null } || !removable.MatchesPlainFile(legacy.ScriptHash)))
                throw ControlExecution.Refused(new InvalidDataException("The startup script has outside changes and was retained."));
            if (planned is null)
            {
                if (existing is { Phase: not "removing" }) OperationFiles.Write(receiptPath, existing with { Phase = "removing", DefinitionHash = "" });
                Delete();
                if (removable is not null) FileCleanupEngine.DeleteAndVerify(removable);
                OperationFiles.Retire(receiptPath);
                return;
            }
            if (!ReferenceEquals(proof, prior)) Delete();
            if (removable is not null && !ReferenceEquals(legacy, prior)) FileCleanupEngine.DeleteAndVerify(removable);
            OperationFiles.Write(receiptPath, planned with { Replaces = prior });
            Delete();
            if (removable is not null && ReferenceEquals(legacy, prior)) FileCleanupEngine.DeleteAndVerify(removable);
            dynamic definition = service.NewTask(0);
            try
            {
                definition.RegistrationInfo.Description = TaskDescription;
                definition.Principal.UserId = planned.Owner.UserSid; definition.Principal.LogonType = 3; definition.Principal.RunLevel = 0;
                definition.Settings.Enabled = true; definition.Settings.ExecutionTimeLimit = "PT0S"; definition.Settings.MultipleInstances = 2;
                definition.Settings.DisallowStartIfOnBatteries = false; definition.Settings.StopIfGoingOnBatteries = false; definition.Settings.StartWhenAvailable = true;
                dynamic trigger = definition.Triggers.Create(9); trigger.UserId = planned.Owner.UserSid;
                dynamic action = definition.Actions.Create(0);
                action.Path = Path.Combine(SystemFolder, "conhost.exe");
                action.Arguments = TaskArguments(planned.Script!, target.Root);
                object created = service.GetFolder(@"\").RegisterTaskDefinition(target.Name, definition, 2, planned.Owner.UserSid, null, 3, null);
                try { OperationFiles.Write(receiptPath, planned with { Phase = "created", DefinitionHash = Fingerprint(created) }); }
                finally { Marshal.FinalReleaseComObject(created); }
            }
            finally { Marshal.FinalReleaseComObject(definition); }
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
        return Refresh(new("timer-startup", "system", "enabled"));
    }
    public static string? InstalledRefreshStatus()
    {
        if (!PolicyRootSecurity.Elevated()) throw new UnauthorizedAccessException(OperationsFolder.NotAdministrator);
        var address = new ControlAddress("timer-startup", "system", "enabled");
        var target = Target(address);
        if (!PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(OperationsFolder.DefaultRoot))) return null;
        try
        {
            using var lease = OperationsFolder.Lease(OperationsFolder.DefaultRoot);
            OperationsFolder.RequireControlFolder(target.Root);
            using var guard = OperationFiles.Lock(Path.Combine(target.Root, "startup"));
            return RefreshStatus(address, target, out _);
        }
        catch (UnauthorizedAccessException) { return null; }
    }
    internal static string Refresh(ControlAddress address)
    {
        var target = Target(address);
        if (!File.Exists(ReceiptPath(target.Root))) return "timer startup is not set up";
        using var guard = Lock(address, target.Root);
        if (RefreshStatus(address, target, out var planned) is { } status) return status;
        Change(target, planned);
        return (planned is null ? "removed: " : "refreshed: ") + "timer startup " + target.Name;
    }
    private static string? RefreshStatus(ControlAddress address, (string Root, string Name) target, out TimerStartupReceipt? planned)
    {
        planned = null;
        var before = Read(address);
        var receipt = Receipt(target.Root, target.Name);
        if (receipt is null) return "timer startup is not set up";
        if (receipt.Phase == "removing") return null;
        if (receipt.Phase != "creating" && !before.Value.GetBoolean()) return "timer startup is off";
        if ((before.NeedsRepair ?? NeedsRepair(ShippedScript(RuntimeEnvironment.InstallFolder()), [])) is { } repair) return "timer startup needs repair: " + repair;
        planned = Planned(target.Name, target.Root);
        return Current(receipt, planned) ? "timer startup is current" : null;
    }
    public static void RequireOwned(string root)
    {
        var address = new ControlAddress("timer-startup", TimerControl.IsSystemControl(root) ? "system" : "fixture:" + root, "enabled");
        if (!Read(address).Value.GetBoolean()) throw new InvalidDataException("An owned enabled startup task is required to start this timer session.");
    }
}
