using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

if (args[0] == "interrupt") return Interrupter.Run(int.Parse(args[1]), args[2..]);
var address = new ControlAddress("timer-startup", "system", "enabled");
var (root, name) = ((string, string))Hidden("Target", address);
var receiptPath = Path.Combine(root, "startup.json");
var scriptPath = Path.Combine(root, "startup.ps1");
switch (args[0])
{
    case "state":
        Console.WriteLine(JsonSerializer.Serialize(State()));
        return 0;
    case "age":
        var aged = OperationFiles.Temporaries(receiptPath).ToArray();
        foreach (var file in aged) File.SetLastWriteTimeUtc(file, DateTime.UtcNow.AddMinutes(-1));
        Console.WriteLine("aged=" + aged.Length);
        return 0;
    case "earlier":
        Earlier(args[1] == "quote", args.Length > 2 ? args[2] : "created");
        return 0;
    case "refresh":
        Interrupter.Begin();
        Console.WriteLine(TimerStartupControl.RefreshInstalled());
        return 0;
    default:
        var store = new WindowsControlStore();
        var before = store.Read(address);
        Interrupter.Begin();
        store.Write(before, ControlValues.From(args[0] == "on"));
        return 0;
}

object Hidden(string member, params object[] arguments) => typeof(TimerStartupControl).GetMethod(member, BindingFlags.NonPublic | BindingFlags.Static)!.Invoke(null, arguments)!;

object Com(object target, string member, BindingFlags kind = BindingFlags.GetProperty, params object[] arguments)
{
    try { return target.GetType().InvokeMember(member, kind, null, target, arguments)!; }
    catch (TargetInvocationException failure) when (failure.InnerException is { } inner) { throw inner; }
}

object Scheduler()
{
    var scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
    Com(scheduler, "Connect", BindingFlags.InvokeMethod);
    return scheduler;
}

object State()
{
    string? error = null; var on = false; var lost = false;
    try { var read = TimerStartupControl.Read(address); on = read.Value.GetBoolean(); lost = read.LostLease; }
    catch (Exception failure) { error = failure.GetType().Name + ": " + failure.Message; }
    var (phase, receipt) = ("", "");
    if (File.Exists(receiptPath))
        try { phase = OperationFiles.Read<TimerStartupReceipt>(receiptPath).Phase; receipt = OperationFiles.Hash(File.ReadAllBytes(receiptPath)); }
        catch (Exception failure) { phase = "unreadable: " + failure.Message; }
    object? task = null;
    try { task = Com(Com(Scheduler(), "GetFolder", BindingFlags.InvokeMethod, @"\"), "GetTask", BindingFlags.InvokeMethod, name); }
    catch (Exception failure) when (failure is FileNotFoundException || failure is COMException { HResult: unchecked((int)0x80070002) }) { }
    var arguments = task is null ? "" : (string)Com(Com(Com(Com(task, "Definition"), "Actions"), "Item", BindingFlags.GetProperty, 1), "Arguments");
    return new { error, on, lost, phase, receipt, pending = OperationFiles.Temporaries(receiptPath).Count(), root, name, task = task is not null, enabled = task is not null && (bool)Com(task, "Enabled"), arguments, script = File.Exists(scriptPath) };
}

void Earlier(bool quote, string phase)
{
    OperationsFolder.Ensure(Path.GetDirectoryName(root)!);
    Directory.CreateDirectory(root);
    var (assembly, launcher, bundled) = ((string, string, bool))Hidden("StartupLauncher");
    var bytes = new UTF8Encoding(false).GetBytes(RooIndustriesEarlierTimerScript.Text(assembly, launcher, bundled, root, quote, file => "'" + OperationFiles.HashFile(file) + "'"));
    File.WriteAllBytes(scriptPath, bytes);
    var owner = OperationOwner.Current();
    if (phase != "created") { OperationFiles.Write(receiptPath, new TimerStartupReceipt(owner, name, phase, "", OperationFiles.Hash(bytes))); return; }
    var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
    dynamic service = Scheduler();
    dynamic definition = service.NewTask(0);
    definition.RegistrationInfo.Description = "Roo Industries timer request at Windows sign-in";
    definition.Principal.UserId = owner.UserSid; definition.Principal.LogonType = 3; definition.Principal.RunLevel = 0;
    definition.Settings.Enabled = true; definition.Settings.ExecutionTimeLimit = "PT0S"; definition.Settings.MultipleInstances = 2;
    definition.Settings.DisallowStartIfOnBatteries = false; definition.Settings.StopIfGoingOnBatteries = false; definition.Settings.StartWhenAvailable = true;
    dynamic trigger = definition.Triggers.Create(9); trigger.UserId = owner.UserSid;
    dynamic action = definition.Actions.Create(0);
    action.Path = Path.Combine(system, "conhost.exe");
    action.Arguments = "--headless \"" + Path.Combine(system, @"WindowsPowerShell\v1.0\powershell.exe") + "\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + scriptPath + "\"";
    object created = service.GetFolder(@"\").RegisterTaskDefinition(name, definition, 2, owner.UserSid, null, 3, null);
    OperationFiles.Write(receiptPath, new TimerStartupReceipt(owner, name, "created", (string)Hidden("Fingerprint", created), OperationFiles.Hash(bytes)));
}
