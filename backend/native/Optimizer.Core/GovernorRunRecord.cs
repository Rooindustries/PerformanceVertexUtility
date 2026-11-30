using System.Diagnostics;
using System.Runtime.CompilerServices;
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
            using var self = Process.GetCurrentProcess();
            var record = new Dictionary<string, object>
            {
                ["runId"] = Guid.NewGuid().ToString("N"),
                ["processId"] = Environment.ProcessId,
                ["processStartFileTimeUtc"] = self.StartTime.ToFileTimeUtc(),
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
}
