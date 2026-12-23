using System;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public static class DataFolderGate
{
    public static bool Open(BackendLocator locator)
    {
        TimerControl.HostsWorker = false;
        RooIndustries.Optimizer.RuntimeEnvironment.Sanitize();
        try { RooIndustries.Optimizer.RuntimeEnvironment.PinProfile(); }
        catch (InvalidOperationException error)
        {
            MessageBox(IntPtr.Zero, "The app could not open its data folder, so it closed without reading it.\n\n" + error.Message, "Performance Vertex Utility", 0x10);
            Environment.Exit(1);
        }
        if (!PolicyRootSecurity.Elevated()) return AppLog.Enable();
        var problem = Attempt(() => Protected(locator), out var enabled);
        if (problem is null) return enabled;
        MessageBox(IntPtr.Zero, "The app could not open its data folder, so it closed without reading it.\n\n" + problem, "Performance Vertex Utility", 0x10);
        Environment.Exit(1);
        return false;
    }

    internal static string? Attempt(Func<string> protect, out bool enabled)
    {
        enabled = false;
        try { enabled = Opened(protect()); return null; }
        catch (Exception error) { return error.Message; }
    }

    private static string Protected(BackendLocator locator)
    {
        if (!DataFolder.ResumePending)
        {
            try { return DataFolder.Require(); }
            catch (UnauthorizedAccessException) { }
        }
        using var preparing = new PreparingWindow(TimeSpan.FromSeconds(1));
        try { Task.Run(() => new OptimizerService(locator).SecureDataFolderAsync(preparing.Report)).GetAwaiter().GetResult(); }
        catch (Exception error) when (DataFolder.Secured(DataFolder.Root))
        {
            AppLog.Enable();
            AppLog.Write("helper", "What setup or a folder move interrupted could not be resumed: " + error.Message);
        }
        return DataFolder.Require();
    }

    private static bool Opened(string root)
    {
        if (PolicyRootSecurity.Elevated() && DataFolder.RecoveryNotice(root) is { } notice)
        {
            MessageBox(IntPtr.Zero, notice, "Performance Vertex Utility", 0x40);
            DataFolder.AcknowledgeRecoveryNotice(root, notice);
        }
        var temporary = Directory.CreateDirectory(Path.Combine(root, "temp"));
        foreach (var entry in temporary.EnumerateFileSystemInfos().Where(entry => entry.LastWriteTimeUtc < DateTime.UtcNow.AddDays(-1)))
        {
            try { if (entry is DirectoryInfo folder) folder.Delete(true); else entry.Delete(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        Environment.SetEnvironmentVariable("TEMP", temporary.FullName);
        Environment.SetEnvironmentVariable("TMP", temporary.FullName);
        return AppLog.Enable();
    }

    [DllImport("user32.dll", EntryPoint = "MessageBoxW", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr owner, string text, string caption, uint type);
}
