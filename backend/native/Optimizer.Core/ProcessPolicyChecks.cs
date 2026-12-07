#nullable enable
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace RooIndustries.Optimizer;

public sealed partial class ProcessPolicyHost
{
    private readonly Dictionary<string, Launch> _launches = new(StringComparer.Ordinal);
    private long _check, _checkStarted, _previousCheckStarted;
    private TimeSpan _checkProcessor;

    private sealed record Launch(long Check, long Started, long PreviousStarted, TimeSpan Processor, long Seen);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);

    private static TimeSpan ProcessorTime() => GetProcessTimes(GetCurrentProcess(), out _, out _, out var kernel, out var user)
        ? TimeSpan.FromTicks(kernel + user)
        : throw new Win32Exception(Marshal.GetLastWin32Error());

    private void BeginCheck()
    {
        _check++;
        _previousCheckStarted = _checkStarted;
        _checkStarted = DateTime.UtcNow.ToFileTimeUtc();
        _checkProcessor = ProcessorTime();
    }

    private static IEnumerable<SnapshotProcess> Candidates(SavedProcessRule rule, Dictionary<int, SnapshotProcess> processes)
    {
        var self = Environment.ProcessId;
        var image = Path.GetFileName(rule.ExecutablePath);
        return processes.Values.Where(process => process.ProcessId != self && string.Equals(process.ImageName, image, StringComparison.OrdinalIgnoreCase));
    }

    private void Seen((SavedProcessRule Rule, string Hash)[] enabled, Dictionary<int, SnapshotProcess> processes)
    {
        var seen = Now;
        foreach (var (rule, _) in enabled)
            foreach (var key in Candidates(rule, processes).Select(Key).Where(key => !_launches.ContainsKey(key)))
                _launches[key] = new(_check, _checkStarted, _previousCheckStarted, _checkProcessor, seen);
    }

    private void LogCheck(RunningProcess identity, List<(string Field, string Key)> fields, long started, List<string> applied, long finished)
    {
        var refused = new Dictionary<string, GovernorRefusal>(StringComparer.Ordinal);
        foreach (var (field, key) in fields)
            if (_retries.TryGetValue(key, out var retry) && retry.Check == _check)
                refused[field] = new(retry.Attempt + 1, retry.Scheduled, retry.RetryAt);
        var launch = _launches[Key(identity)];
        GovernorLog.Write(_store.Root, new GovernorCheck(identity.ProcessId, identity.CreationTimeFileTimeUtc, _check, launch.Check, launch.Started, launch.PreviousStarted,
            applied.ToArray(), refused, launch.Seen, started, finished, (ProcessorTime() - launch.Processor).TotalSeconds));
    }
}
