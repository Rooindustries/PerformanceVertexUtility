#nullable enable
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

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

    public static void Write(string policyRoot, GovernorRecord record) => Store(policyRoot, record);

    public static void Ingest(string policyRoot) => Store(policyRoot, null);

    private static void Store(string policyRoot, GovernorRecord? record)
    {
        try
        {
            if (!Directory.Exists(policyRoot)) return;
            var folder = Path.Combine(policyRoot, "logs");
            var path = Path.Combine(folder, "governor.log");
#if GOVERNOR_TEST_HOOKS
            TestStorage.Data(path);
#endif
            using var parent = NativeFiles.PinDirectory(policyRoot);
            if (!PolicyRootSecurity.AdministratorOnlyEntry(parent, policyRoot, true)) return;
            Directory.CreateDirectory(folder);
            using var pinned = NativeFiles.PinDirectory(folder);
            if (!PolicyRootSecurity.AdministratorOnlyEntry(pinned, folder, true)) return;
            for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
            {
                try
                {
                    using var log = Open(path);
                    if (log is null) return;
                    using var spool = SpoolFolder(folder);
                    var entries = spool is null ? [] : Directory.GetFiles(Path.Combine(folder, "spool"))
                        .Where(entry => entry.EndsWith(".taking", StringComparison.Ordinal) || entry.EndsWith(".record", StringComparison.Ordinal))
                        .OrderBy(entry => entry.EndsWith(".record", StringComparison.Ordinal)).ThenBy(entry => entry, StringComparer.Ordinal).ToArray();
                    var next = 0;
                    while (next < entries.Length && entries[next].EndsWith(".taking", StringComparison.Ordinal) && Take(log, entries[next])) next++;
                    if (log.Length > Limit && (next == entries.Length || entries[next].EndsWith(".record", StringComparison.Ordinal)) && Rotated(path)) continue;
                    while (next < entries.Length && Take(log, entries[next])) next++;
                    if (record is null) return;
                    End(log);
                    log.Write(Encoding.UTF8.GetBytes(Line(record, DateTime.UtcNow) + Environment.NewLine));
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

    private static SafeFileHandle? SpoolFolder(string folder)
    {
        var spool = Path.Combine(folder, "spool");
        try
        {
            if (NativeFiles.Probe(spool) == NativeFiles.Presence.Missing) return null;
            var pinned = NativeFiles.PinDirectory(spool);
            if (PolicyRootSecurity.AdministratorOnlyEntry(pinned, spool, true)) return pinned;
            pinned.Dispose();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return null;
    }

    private static bool Take(FileStream log, string path)
    {
        try
        {
            using var file = NativeFiles.OpenSpooled(path);
            var line = NativeFiles.Info(file).Links == 1 && PolicyRootSecurity.AdministratorOnlyEntry(file, path, false) ? Spooled(file) : null;
            if (line is null) return NativeFiles.DeleteHandle(file);
            var bytes = Encoding.UTF8.GetBytes(line + Environment.NewLine);
            var name = Path.GetFileName(path).Split('.');
            if (name.Length == 3 && long.TryParse(name[1], NumberStyles.None, CultureInfo.InvariantCulture, out var at) && Stored(log, at, bytes)) return NativeFiles.DeleteHandle(file);
            var taking = Path.Combine(Path.GetDirectoryName(path)!, name[0] + "." + End(log).ToString(CultureInfo.InvariantCulture) + ".taking");
            if (taking != path && !OperationFiles.Rename(file, taking, OperationFiles.RenameInfo, 0)) return false;
#if GOVERNOR_TEST_HOOKS
            Stop(path, log, "taken", []);
            Stop(path, log, "torn", bytes[..(bytes.Length / 2)]);
#endif
            log.Write(bytes);
            log.Flush(true);
#if GOVERNOR_TEST_HOOKS
            Stop(path, log, "stored", []);
#endif
            return NativeFiles.DeleteHandle(file);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }

#if GOVERNOR_TEST_HOOKS
    private static void Stop(string path, FileStream log, string step, byte[] part)
    {
        var request = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(path))!, "spool-stop.request");
        if (!File.Exists(request) || File.ReadAllText(request) != step) return;
        File.Delete(request);
        log.Write(part);
        log.Flush(true);
        Environment.Exit(3);
    }
#endif

    private static string? Spooled(SafeFileHandle file)
    {
        var length = NativeFiles.Info(file).Length;
        if (length > 64 * 1024) return null;
        var bytes = new byte[length];
        if (RandomAccess.Read(file, bytes, 0) != length) return null;
        var line = Encoding.UTF8.GetString(bytes);
        return Parse(line) is null ? null : line;
    }

    private static long End(FileStream log)
    {
        if (log.Length > 0)
        {
            log.Position = log.Length - 1;
            if (log.ReadByte() != '\n') log.Write(Encoding.UTF8.GetBytes(Environment.NewLine));
        }
        return log.Position = log.Length;
    }

    private static bool Stored(Stream log, long at, byte[] bytes)
    {
        if (at < 0 || at > log.Length - bytes.Length) return false;
        var found = new byte[bytes.Length];
        log.Position = at;
        return log.ReadAtLeast(found, found.Length, false) == found.Length && found.AsSpan().SequenceEqual(bytes);
    }

    public sealed class Spool : IDisposable
    {
        private readonly List<FileStream> _held = [];
        public string Records { get; }
        public int Unread { get; }

        public Spool(string logFolder)
        {
            string[] entries;
            try
            {
                entries = Directory.GetFiles(Path.Combine(logFolder, "spool"))
                    .Where(entry => entry.EndsWith(".record", StringComparison.Ordinal) || entry.EndsWith(".taking", StringComparison.Ordinal))
                    .OrderBy(entry => Path.GetFileName(entry), StringComparer.Ordinal).ToArray();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { entries = []; }
            var records = new StringBuilder();
            FileStream? active = null;
            try
            {
                var clock = Stopwatch.StartNew();
                foreach (var entry in entries)
                {
                    FileStream? file = null;
                    while (file is null)
                    {
                        try { file = new FileStream(entry, FileMode.Open, FileAccess.Read, FileShare.Read); }
                        catch (IOException error) when (error.HResult is SharingViolation && clock.Elapsed < BusyWait) { Thread.Sleep(20); }
                        catch (FileNotFoundException) { break; }
                        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { Unread++; break; }
                    }
                    if (file is null) continue;
                    _held.Add(file);
                    if (file.Length > 64 * 1024) continue;
                    var line = new StreamReader(file, new UTF8Encoding(false)).ReadToEnd();
                    var name = Path.GetFileName(entry).Split('.');
                    if (name.Length == 3 && long.TryParse(name[1], NumberStyles.None, CultureInfo.InvariantCulture, out var at))
                    {
                        try { active ??= new FileStream(Path.Combine(logFolder, "governor.log"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
                        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
                        if (active is not null && Stored(active, at, Encoding.UTF8.GetBytes(line + Environment.NewLine))) continue;
                    }
                    records.Append(line).Append('\n');
                }
            }
            finally { active?.Dispose(); }
            Records = records.ToString();
        }

        public void Dispose()
        {
            foreach (var file in _held) file.Dispose();
        }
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
            if (NativeFiles.Probe(path + ".1") != NativeFiles.Presence.Missing)
            {
                using var archive = NativeFiles.OpenFile(path + ".1");
                if (NativeFiles.Info(archive).Links != 1 || !PolicyRootSecurity.AdministratorOnlyEntry(archive, path + ".1", false)) return false;
            }
            File.Move(path, path + ".1", true);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
