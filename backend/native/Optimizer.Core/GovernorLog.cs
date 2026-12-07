#nullable enable
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace RooIndustries.Optimizer;

public enum GovernorException
{
    Other, IOException, FileNotFoundException, DirectoryNotFoundException, PathTooLongException, DriveNotFoundException, EndOfStreamException,
    UnauthorizedAccessException, InvalidDataException, JsonException, InvalidOperationException, ArgumentException, ArgumentNullException,
    ArgumentOutOfRangeException, FormatException, NotSupportedException, TimeoutException, OverflowException, Win32Exception, COMException,
    ObjectDisposedException, OperationCanceledException, KeyNotFoundException, NullReferenceException, OutOfMemoryException, AbandonedMutexException,
}

public enum GovernorRecordKind { ApplyOnce, CpuSelection, BackgroundPriorities, GamePriority, BackgroundLimits }

public enum GovernorDoubt { NotComplete, UnknownSetting, NoProcess, NoSessionState, NoSnapshot, NotSnapshot, NotRecord }

public enum GovernorReason
{
    UnsupportedVersion, OtherOwner, OutsideOperations, MixedOperations, UnknownControl, UnknownStatus, NoUserSid, EmptyDocument, DuplicateMember, NameMismatch,
    IncompleteRule, OpaqueCpuSets, NoAffinityTopology, RealtimeCpuPriority, RealtimeGpuPriority, NoQosState, UnknownPowerBits, DefaultWithSelector, UnknownSelection,
    NoSelectionTopology, NoProcessors, RepeatedProcessor, ProcessorsWithoutLogical, SelectionPlacement, NoEnabledState, InvalidCpuPriority, NoAffinity, ZeroAffinity,
    NoCpuSets, RepeatedCpuSet, IoPriorityRange, GpuPriorityRange, MemoryPriorityRange, StillFinishing, ReviewedBytesChanged, IncompleteSessionState, SessionSourceChanged,
    NoSessionIdentity, IncompleteSessionPreview, UnknownSessionControl, UnsupportedGameImage, LauncherDefaultsDisagree, LauncherDefaultsChanged, IdentityChanged,
    NoLaunchFileName, LaunchIoPriorityRange, LaunchMemoryPriorityRange, NoAffinityEvidence, AffinityOutsideGroup, LauncherPathEscaped, NoGameIdentity,
    IncompleteGameFields, UnreviewedControl, OriginalUnknown, NoApplyReadback, RecoveryPathEscaped, StatusDisagrees, SnapshotFailed,
    TemporaryReplaced, PrivilegeNotRestored,
}

public sealed record GovernorFailure(GovernorException Exception, int HResult, int? Win32Error = null, GovernorReason? Reason = null)
{
    public static GovernorFailure Of(Exception error)
    {
        GovernorReason? reason = null;
        for (var tagged = error; tagged is not null && reason is null; tagged = tagged.InnerException) reason = tagged.Data[nameof(GovernorReason)] as GovernorReason?;
        for (var inner = error.InnerException; inner is not null; inner = inner.InnerException)
            if (inner is IOException or UnauthorizedAccessException or Win32Exception) error = inner;
        int? win32 = error is Win32Exception native ? native.NativeErrorCode : (error.HResult >> 16 & 0xFFFF) == 0x8007 ? error.HResult & 0xFFFF : null;
        var type = error.GetType();
        while (!Enum.IsDefined(typeof(GovernorException), type.Name) && type.BaseType is { } parent) type = parent;
        return new(Enum.TryParse<GovernorException>(type.Name, out var known) ? known : GovernorException.Other, error.HResult, win32, reason);
    }

    internal bool Valid => Exception == GovernorException.Win32Exception
        ? Win32Error is not null
        : Win32Error == ((HResult >> 16 & 0xFFFF) == 0x8007 ? HResult & 0xFFFF : null);

    internal static bool Counted(int count, GovernorFailure[]? failures) => failures is not null && (count == 0 ? failures.Length == 0
        : failures.Length > 0 && count >= failures.Length && failures.All(failure => failure is { Valid: true }) && failures.Distinct().Count() == failures.Length);
}

public abstract record GovernorRecord
{
    internal virtual bool Valid => true;
}

public sealed record GovernorRefusal(int Attempt, long Scheduled, long Due)
{
    internal bool Valid => Attempt > 0 && Scheduled >= 0 && Due >= Scheduled;
}

public sealed record GovernorCheck(int ProcessId, string Created, long Check, long FirstCheck, long FirstCheckStarted, long BeforeFirstCheckStarted,
    string[] Applied, Dictionary<string, GovernorRefusal> Refused, long Started, double ProcessorSeconds) : GovernorRecord
{
    internal override bool Valid => ProcessId >= 0 && long.TryParse(Created, NumberStyles.None, CultureInfo.InvariantCulture, out var created)
        && created.ToString(CultureInfo.InvariantCulture) == Created && FirstCheck > 0 && Check >= FirstCheck && BeforeFirstCheckStarted >= 0
        && FirstCheckStarted > 0 && Started >= 0 && ProcessorSeconds >= 0 && ProcessorSeconds <= TimeSpan.MaxValue.TotalSeconds
        && Applied.All(ProcessTarget.ControlNames.Contains) && Refused.All(pair => ProcessTarget.ControlNames.Contains(pair.Key) && pair.Value is { Valid: true });
}

public sealed record GovernorAdoption(int KeptRules, bool DiscardedWorkerState) : GovernorRecord
{
    internal override bool Valid => KeptRules > 0 || KeptRules == 0 && DiscardedWorkerState;
}

public sealed record GovernorRefusedChange(GovernorRecordKind Record, GovernorDoubt? Reason = null, GovernorFailure? Failure = null) : GovernorRecord
{
    internal override bool Valid => Reason is null ? Failure is { Valid: true } : Failure is null;
}

public sealed record GovernorSkippedSession(string RuleId, GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => ProcessPolicyStore.IsRuleId(RuleId) && Failure is { Valid: true };
}

public sealed record GovernorDamagedRules(int Rules, GovernorFailure[] Failures) : GovernorRecord
{
    internal override bool Valid => Rules > 0 && GovernorFailure.Counted(Rules, Failures);
}

public sealed record GovernorStartFailed(GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => Failure is { Valid: true };
}

public sealed record GovernorCheckFailed(int RetrySeconds, GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => RetrySeconds is 1 or 2 or 4 or 8 or 16 && Failure is { Valid: true };
}

public sealed record GovernorOwnershipUnread(int Attempts, long ElapsedMs, GovernorFailure? Folder, GovernorFailure? HostState, int Previews, GovernorFailure[] PreviewFailures,
    int RuleFiles, GovernorFailure[] RuleFileFailures) : GovernorRecord
{
    internal override bool Valid => Attempts > 0 && ElapsedMs >= 0 && Previews >= 0 && RuleFiles >= 0 && Folder is null or { Valid: true } && HostState is null or { Valid: true }
        && GovernorFailure.Counted(Previews, PreviewFailures) && GovernorFailure.Counted(RuleFiles, RuleFileFailures)
        && (Folder is not null || HostState is not null || Previews > 0 || RuleFiles > 0);
}

public sealed record GovernorDamagedRulesSkipped(int Rules, GovernorFailure[] Failures) : GovernorRecord
{
    internal override bool Valid => new GovernorDamagedRules(Rules, Failures).Valid;
}

public sealed record GovernorRulesUnusable(GovernorFailure? Folder, int Rules, GovernorFailure[] Failures) : GovernorRecord
{
    internal override bool Valid => Failures is not null && (Folder is null ? new GovernorDamagedRules(Rules, Failures).Valid : Folder.Valid && Rules == 0 && Failures.Length == 0);
}

public sealed record GovernorReloadFailed(GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => Failure is { Valid: true };
}

public sealed record GovernorSessionConflict(string RuleId, string[] Controls, GovernorFailure? Failure = null) : GovernorRecord
{
    internal override bool Valid => ProcessPolicyStore.IsRuleId(RuleId) && Controls is { Length: > 0 } && Controls.All(ProcessTarget.ControlNames.Contains)
        && Controls.Distinct().Count() == Controls.Length && Failure is null or { Valid: true };
}

public static class GovernorLog
{
    public const long Limit = 256 * 1024;
    private const int SharingViolation = unchecked((int)0x80070020), LockViolation = unchecked((int)0x80070021);
    private static readonly TimeSpan BusyWait = TimeSpan.FromSeconds(2);
    private const string Stamp = "yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'";

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        Converters = { new JsonStringEnumConverter(allowIntegerValues: false) },
    };

    private static readonly Dictionary<Type, string> Kinds = new()
    {
        [typeof(GovernorCheck)] = "Checked a matching process",
        [typeof(GovernorAdoption)] = "Kept saved rules after a PC name change",
        [typeof(GovernorRefusedChange)] = "Refused a rule change because a saved change file could not be read",
        [typeof(GovernorSkippedSession)] = "Skipped a game session that could not be read",
        [typeof(GovernorDamagedRules)] = "Skipped damaged saved rules",
        [typeof(GovernorStartFailed)] = "The governor did not start because its saved state could not be used",
        [typeof(GovernorCheckFailed)] = "A governor check failed and will be retried",
        [typeof(GovernorOwnershipUnread)] = "Could not read the saved rules",
        [typeof(GovernorDamagedRulesSkipped)] = "Skipped damaged saved rules while checking which process settings the governor manages",
        [typeof(GovernorRulesUnusable)] = "The running governor could not use saved rules",
        [typeof(GovernorReloadFailed)] = "The governor stopped because its saved state could not be reloaded",
        [typeof(GovernorSessionConflict)] = "Refused a rule change because a game session controls the same settings",
    };

    public static T WithReason<T>(this T error, GovernorReason reason) where T : Exception
    {
        error.Data[nameof(GovernorReason)] = reason;
        return error;
    }

    public static string Line(GovernorRecord record, DateTime utc) =>
        utc.ToString(Stamp, CultureInfo.InvariantCulture) + " " + Kinds[record.GetType()] + ": " + JsonSerializer.Serialize(record, record.GetType(), Json);

    public static GovernorRecord? Parse(string line)
    {
        if (line.Length < 29 || line[28] != ' ' || !DateTime.TryParseExact(line[..28], Stamp, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out _)) return null;
        foreach (var (type, kind) in Kinds)
        {
            var prefix = kind + ": ";
            if (string.CompareOrdinal(line, 29, prefix, 0, prefix.Length) != 0) continue;
            var json = line[(29 + prefix.Length)..];
            try
            {
                return JsonSerializer.Deserialize(json, type, Json) is GovernorRecord record && record.Valid && JsonSerializer.Serialize(record, type, Json) == json ? record : null;
            }
            catch (Exception) { return null; }
        }
        return null;
    }

    public static (string Records, int LeftOut) Records(string text)
    {
        var kept = new StringBuilder();
        var leftOut = 0;
        var lines = text.Split('\n');
        for (var index = 0; index < lines.Length; index++)
        {
            var line = lines[index];
            if (index == lines.Length - 1)
            {
                if (line.Length > 0) leftOut++;
                break;
            }
            if (Parse(line.EndsWith('\r') ? line[..^1] : line) is null) leftOut++;
            else kept.Append(line).Append('\n');
        }
        return (kept.ToString(), leftOut);
    }

    public const string EarlierChanged = "governor.log.1: the earlier log changed during collection; older part left out.";

    public static (bool Whole, List<(string Name, byte[] Tail, Exception? Error)> Logs) ReadPair(string path, long room)
    {
        var name = Path.GetFileName(path);
        var logs = new List<(string, byte[], Exception?)>();
        for (var attempt = 1; attempt <= 3; attempt++)
        {
            using var active = Open(path, out var activeError);
            (FileStream?, long, Exception?) activeAtSnapshot;
            using (var earlier = Open(path + ".1", out var earlierError))
            {
                if (!Same(path, active, activeError) || !Same(path + ".1", earlier, earlierError)) continue;
                activeAtSnapshot = Sample(active, activeError);
                logs.Add(Tail(name + ".1", Sample(earlier, earlierError), room));
            }
            logs.Add(Tail(name, activeAtSnapshot, room));
            return (true, logs);
        }
        using var fresh = Open(path, out var freshError);
        logs.Add(Tail(name, Sample(fresh, freshError), room));
        return (false, logs);
    }

    private static FileStream? Open(string path, out Exception? error)
    {
        error = null;
        try { return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
        catch (Exception caught) when (caught is IOException or UnauthorizedAccessException) { error = caught; return null; }
    }

    private static bool Same(string path, FileStream? held, Exception? heldError)
    {
        using var now = Open(path, out var nowError);
        if (held is null || now is null) return Missing(heldError) && Missing(nowError);
        return NativeFiles.Identity(held.SafeFileHandle) is { } identity && NativeFiles.Identity(now.SafeFileHandle) == identity;
    }

    private static bool Missing(Exception? error) => error is FileNotFoundException or DirectoryNotFoundException;

    private static (FileStream?, long, Exception?) Sample(FileStream? stream, Exception? error)
    {
        try { return (stream, stream?.Length ?? 0, error); }
        catch (IOException caught) { return (null, 0, caught); }
    }

    private static (string, byte[], Exception?) Tail(string name, (FileStream? Stream, long Length, Exception? Error) log, long room)
    {
        if (log.Stream is null) return (name, [], log.Error);
        try
        {
            var tail = new byte[Math.Min(log.Length, Math.Max(room, 0))];
            log.Stream.Seek(log.Length - tail.LongLength, SeekOrigin.Begin);
            return (name, tail[..log.Stream.ReadAtLeast(tail, tail.Length, false)], null);
        }
        catch (Exception caught) when (caught is IOException or UnauthorizedAccessException) { return (name, [], caught); }
    }

    public static void Write(string policyRoot, GovernorRecord record)
    {
        try
        {
            if (!Directory.Exists(policyRoot)) return;
            var path = Path.Combine(policyRoot, "logs", "governor.log");
#if GOVERNOR_TEST_HOOKS
            TestStorage.Data(path);
#endif
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
            {
                try
                {
                    using var log = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read | FileShare.Delete);
                    if (log.Length > Limit && Rotated(path)) continue;
                    var lead = "";
                    if (log.Length > 0)
                    {
                        log.Position = log.Length - 1;
                        if (log.ReadByte() != '\n') lead = Environment.NewLine;
                    }
                    log.Position = log.Length;
                    log.Write(Encoding.UTF8.GetBytes(lead + Line(record, DateTime.UtcNow) + Environment.NewLine));
                    return;
                }
                catch (IOException error) when (error.HResult is SharingViolation or LockViolation && clock.Elapsed < BusyWait)
                {
#if GOVERNOR_TEST_HOOKS
                    File.WriteAllText(Path.Combine(Path.GetDirectoryName(path)!, "write-busy.signal"), "");
#endif
                }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static bool Rotated(string path)
    {
#if GOVERNOR_TEST_HOOKS
        var pause = Path.Combine(Path.GetDirectoryName(path)!, "rotate-pause.request");
        if (File.Exists(pause) && int.TryParse(File.ReadAllText(pause), out var held) && held > 0)
        {
            File.Delete(pause);
            Thread.Sleep(Math.Min(held, 60000));
        }
#endif
        try
        {
            File.Move(path, path + ".1", true);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
