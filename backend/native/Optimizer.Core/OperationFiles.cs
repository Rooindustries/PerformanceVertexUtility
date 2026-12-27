#nullable enable
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Storage;

namespace RooIndustries.Optimizer;

public sealed record OperationOwner([property: JsonRequired] string Machine, [property: JsonRequired] string UserSid)
{
    public static OperationOwner Current()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return new(Environment.MachineName, identity.User?.Value
            ?? throw new InvalidOperationException("The current Windows user SID is unavailable.").WithReason(GovernorReason.NoUserSid));
    }

    public void Verify()
    {
        var current = Current();
        if (!string.Equals(Machine, current.Machine, StringComparison.OrdinalIgnoreCase) || UserSid != current.UserSid)
            throw new InvalidDataException("This operation belongs to another PC or Windows user.").WithReason(GovernorReason.OtherOwner);
    }
}

public sealed class OperationStillFinishingException : IOException
{
    internal OperationStillFinishingException(string? path = null, Exception? cause = null)
        : base(path is null ? OperationFiles.Finishing : $"{OperationFiles.Finishing} ({Path.GetFileName(path)})", cause)
    {
        if (cause is not null) HResult = cause.HResult;
        this.WithReason(GovernorReason.StillFinishing);
    }
}

public static partial class OperationFiles
{
    public static bool ReadOnlyHost { get; set; }
    private static readonly TimeSpan RecoveryAge = TimeSpan.FromSeconds(5);
    static partial void BeforeFileReplace(string temporary, string target);
    static partial void BeforeFileMove(string target);
#if GOVERNOR_TEST_HOOKS
    static partial void BeforeFileReplace(string temporary, string target)
    {
        string? requested = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE");
        if (!String.Equals(requested, target, StringComparison.OrdinalIgnoreCase)) return;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", null);
        string backup = target + ".displaced";
        File.Replace(temporary, target, backup);
        File.Move(target, temporary);
        string? mode = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", null);
        if (mode == "target-present") File.Move(backup, target);
        else Directory.CreateDirectory(target);
        throw new IOException("The replacement failed after displacing its target.",
            unchecked((int)(mode == "target-present" ? 0x80070498 : 0x80070499)));
    }
    static partial void BeforeFileMove(string target)
    {
        string? requested = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE");
        string? mode = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE");
        if (mode != "first-save" || !String.Equals(requested, target, StringComparison.OrdinalIgnoreCase)) return;
        throw new IOException("The first save was refused before moving its temporary file.",
            unchecked((int)0x80070005));
    }
#endif
    internal static bool Published(string path)
    {
        try { _ = File.GetAttributes(path); return true; }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { return false; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw new OperationStillFinishingException(path, error); }
    }

    public static bool HasInput(string path) => Published(path) || Temporaries(path).Any() || Published(path);

    internal static string[] SavedPaths(string path)
    {
        var candidates = Temporaries(path).Where(Published).ToArray();
        return Published(path) ? [path] : candidates;
    }

    internal static bool OnlyCopy(FileSystemInfo entry)
    {
        var folder = Path.GetDirectoryName(entry.FullName)!;
        var match = Regex.Match(entry.Name, @"^(?<target>.+)\.[0-9a-fA-F]{32}\.tmp$");
        if (match.Success) return !Path.Exists(Path.Combine(folder, match.Groups["target"].Value));
        if (!Regex.IsMatch(entry.Name, @"^[0-9A-F]{16}\.[0-9a-f]{8}\.tmp$")) return false;
        return !Directory.EnumerateFileSystemEntries(folder).Any(sibling => entry.Name.StartsWith(TemporaryPrefix(sibling), StringComparison.Ordinal));
    }

    public const string Finishing = "The last apply is still finishing. Try again in a moment.";
    public static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = false,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        WriteIndented = true,
    };

    public static T Read<T>(string path, string? expectedHash = null, bool publish = true) => Read<T>(path, expectedHash, null, publish);

    public static T? ReadIfPresent<T>(string path, Action<long>? checkLength = null, bool publish = true) where T : class
    {
        if (!HasInput(path)) return null;
        try { return Read<T>(path, null, checkLength, publish); }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
    }

    private static T Read<T>(string path, string? expectedHash, Action<long>? checkLength, bool publish)
    {
        using var file = OpenShared(path, bytes => Accepts<T>(bytes, expectedHash), checkLength, publish);
        checkLength?.Invoke(file.Length);
        var bytes = new byte[checked((int)file.Length)];
        file.ReadExactly(bytes);
        if (expectedHash is not null && !string.Equals(Hash(bytes), expectedHash, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Reviewed operation bytes changed. Create a new preview.").WithReason(GovernorReason.ReviewedBytesChanged);
        return Deserialize<T>(bytes);
    }

    public static (T Value, string Hash) ReadHashed<T>(string path)
    {
        var bytes = ReadBytes<T>(path);
        return (Deserialize<T>(bytes), Hash(bytes));
    }

    public static byte[] ReadBytes<T>(string path)
    {
        using var file = OpenShared(path, bytes => Accepts<T>(bytes, null));
        var bytes = new byte[checked((int)file.Length)];
        file.ReadExactly(bytes);
        return bytes;
    }

    public static byte[] ReadAllBytes(string path)
    {
        using var file = OpenShared(path);
        if (file.Length > Array.MaxLength)
            throw new IOException("The file is too long. This operation is currently limited to supporting files less than 2 gigabytes in size.");
        var bytes = new byte[file.Length];
        file.ReadExactly(bytes);
        return bytes;
    }

    public static string ReadAllText(string path)
    {
        using var stream = OpenShared(path);
        return ReadText(stream);
    }

    public static T ReadText<T>(string path, Func<string, T> parse)
    {
        bool Complete(byte[] bytes)
        {
            _ = parse(ReadText(new MemoryStream(bytes, writable: false)));
            return true;
        }
        using var stream = OpenShared(path, Complete);
        return parse(ReadText(stream));
    }

    private static string ReadText(Stream stream)
    {
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }

    public static T Deserialize<T>(byte[] bytes)
    {
        using var document = JsonDocument.Parse(bytes);
        return Deserialize<T>(document.RootElement);
    }

    internal static T Deserialize<T>(JsonElement element)
    {
        CheckProperties(element);
        return element.Deserialize<T>(Json) ?? throw new InvalidDataException("Operation data is empty.").WithReason(GovernorReason.EmptyDocument);
    }

    public static void Write<T>(string path, T value, string? within = null, bool waitInUse = true) =>
        WriteBytes(path, JsonSerializer.SerializeToUtf8Bytes(value, Json), true, bytes => Accepts<T>(bytes, null), within, waitInUse);

    public static void WriteBytes(string path, byte[] bytes, bool replace = true) => WriteBytes(path, bytes, replace, null, null, true);

    private static void WriteBytes(string path, byte[] bytes, bool replace, Func<byte[], bool>? accept, string? within, bool waitInUse)
    {
        path = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(path);
#endif
        using var publication = OperatingSystem.IsWindows() ? new Publication(path) : null;
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        void Publish()
        {
            using var file = new TemporaryFile(path, replace && Publication.SupportsLinks(path), within);
            file.Stream.Write(bytes);
            file.Stream.Flush(flushToDisk: true);
#if GOVERNOR_TEST_HOOKS
            Writing?.Invoke(path, bytes);
#endif
            file.Publish(replace, waitInUse);
#if GOVERNOR_TEST_HOOKS
            Written?.Invoke(path);
#endif
        }
        if (replace) RetireTemporaries(path, Publish, accept);
        else Publish();
    }

    public static void Retire(string path, string? archive = null)
    {
        RetireTemporaries(path);
        if (archive is not null) File.Move(path, archive);
        else if (Published(path)) File.Delete(path);
    }

    internal static void RetireTemporaries(string path, TimeSpan minimumAge)
    {
        IEnumerable<string> candidates;
        try { candidates = Temporaries(path); }
        catch (OperationStillFinishingException) { return; }
        foreach (var candidate in candidates)
        {
            try
            {
                using var stream = OpenTemporary(candidate, path, true);
                if (stream is null || File.GetAttributes(stream.SafeFileHandle).HasFlag(FileAttributes.ReparsePoint)) continue;
                if (DateTime.UtcNow - File.GetLastWriteTimeUtc(stream.SafeFileHandle) > minimumAge)
                    DeleteOnClose(stream);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { continue; }
        }
    }

    private static void DeleteOnClose(FileStream stream)
    {
        if (!SetFileInformationByHandle(stream.SafeFileHandle, DispositionInfo, [1], 1)) Fail();
    }

    private static void RetireTemporaries(string path, Action? publish = null, Func<byte[], bool>? accept = null)
    {
        var held = new List<FileStream>();
        try
        {
            foreach (var candidate in Temporaries(path))
            {
                var stream = OpenTemporary(candidate, path, true);
                if (stream is null) continue;
                held.Add(stream);
                if (accept is null || AcceptedBytes(stream, accept) is not null) continue;
                held.RemoveAt(held.Count - 1);
                stream.Dispose();
            }
            publish?.Invoke();
            foreach (var stream in held) DeleteOnClose(stream);
        }
        finally { foreach (var stream in held) stream.Dispose(); }
    }

    public static string TemporaryPrefix(string path) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFileName(path).ToUpperInvariant())))[..16] + ".";

    public static string TemporaryPath(string path) =>
        Path.Combine(Path.GetDirectoryName(Path.GetFullPath(path))!, TemporaryPrefix(path) + Guid.NewGuid().ToString("N")[..8] + ".tmp");

#if GOVERNOR_TEST_HOOKS
    internal static Action<string>? Listing { get; set; }
    internal static Action<string, byte[]>? Writing { get; set; }
    internal static Action<string>? Written { get; set; }
#endif

    public static IEnumerable<string> Temporaries(string path)
    {
        var full = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        Listing?.Invoke(full);
        TestStorage.Data(full);
#endif
        var directory = Path.GetDirectoryName(full)!;
        var (prefix, name) = (TemporaryPrefix(full), Path.GetFileName(full));
        var shape = new Regex("^(?:" + Regex.Escape(prefix) + "[0-9a-f]{8}|(?i:" + Regex.Escape(name) + @")\.[0-9a-f]{32})\.tmp$");
        try
        {
            var files = Directory.EnumerateFiles(directory, prefix + "*.tmp").Concat(Directory.EnumerateFiles(directory, name + ".*.tmp"))
                .Where(file => shape.IsMatch(Path.GetFileName(file)));
#if GOVERNOR_TEST_HOOKS
            files = files.Select(TestStorage.Data);
#endif
            return files.ToArray();
        }
        catch (DirectoryNotFoundException) { return []; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw new OperationStillFinishingException(path, error); }
    }

    public static bool Recover(string path, TimeSpan age, Func<byte[], bool> accept)
    {
        var full = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(full);
#endif
        return HasRecord(full, age, accept, publish: !ReadOnlyHost);
    }

    private static bool HasRecord(string path, TimeSpan age, Func<byte[], bool> accept, bool publish) =>
        Published(path) || ReadTemporary(path, age, accept, publish) is not null || Published(path);

    private static byte[]? ReadTemporary(string path, TimeSpan? age, Func<byte[], bool> accept, bool publish, Action<long>? checkLength = null)
    {
        try
        {
            foreach (var candidate in Temporaries(path).OrderByDescending(File.GetLastWriteTimeUtc))
            {
                using var stream = OpenTemporary(candidate, path, publish);
                if (stream is null) continue;
                if (age is { } minimum && DateTime.UtcNow - File.GetLastWriteTimeUtc(stream.SafeFileHandle) < minimum) throw new OperationStillFinishingException();
                checkLength?.Invoke(stream.Length);
                if (AcceptedBytes(stream, accept) is not { } bytes) continue;
                if (publish)
                {
                    Publication.WhileDenied(path, () =>
                    {
                        if (Rename(stream.SafeFileHandle, path, RenameInfo, 0)) return;
                        var error = Marshal.GetExceptionForHR(Marshal.GetHRForLastWin32Error());
                        throw new OperationStillFinishingException(path, error);
                    });
                }
                return bytes;
            }
            return null;
        }
        catch (OperationStillFinishingException) { throw; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or OverflowException) { throw new OperationStillFinishingException(path, error); }
    }

    private static FileStream? OpenTemporary(string candidate, string path, bool writable)
    {
        var file = CreateFile(candidate, writable ? ReadAndDelete : GenericRead, FileShare.None, IntPtr.Zero, FileMode.Open, OpenLink, IntPtr.Zero);
        if (!file.IsInvalid) return new FileStream(file, FileAccess.Read, 1);
        var error = Marshal.GetLastWin32Error();
        file.Dispose();
        if (error is 2 or 3) return null;
        throw new OperationStillFinishingException(path);
    }

    private static byte[]? AcceptedBytes(FileStream stream, Func<byte[], bool> accept)
    {
        var bytes = new byte[checked((int)stream.Length)];
        stream.ReadExactly(bytes);
        try { return accept(bytes) ? bytes : null; }
        catch (Exception error) when (error is JsonException or InvalidDataException) { return null; }
    }

    public static bool WriteStarted<T>(string path)
    {
        try { return HasRecord(path, RecoveryAge, bytes => Accepts<T>(bytes, null), publish: false); }
        catch (OperationStillFinishingException) { return true; }
    }

    public static bool HasMatchingTemporary(string path, Func<byte[], bool> accept) =>
        !Published(path) && ReadTemporary(path, null, accept, publish: false) is not null && !Published(path);

    private static bool Accepts<T>(byte[] bytes, string? expectedHash)
    {
        if (expectedHash is not null && !string.Equals(Hash(bytes), expectedHash, StringComparison.OrdinalIgnoreCase)) return false;
        Deserialize<T>(bytes);
        return true;
    }

    private const uint WriteAndDelete = 0x40010000;
    private const uint GenericRead = 0x80000000;
    private const uint ReadAndDelete = GenericRead | 0x10000;
    private const uint ReadAttributes = 0x80;
    private const uint OpenLink = 0x200000;
    private const int RenameInfo = 3;
    private const int DispositionInfo = 4;
    private const int DispositionInfoEx = 21;
    private const int RenameInfoEx = 22;
    private const byte ReplaceExisting = 1;
    private const byte Posix = 2;
    private const byte ReplacePosix = 3;
    private const int FileExists = 80;
    private static readonly int[] RenameExUnsupported = [1, 50, 87];

    internal static bool PathRejected(Exception error) => error.Data.Contains(nameof(PathRejected));

    private sealed class TemporaryFile : IDisposable
    {
        public readonly FileStream Stream;
        private readonly string name, target;
        private string? identity;
        private bool held = true, replacementStarted, published, deleteOnClose;

        private readonly bool link;

        public TemporaryFile(string path, bool link, string? within)
        {
            target = path;
            this.link = link;
            deleteOnClose = link;
            for (var attempt = 0; ; attempt++)
            {
                name = TemporaryPath(path);
                string? expected;
                try { expected = within is null ? null : Publication.Resolve(name, within); }
                catch (UnauthorizedAccessException error)
                {
                    error.Data[nameof(PathRejected)] = true;
                    throw;
                }
                var file = CreateFile(name, WriteAndDelete, FileShare.Read, IntPtr.Zero,
                    FileMode.CreateNew, link ? (uint)Publication.DeleteOnClose : 0, IntPtr.Zero);
                if (!file.IsInvalid)
                {
                    Stream = new FileStream(file, FileAccess.Write, 1);
                    try
                    {
                        if (expected is not null && !Publication.OpenedAt(file, expected))
                        {
                            var error = Publication.Redirected(path);
                            error.Data[nameof(PathRejected)] = true;
                            throw error;
                        }
                    }
                    catch
                    {
                        Dispose();
                        throw;
                    }
                    return;
                }
                if (Marshal.GetLastWin32Error() != FileExists || attempt == 15) Fail();
            }
        }

        public void Publish(bool replace, bool waitInUse)
        {
            var current = new FileInfo(target);
            if (replace && current.Exists) File.SetCreationTimeUtc(Stream.SafeFileHandle, current.CreationTimeUtc);
            if (link)
            {
                Publication.Link(Stream, target, () => PublishByRename(replace, waitInUse), waitInUse);
                published = true;
                return;
            }
            PublishByRename(replace, waitInUse);
        }

        private void PublishByRename(bool replace, bool waitInUse)
        {
            if (link)
            {
                if (!SetFileInformationByHandle(Stream.SafeFileHandle, DispositionInfoEx, [8, 0, 0, 0], 4)) Fail();
                deleteOnClose = false;
            }
            Publication.WhileDenied(target, () =>
            {
                published = Rename(Stream.SafeFileHandle, target, RenameInfoEx, replace ? ReplacePosix : Posix);
                if (!published && !RenameExUnsupported.Contains(Marshal.GetLastWin32Error())) Fail();
            }, waitInUse);
            if (published) return;
            Publication.WhileDenied(target, () =>
            {
                published = Rename(Stream.SafeFileHandle, target, RenameInfo, replace ? ReplaceExisting : (byte)0);
                if (!published && !replace) Fail();
            }, waitInUse);
            if (published) return;
            identity = Identity(Stream.SafeFileHandle);
            Stream.Dispose();
            held = false;
            try
            {
                Publication.WhileDenied(target, () =>
                {
                    Owned();
                    if (File.Exists(target))
                    {
                        replacementStarted = true;
                        BeforeFileReplace(name, target);
                        File.Replace(name, target, null, ignoreMetadataErrors: true);
                    }
                    else
                    {
                        BeforeFileMove(target);
                        File.Move(name, target);
                    }
                }, waitInUse);
            }
            catch (IOException error) when ((error.HResult & 0xffff) is 1176 or 1177 && !File.Exists(target))
            {
                Publication.WhileDenied(target, () =>
                {
                    Owned();
                    BeforeFileMove(target);
                    File.Move(name, target);
                }, waitInUse);
            }
            published = true;
        }

        public void Dispose()
        {
            try
            {
                if (deleteOnClose || published || replacementStarted && !File.Exists(target)) return;
                if (held) SetFileInformationByHandle(Stream.SafeFileHandle, DispositionInfo, [1], 1);
                else if (Ours()) File.Delete(name);
            }
            finally { Stream.Dispose(); }
        }

        private void Owned()
        {
            if (!Ours()) throw new IOException("Another program replaced the temporary file " + name + ". It was left as it is.").WithReason(GovernorReason.TemporaryReplaced);
        }

        private bool Ours()
        {
            using var file = CreateFile(name, ReadAttributes, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, OpenLink, IntPtr.Zero);
            return !file.IsInvalid && Identity(file) == identity;
        }
    }

    internal static bool Rename(SafeFileHandle file, string target) => Rename(file, target, RenameInfo, ReplaceExisting);

    private static bool Rename(SafeFileHandle file, string target, int kind, byte flags)
    {
        var name = Encoding.Unicode.GetBytes(target);
        var offset = IntPtr.Size == 8 ? 20 : 12;
        var rename = new byte[offset + 4 + name.Length];
        rename[0] = flags;
        BitConverter.TryWriteBytes(rename.AsSpan(offset - 4), name.Length);
        name.CopyTo(rename, offset);
        return SetFileInformationByHandle(file, kind, rename, rename.Length);
    }

    private static string Identity(SafeFileHandle file)
    {
        var information = new byte[52];
        if (!GetFileInformationByHandle(file, information)) Fail();
        return Convert.ToHexString(information, 28, 4) + Convert.ToHexString(information, 44, 8);
    }

    private static void Fail() => Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, uint access, FileShare share, IntPtr security, FileMode mode, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, byte[] information);

    public static string? ExternalPathProblem(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return "no path was given";
        if (path.Length > 1024) return "the path is longer than 1024 characters";
        if (path.IndexOfAny(Path.GetInvalidPathChars()) >= 0 || path.IndexOfAny(['*', '?']) >= 0) return "the path has characters Windows does not allow";
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\') return "it is not a full path on a local drive";
        if (path.IndexOf(':', 2) >= 0) return "it names an alternate data stream";
        var full = Path.GetFullPath(path);
        if (!string.Equals(full.TrimEnd('\\'), path.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)) return "it is not written as a plain full path";
        try { if (!Published(full)) return "it does not exist"; }
        catch (OperationStillFinishingException error) { return error.Message; }
        try { if (new DriveInfo(full[..1]).DriveType is not (DriveType.Fixed or DriveType.Removable)) return "it is not on a local drive"; }
        catch (Exception error) when (error is ArgumentException or IOException) { return "its drive could not be checked"; }
        return null;
    }

    public static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes));
    public static string HashFile(string path) => HashFile(path, null);

    public static string HashFile(string path, Action? progress)
    {
        using var file = OpenShared(path);
        using var sha = SHA256.Create();
        var buffer = new byte[1 << 20];
        for (var chunks = 1; ; chunks++)
        {
            var read = file.Read(buffer, 0, buffer.Length);
            if (read == 0) break;
            sha.TransformBlock(buffer, 0, read, null, 0);
            if (chunks % 64 == 0) progress?.Invoke();
        }
        sha.TransformFinalBlock([], 0, 0);
        return Convert.ToHexString(sha.Hash!);
    }

    internal static FileStream HoldBackup(string path, string? hash)
    {
        var backup = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        try
        {
            if (Convert.ToHexString(SHA256.HashData(backup)) == hash) return backup;
            throw new InvalidDataException("The backup is missing or changed.");
        }
        catch
        {
            backup.Dispose();
            throw;
        }
    }

    private static Stream OpenShared(string path, Func<byte[], bool>? accept = null, Action<long>? checkLength = null, bool publish = true)
    {
        publish &= !ReadOnlyHost;
#if GOVERNOR_TEST_HOOKS
        TestStorage.Read(path);
#endif
        for (var attempt = 0; ; attempt++)
        {
            try { return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
            catch (FileNotFoundException)
            {
                if (attempt >= 41) throw new OperationStillFinishingException();
                if (attempt < 2 || Published(path) || attempt < 40 && WriteInProgress(path)) { Thread.Sleep(5); continue; }
                var pending = accept is null && Temporaries(path).Any();
                byte[]? bytes;
                try { bytes = accept is null ? null : ReadTemporary(path, RecoveryAge, accept, publish, checkLength); }
                catch (OperationStillFinishingException error) when (attempt < 40 && error.InnerException is null) { Thread.Sleep(5); continue; }
                if (bytes is not null)
                {
                    if (!publish) return new MemoryStream(bytes, writable: false);
                    continue;
                }
                if (Published(path)) continue;
                if (pending) throw new OperationStillFinishingException();
                throw;
            }
            catch (IOException error) when (error.HResult == unchecked((int)0x80070020) && attempt < 40) { Thread.Sleep(25); }
            catch (Exception error) when (error is IOException and not DirectoryNotFoundException or UnauthorizedAccessException)
            { throw new OperationStillFinishingException(path, error); }
        }
    }

    private static bool WriteInProgress(string path)
    {
        var files = Temporaries(path);
        try { return files.Any(file => DateTime.UtcNow - File.GetLastWriteTimeUtc(file) < RecoveryAge); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw new OperationStillFinishingException(path, error); }
    }

    private static void CheckProperties(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.Object)
        {
            var names = new HashSet<string>(StringComparer.Ordinal);
            foreach (var property in element.EnumerateObject())
            {
                if (!names.Add(property.Name)) throw new InvalidDataException("Duplicate JSON property: " + property.Name).WithReason(GovernorReason.DuplicateMember);
                CheckProperties(property.Value);
            }
        }
        else if (element.ValueKind == JsonValueKind.Array)
            foreach (var child in element.EnumerateArray()) CheckProperties(child);
    }

    public static FileStream Lock(string path)
    {
        var full = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(full + ".lock");
#endif
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        return NativeFiles.OpenLock(full + ".lock");
    }
}
