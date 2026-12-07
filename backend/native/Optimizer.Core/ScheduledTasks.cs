#nullable enable
using System.Reflection;
using System.Runtime.InteropServices;

namespace RooIndustries.Optimizer;

internal static class ScheduledTasks
{
    public static bool? CanRunElseRemove(string name, bool remove, bool ended, string? start = null)
    {
        object? scheduler = null, folder = null, task = null;
        try
        {
            scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
            Call(scheduler, "Connect");
            folder = Call(scheduler, "GetFolder", @"\")!;
            task = Call(folder, "GetTask", name);
            if (task is null) return false;
            if (start is not null && !(Get(task, "Xml") is string xml && xml.Contains(start, StringComparison.Ordinal))) return false;
            var state = Get(task, "State");
            if (!ended && (state is 2 or 4 || state is 3 && Get(task, "LastTaskResult") is 0x41303)) return true;
            if (!remove) return false;
            try { Call(folder, "DeleteTask", name, 0); }
            catch (Exception error) when (error is COMException or UnauthorizedAccessException) { }
            return false;
        }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException || error is COMException { HResult: unchecked((int)0x80070002) or unchecked((int)0x80070003) }) { return false; }
        catch (Exception error) when (error is COMException or UnauthorizedAccessException or PlatformNotSupportedException or TypeLoadException) { return null; }
        finally { foreach (var item in new[] { task, folder, scheduler }) if (item is not null && Marshal.IsComObject(item)) Marshal.FinalReleaseComObject(item); }
    }

    private static object? Get(object target, string member) => target.GetType().InvokeMember(member, BindingFlags.GetProperty | BindingFlags.Public | BindingFlags.Instance, null, target, null);

    private static object? Call(object target, string member, params object[] arguments)
    {
        try { return target.GetType().InvokeMember(member, BindingFlags.InvokeMethod | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }
}
