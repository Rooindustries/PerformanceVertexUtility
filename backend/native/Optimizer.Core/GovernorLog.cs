#nullable enable
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using RooIndustries.Storage;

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

public sealed record GovernorStopIgnored(GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => Failure is { Valid: true };
}

public sealed record GovernorFirstSaveFailed(GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => Failure is { Valid: true };
}

public sealed record GovernorLockRefused(LockRecordProblem Problem, GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => Enum.IsDefined(Problem) && Failure is { Valid: true };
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
        [typeof(GovernorStopIgnored)] = "Ignored a stop request that does not name this governor",
        [typeof(GovernorFirstSaveFailed)] = "The governor could not save its starting state and keeps running; later saves retry",
        [typeof(GovernorLockRefused)] = "The governor did not start because its rules folder's lock record was refused",
    };

    public static T WithReason<T>(this T error, GovernorReason reason) where T : Exception
    {
        error.Data[nameof(GovernorReason)] = reason;
        return error;
    }

    public static string Line(GovernorRecord record, DateTime utc) => utc.ToString(Stamp, CultureInfo.InvariantCulture) + " " + Entry(record);

    private static string Entry(GovernorRecord record) => Kinds[record.GetType()] + ": " + JsonSerializer.Serialize(record, record.GetType(), Json);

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

    private const string EarlierChanged = "governor.log.1: the earlier log changed or was busy during collection; older part left out.";
    public const long ReadLimit = 8 * 1024 * 1024;
    private static readonly TimeSpan Busy = TimeSpan.FromSeconds(3);

    public static (bool Whole, List<(string Name, byte[] Tail, string Note)> Logs) ReadPair(string path, long room)
    {
        var name = Path.GetFileName(path);
        room = Math.Clamp(room, 0, ReadLimit);
        var earlierBusy = false;
        var earlierChecked = false;
        var earlierMissing = true;
        var clock = Stopwatch.StartNew();
        for (var attempt = 1; attempt <= 3; attempt++)
        {
            var active = Open(path, clock);
            using var activeStream = active.Stream;
            (string Name, byte[] Tail, Exception? Error) older;
            var earlier = Open(path + ".1", clock);
            Exception? recheck = NotStarted;
            using (earlier.Stream)
            {
                var activeSame = Same(path, active, clock, out var activeError);
                var same = activeSame && Same(path + ".1", earlier, clock, out recheck)
                    && (active.Identity is not { } identity || identity != earlier.Identity);
                var changed = !activeSame && (active.Stream is not null || Missing(active.Error)) && (activeError is null || Missing(activeError));
                earlierBusy |= earlier.Error is TimeoutException || recheck is TimeoutException;
                if (earlier.Error != NotStarted)
                {
                    earlierChecked = true;
                    earlierMissing &= Missing(earlier.Error) && (recheck == NotStarted || Missing(recheck)) && !changed;
                }
                if (!same) continue;
                older = Tail(path + ".1", earlier, room, clock);
            }
            earlierBusy |= older.Error is TimeoutException;
            var newer = Tail(path, active, room, clock);
            if (Usable(older.Error) && Usable(newer.Error)) return (true, [Part(older), Part(newer)]);
        }
        clock.Restart();
        var fresh = Open(path, clock);
        using (fresh.Stream)
        {
            var newer = Part(Tail(path, fresh, room, clock));
            var last = Open(path + ".1", clock);
            last.Stream?.Dispose();
            var earlierNote = earlierChecked && earlierMissing && Missing(last.Error) ? name + ".1 was not found.\n" : (earlierBusy ? name + ".1 was busy and skipped.\n" : "") + EarlierChanged + "\n";
            return (false, [(name + ".1", [], earlierNote), newer]);
        }
    }

    private static (string, byte[], string) Part((string Name, byte[] Tail, Exception? Error) log) => (log.Name, log.Tail, log.Error switch
    {
        null => "",
        FileNotFoundException or DirectoryNotFoundException => log.Name + " was not found.\n",
        TimeoutException or OperationCanceledException => log.Name + " was busy and skipped.\n",
        _ => log.Name + " could not be read.\n",
    });

    private static readonly List<string> Pending = [];
    private static readonly OperationCanceledException NotStarted = new();

    private static T? Bounded<T>(string path, Func<CancellationToken, T> work, Action<T> late, Stopwatch clock, out Exception? error)
    {
        error = NotStarted;
        var left = Busy - clock.Elapsed;
        if (!clock.IsRunning || left <= TimeSpan.Zero) return default;
        using var abandon = new CancellationTokenSource();
        var abandoned = abandon.Token;
        Task<T>? task = null;
        lock (Pending)
        {
            if (!Pending.Contains(path, StringComparer.OrdinalIgnoreCase))
            {
                Pending.Add(path);
                task = Task.Factory.StartNew(() =>
                {
                    try { return work(abandoned); }
                    finally { lock (Pending) Pending.Remove(path); }
                }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
            }
        }
        try
        {
            if (task?.Wait(left) == true)
            {
                error = null;
                return task.Result;
            }
        }
        catch (AggregateException caught)
        {
            error = caught.InnerException;
            return default;
        }
        clock.Stop();
        error = left * 2 >= Busy ? new TimeoutException() : new OperationCanceledException();
        abandon.Cancel();
        task?.ContinueWith(done => late(done.Result), CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);
        return default;
    }

    private static (FileStream? Stream, long Length, string? Identity, string? Final, Exception? Error) Open(string path, Stopwatch clock)
    {
        var (stream, length, identity, final) = Bounded<(FileStream?, long, string?, string?)>(path, abandoned =>
        {
            var opened = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            try
            {
                abandoned.ThrowIfCancellationRequested();
                var identity = NativeFiles.Identity(opened.SafeFileHandle);
                return (opened, opened.Length, identity, identity is null ? NativeFiles.FinalPath(opened.SafeFileHandle) : null);
            }
            catch
            {
                opened.Dispose();
                throw;
            }
        }, late => late.Item1?.Dispose(), clock, out var error);
        return (stream, length, identity, final, error);
    }

    private static bool Same(string path, (FileStream? Stream, long Length, string? Identity, string? Final, Exception? Error) held, Stopwatch clock, out Exception? error)
    {
        var now = Open(path, clock);
        now.Stream?.Dispose();
        error = now.Error;
        if (held.Stream is not { } stream || now.Stream is null) return Missing(held.Error) && Missing(now.Error);
        if (held.Identity is { } identity) return now.Identity == identity;
        return now.Identity is null && now.Final is not null
            && NativeFiles.SameFinalPath(Bounded(path, _ => NativeFiles.FinalPath(stream.SafeFileHandle), static _ => { }, clock, out error), now.Final);
    }

    private static bool Missing(Exception? error) => error is FileNotFoundException or DirectoryNotFoundException;

    private static bool Usable(Exception? error) => error is null || Missing(error);

    private static (string Name, byte[] Tail, Exception? Error) Tail(string path, (FileStream? Stream, long Length, string? Identity, string? Final, Exception? Error) log, long room, Stopwatch clock)
    {
        var name = Path.GetFileName(path);
        if (log.Stream is not { } stream) return (name, [], log.Error);
        var tail = Bounded(path, _ =>
        {
            var bytes = new byte[Math.Min(log.Length, room)];
            stream.Seek(log.Length - bytes.LongLength, SeekOrigin.Begin);
            return bytes[..stream.ReadAtLeast(bytes, bytes.Length, false)];
        }, static _ => { }, clock, out var error);
        return (name, tail ?? [], error);
    }

    public static void Write(string policyRoot, GovernorRecord record, bool unlessLast = false)
    {
        try
        {
            if (!Directory.Exists(policyRoot)) return;
            var path = Path.Combine(policyRoot, "logs", "governor.log");
#if GOVERNOR_TEST_HOOKS
            TestStorage.Data(path);
#endif
            var expected = Publication.Resolve(path, policyRoot);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
            {
                try
                {
                    using var log = NativeFiles.OpenOrCreate(path, FileAccess.ReadWrite, FileShare.Read | FileShare.Delete, out var created);
                    if (!NativeFiles.OpenedAt(log, created, expected)) return;
                    if (log.Length > Limit && Rotated(path, expected)) continue;
                    if (unlessLast && CompleteMatchingEntry(log, Entry(record))) return;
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

    private static bool CompleteMatchingEntry(FileStream log, string entry)
    {
        var bytes = new byte[(int)Math.Min(log.Length, 29 + Encoding.UTF8.GetByteCount(entry) + 3)];
        log.Position = log.Length - bytes.Length;
        log.ReadExactly(bytes);
        var text = Encoding.UTF8.GetString(bytes);
        var ended = text.EndsWith('\n');
        var end = text.Length - (ended ? 1 : 0);
        var cr = end > 0 && text[end - 1] == '\r';
        if (cr) end--;
        var start = text[..end].LastIndexOf('\n') + 1;
        if (start == 0 && bytes.Length < log.Length) return false;
        var line = text[start..end];
        if (Parse(line) is null || line[29..] != entry) return false;
        if (!ended) log.Write(Encoding.UTF8.GetBytes(cr ? "\n" : Environment.NewLine));
        return true;
    }

    private static bool Rotated(string path, string expected)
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
            using var log = NativeFiles.OpenFile(path, forDelete: true);
            return Publication.OpenedAt(log, expected) && OperationFiles.Rename(log, path + ".1");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
