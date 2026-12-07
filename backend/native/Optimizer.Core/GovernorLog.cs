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
    public static GovernorFailure Of(Exception error, bool inner = true)
    {
        GovernorReason? reason = null;
        for (var tagged = error; tagged is not null && reason is null; tagged = tagged.InnerException) reason = tagged.Data[nameof(GovernorReason)] as GovernorReason?;
        for (var cause = inner ? error.InnerException : null; cause is not null; cause = cause.InnerException)
            if (cause is IOException or UnauthorizedAccessException or Win32Exception) error = cause;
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

public sealed record GovernorSessionStopped(string Task, string Type, GovernorFailure Failure) : GovernorRecord
{
    internal override bool Valid => ProtectedSessions.IsStartTaskName(Task) && Type is { Length: > 0 and <= 128 } && Type.All(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '`')
        && Failure is { Valid: true };
}

public sealed record GovernorLogHandoffFailed(int? ExitCode = null, GovernorFailure? Failure = null) : GovernorRecord
{
    internal override bool Valid => ExitCode is null ? Failure is { Valid: true } : Failure is null;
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
        [typeof(GovernorSessionStopped)] = "A game session worker stopped without saving its reason in the session folder",
        [typeof(GovernorLogHandoffFailed)] = "The app's log writer did not save a record from a script, so the script saved it",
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

    public static bool Write(string policyRoot, GovernorRecord record, DateTime? utc = null)
    {
        try
        {
            if (!Directory.Exists(policyRoot)) return false;
            var folder = Path.Combine(policyRoot, "logs");
            var path = Path.Combine(folder, "governor.log");
#if GOVERNOR_TEST_HOOKS
            TestStorage.Data(path);
#endif
            using var parent = NativeFiles.PinDirectory(policyRoot);
            if (!PolicyRootSecurity.AdministratorOnlyEntry(parent, policyRoot, true)) return false;
            Directory.CreateDirectory(folder);
            using var pinned = NativeFiles.PinDirectory(folder);
            if (!PolicyRootSecurity.AdministratorOnlyEntry(pinned, folder, true)) return false;
            for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
            {
                try
                {
                    using var log = Open(path);
                    if (log is null) return false;
                    if (log.Length > Limit && Rotated(log, path)) continue;
                    var lead = "";
                    if (log.Length > 0)
                    {
                        log.Position = log.Length - 1;
                        if (log.ReadByte() != '\n') lead = Environment.NewLine;
                    }
                    log.Position = log.Length;
                    log.Write(Encoding.UTF8.GetBytes(lead + Line(record, utc ?? DateTime.UtcNow) + Environment.NewLine));
                    log.Flush(true);
                    return true;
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
        return false;
    }

    private static FileStream? Open(string path)
    {
        var handle = NativeFiles.OpenAppend(path);
        try
        {
            if (NativeFiles.Info(handle).Links == 1 && PolicyRootSecurity.AdministratorOnlyEntry(handle, path, false)) return new FileStream(handle, FileAccess.ReadWrite);
        }
        catch { handle.Dispose(); throw; }
        handle.Dispose();
        return null;
    }

    private static bool Rotated(FileStream log, string path)
    {
#if GOVERNOR_TEST_HOOKS
        var folder = Path.GetDirectoryName(path)!;
        var pause = Path.Combine(folder, "rotate-pause.request");
        if (File.Exists(pause) && int.TryParse(File.ReadAllText(pause), out var held) && held > 0)
        {
            File.Delete(pause);
            for (var waited = Stopwatch.StartNew(); waited.ElapsedMilliseconds < Math.Min(held, 60000) && !File.Exists(Path.Combine(folder, "write-busy.signal")); Thread.Sleep(10)) { }
        }
#endif
        try
        {
            using (var archive = NativeFiles.OpenArchive(path + ".1"))
            {
                if (NativeFiles.Info(archive).Links != 1 || !PolicyRootSecurity.AdministratorOnlyEntry(archive, path + ".1", false)) return false;
#if GOVERNOR_TEST_HOOKS
                var checkedPause = Path.Combine(folder, "rotate-checked.request");
                if (File.Exists(checkedPause) && int.TryParse(File.ReadAllText(checkedPause), out var checkedHeld) && checkedHeld > 0)
                {
                    File.Delete(checkedPause);
                    File.WriteAllText(Path.Combine(folder, "rotate-checked.signal"), "");
                    Thread.Sleep(Math.Min(checkedHeld, 60000));
                }
#endif
                if (!NativeFiles.MarkDeleted(archive)) return false;
            }
            using var active = NativeFiles.Reopen(log.SafeFileHandle);
            return OperationFiles.Rename(active, Path.GetFullPath(path + ".1"), OperationFiles.RenameInfo, 0);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
