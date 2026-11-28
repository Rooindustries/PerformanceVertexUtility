#nullable enable
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace RooIndustries.Optimizer;

public sealed partial class ProcessPolicyHost
{
    private static readonly JsonSerializerOptions CheckJson = new(OperationFiles.Json) { WriteIndented = false };
    private readonly Dictionary<string, Launch> _launches = new(StringComparer.Ordinal);
    private long _check, _checkStarted, _previousCheckStarted;
    private TimeSpan _checkProcessor;

    private sealed record Launch(long Check, long Started, long PreviousStarted, TimeSpan Processor);
    private sealed record Refusal(int Attempt, long Due);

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

    private void Seen(SnapshotProcess running)
    {
        var key = Key(running);
        if (!_launches.ContainsKey(key)) _launches[key] = new(_check, _checkStarted, _previousCheckStarted, _checkProcessor);
    }

    private void LogCheck(RunningProcess identity, List<(string Field, string Key)> fields, List<string> applied)
    {
        var refused = new Dictionary<string, Refusal>(StringComparer.Ordinal);
        foreach (var (field, key) in fields)
            if (_retries.TryGetValue(key, out var retry) && retry.Check == _check) refused[field] = new(retry.Attempt + 1, retry.RetryAt);
        var launch = _launches[Key(identity)];
        var check = new
        {
            identity.ProcessId,
            Created = identity.CreationTimeFileTimeUtc,
            Check = _check,
            FirstCheck = launch.Check,
            FirstCheckStarted = launch.Started,
            BeforeFirstCheckStarted = launch.PreviousStarted,
            Applied = applied,
            Refused = refused,
            At = Now,
            ProcessorSeconds = (ProcessorTime() - launch.Processor).TotalSeconds,
        };
        GovernorLog.Write(_store.Root, "Checked a matching process: " + JsonSerializer.Serialize(check, CheckJson));
    }
}
