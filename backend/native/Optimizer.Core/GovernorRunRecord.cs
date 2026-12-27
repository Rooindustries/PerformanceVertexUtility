using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace RooIndustries.Optimizer;

internal static class GovernorRunRecord
{
#pragma warning disable CA2255
    [ModuleInitializer]
#pragma warning restore CA2255
    internal static void Start()
    {
        try
        {
            var args = Environment.GetCommandLineArgs();
            if (args.Length < 3 || args[1] != "policy-run" || args[2] == "-") return;
            var request = Path.GetFullPath(args[2]);
            var folder = Path.Combine(Path.GetDirectoryName(request)!, "governor-runs");
            var processes = Lineage(Environment.ProcessId, 3);
            var record = new Dictionary<string, object?>
            {
                ["runId"] = Guid.NewGuid().ToString("N"),
                ["processId"] = Environment.ProcessId,
                ["processStartFileTimeUtc"] = processes[0]["processStartFileTimeUtc"],
                ["processes"] = processes,
                ["request"] = request,
                ["startedAtUtc"] = DateTime.UtcNow,
                ["exitCode"] = null,
            };
            Directory.CreateDirectory(folder);
            var path = Path.Combine(folder, record["runId"] + ".json");
            File.WriteAllText(path, JsonSerializer.Serialize(record));
            AppDomain.CurrentDomain.ProcessExit += (_, _) =>
            {
                record["exitCode"] = Environment.ExitCode;
                try { File.WriteAllText(path, JsonSerializer.Serialize(record)); } catch (Exception) { }
            };
        }
        catch (Exception) { }
    }

    private static List<Dictionary<string, long>> Lineage(int processId, int depth)
    {
        var found = new List<Dictionary<string, long>>();
        while (found.Count < depth)
        {
            var handle = OpenProcess(0x1000, false, processId);
            if (handle == IntPtr.Zero) break;
            try
            {
                if (!GetProcessTimes(handle, out var created, out _, out _, out _)) break;
                if (found.Count > 0 && created > found[^1]["processStartFileTimeUtc"]) break;
                found.Add(new() { ["processId"] = processId, ["processStartFileTimeUtc"] = created });
                var basic = new Basic();
                if (NtQueryInformationProcess(handle, 0, ref basic, Marshal.SizeOf<Basic>(), out _) != 0) break;
                processId = (int)basic.Parent;
            }
            finally { CloseHandle(handle); }
        }
        return found;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Basic { public IntPtr Exit, Peb, Affinity, Priority, Id, Parent; }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int processId);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(IntPtr process, out long created, out long exited, out long kernel, out long user);

    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(IntPtr process, int kind, ref Basic info, int size, out int length);
}
