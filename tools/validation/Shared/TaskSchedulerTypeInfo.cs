using System.Reflection;
using System.Runtime.InteropServices;

public static class RooIndustriesTaskSchedulerTypeInfo
{
    public static void Load(string name, string sid)
    {
        var scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
        object? folder = null;
        try
        {
            Call(scheduler, "Connect");
            folder = Call(scheduler, "GetFolder", @"\")!;
            Load(scheduler, folder, name, sid);
        }
        finally { if (folder is not null) Marshal.FinalReleaseComObject(folder); Marshal.FinalReleaseComObject(scheduler); }
    }

    public static void Load(object scheduler, object folder, string name, string sid)
    {
        var parts = new List<object>();
        object Own(object value) { if (!parts.Any(item => ReferenceEquals(item, value))) parts.Add(value); return value; }
        object Part(object target, string member, params object?[] arguments) => Own(Get(target, member, arguments)!);
        object? Find()
        {
            try { return Own(Call(folder, "GetTask", name)!); }
            catch (COMException error) when (error.HResult == unchecked((int)0x80070002)) { return null; }
            catch (FileNotFoundException) { return null; }
        }
        var registered = false;
        string? xml = null, sddl = null;
        try
        {
            var definition = Own(Call(scheduler, "NewTask", 0)!);
            Set(Part(definition, "RegistrationInfo"), "Description", "Roo Industries timer fixture metadata warm-up");
            var principal = Part(definition, "Principal");
            Set(principal, "UserId", sid); Set(principal, "LogonType", 3); Set(principal, "RunLevel", 0);
            var settings = Part(definition, "Settings");
            Set(settings, "Enabled", false); Set(settings, "ExecutionTimeLimit", "PT0S"); Set(settings, "MultipleInstances", 2);
            Set(settings, "DisallowStartIfOnBatteries", false); Set(settings, "StopIfGoingOnBatteries", false); Set(settings, "StartWhenAvailable", true);
            var trigger = Own(Call(Part(definition, "Triggers"), "Create", 9)!); Set(trigger, "UserId", sid);
            var action = Own(Call(Part(definition, "Actions"), "Create", 0)!);
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            Set(action, "Path", Path.Combine(system, "cmd.exe")); Set(action, "Arguments", "/d /c exit 0"); Set(action, "WorkingDirectory", system);
            registered = true;
            var task = Own(Call(folder, "RegisterTaskDefinition", name, definition, 2, sid, null, 3, null)!);
            xml = (string)Get(task, "Xml")!;
            sddl = (string)Call(task, "GetSecurityDescriptor", 7)!;
            if ((bool)Get(task, "Enabled")!) throw new InvalidOperationException("The metadata warm-up task was enabled unexpectedly.");
            var tasks = Own(Call(folder, "GetTasks", 1)!);
            object? listed = null;
            for (var index = 1; index <= (int)Get(tasks, "Count")!; index++)
            {
                var item = Part(tasks, "Item", index);
                if ((string)Get(item, "Name")! == name) { listed = item; break; }
            }
            if (listed is null) throw new InvalidOperationException("The metadata warm-up task was not in its native collection.");
            var actual = Part(listed, "Definition");
            _ = Get(Part(actual, "RegistrationInfo"), "Description");
            var actualPrincipal = Part(actual, "Principal");
            foreach (var property in new[] { "UserId", "LogonType", "RunLevel" }) _ = Get(actualPrincipal, property);
            var actions = Part(actual, "Actions"); var triggers = Part(actual, "Triggers");
            _ = Get(actions, "Count"); _ = Get(triggers, "Count");
            var actualAction = Part(actions, "Item", 1); var actualTrigger = Part(triggers, "Item", 1);
            foreach (var property in new[] { "Type", "Path", "Arguments", "WorkingDirectory" }) _ = Get(actualAction, property);
            foreach (var property in new[] { "Type", "UserId" }) _ = Get(actualTrigger, property);
            _ = Get(Part(actual, "Settings"), "Enabled");
        }
        finally
        {
            try
            {
                if (registered && Find() is { } live)
                {
                    if (xml is null || (string)Get(live, "Xml")! != xml || (string)Call(live, "GetSecurityDescriptor", 7)! != sddl)
                        throw new InvalidOperationException("The metadata warm-up task " + name + " could not be proven unchanged and was kept.");
                    Call(folder, "DeleteTask", name, 0);
                    if (Find() is not null) throw new InvalidOperationException("The metadata warm-up task remains after removal.");
                }
            }
            finally { foreach (var part in parts.AsEnumerable().Reverse()) Marshal.FinalReleaseComObject(part); }
        }
    }

    internal static object? Get(object target, string member, params object?[] arguments) =>
        Invoke(target, member, BindingFlags.GetProperty, arguments);
    internal static object? Set(object target, string member, object value) =>
        Invoke(target, member, BindingFlags.SetProperty, value);
    internal static object? Call(object target, string member, params object?[] arguments) =>
        Invoke(target, member, BindingFlags.InvokeMethod, arguments);
    private static object? Invoke(object target, string member, BindingFlags kind, params object?[] arguments)
    {
        try { return target.GetType().InvokeMember(member, kind | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }
}
