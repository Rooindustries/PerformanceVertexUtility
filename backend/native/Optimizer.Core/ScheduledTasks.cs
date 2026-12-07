#nullable enable
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Xml.Linq;

namespace RooIndustries.Optimizer;

internal static class ScheduledTasks
{
    // True when the task exists in Task Scheduler's root folder, false when Task Scheduler says it doesn't, null when it couldn't be read.
    public static bool? Registered(string name)
    {
        try { return Use(name, (_, task) => task is not null); }
        catch (Exception error) when (error is COMException or UnauthorizedAccessException or PlatformNotSupportedException or TypeLoadException) { return null; }
    }

    public static string? Token(string name) => Use(name, (_, task) =>
    {
        if (task is null) return null;
        var arguments = XDocument.Parse((string)Call(task, "Xml")!).Descendants().FirstOrDefault(item => item.Name.LocalName == "Arguments")?.Value ?? "";
        return Regex.Match(arguments, "\\?([0-9a-f]{32})\"?\\s*$") is { Success: true } match ? match.Groups[1].Value : "";
    });

    public static void Delete(string name) => Use(name, (folder, task) =>
    {
        try { if (task is not null) Call(folder, "DeleteTask", name, 0); }
        catch (Exception error) when (Missing(error)) { }
        return 0;
    });

    private static T Use<T>(string name, Func<object, object?, T> use)
    {
        object? scheduler = null, folder = null, task = null;
        try
        {
            scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true)!)!;
            Call(scheduler, "Connect");
            folder = Call(scheduler, "GetFolder", @"\")!;
            try { task = Call(folder, "GetTask", name); }
            catch (Exception error) when (Missing(error)) { }
            return use(folder, task);
        }
        finally { foreach (var item in new[] { task, folder, scheduler }) if (item is not null && Marshal.IsComObject(item)) Marshal.FinalReleaseComObject(item); }
    }

    private static bool Missing(Exception error) => error is FileNotFoundException or DirectoryNotFoundException || error is COMException { HResult: unchecked((int)0x80070002) or unchecked((int)0x80070003) };

    private static object? Call(object target, string member, params object[] arguments)
    {
        try { return target.GetType().InvokeMember(member, BindingFlags.InvokeMethod | BindingFlags.GetProperty | BindingFlags.Public | BindingFlags.Instance, null, target, arguments); }
        catch (TargetInvocationException error) when (error.InnerException is { } inner) { throw inner; }
    }
}
