#nullable enable
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

[JsonConverter(typeof(JsonStringEnumConverter<RecordState>))]
public enum RecordState { Missing, Live, Corrupt, Finishing, Recoverable }

public sealed record RecordFile(string Path, RecordState State, string? Source, DateTime Time)
{
    public bool Present => State is RecordState.Live or RecordState.Finishing or RecordState.Recoverable;
}

public sealed record OperationOwner([property: JsonRequired] string Machine, [property: JsonRequired] string UserSid)
{
    public static OperationOwner Current()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return new(Environment.MachineName, identity.User?.Value
            ?? throw new InvalidOperationException("The current Windows user SID is unavailable."));
    }

    public void Verify()
    {
        var current = Current();
        if (!string.Equals(Machine, current.Machine, StringComparison.OrdinalIgnoreCase) || UserSid != current.UserSid)
            throw new InvalidDataException("This operation belongs to another PC or Windows user.");
    }
}

public static class OperationFiles
{
    public const string Finishing = "The last apply is still finishing. Try again in a moment.";
    public static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = false,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        WriteIndented = true,
    };

    public static T Read<T>(string path, string? expectedHash = null)
    {
        using var file = OpenShared(path, bytes => Accepts<T>(bytes, expectedHash));
        var bytes = new byte[checked((int)file.Length)];
        file.ReadExactly(bytes);
        if (expectedHash is not null && !string.Equals(Hash(bytes), expectedHash, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Reviewed operation bytes changed. Create a new preview.");
        return Deserialize<T>(bytes);
    }

    public static bool TryRead<T>(string path, out T value)
    {
        if (!TryReadBytes<T>(path, out var bytes)) { value = default!; return false; }
        value = Deserialize<T>(bytes);
        return true;
    }

    public static bool TryReadBytes<T>(string path, out byte[] bytes)
    {
        try { bytes = ReadBytes<T>(path); return true; }
        catch (Exception error) when (Absent(error)) { bytes = []; return false; }
    }

    public static bool Absent(Exception error) => error is DirectoryNotFoundException || error is FileNotFoundException && error.Message != Finishing;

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

    public static string ReadAllText(string path, Func<byte[], bool>? accept = null)
    {
        using var reader = new StreamReader(OpenShared(path, accept), Encoding.UTF8);
        return reader.ReadToEnd();
    }

    public static T Deserialize<T>(byte[] bytes)
    {
        using var reader = new StreamReader(new MemoryStream(bytes), new UTF8Encoding(false), detectEncodingFromByteOrderMarks: true);
        using var document = JsonDocument.Parse(reader.ReadToEnd());
        CheckProperties(document.RootElement);
        return document.RootElement.Deserialize<T>(Json) ?? throw new InvalidDataException("Operation data is empty.");
    }

    public static void Write<T>(string path, T value) => WriteBytes(path, JsonSerializer.SerializeToUtf8Bytes(value, Json));

    public static void WriteResult<T>(string path, T value, bool replace = true)
    {
        using var lease = Lock(path);
        WriteBytes(path, JsonSerializer.SerializeToUtf8Bytes(value, Json), replace);
    }

    public static void Delete(string path)
    {
        var full = Path.GetFullPath(path);
        var held = Leases.FirstOrDefault(entry => entry.Key.CanWrite && string.Equals(entry.Value, full, StringComparison.OrdinalIgnoreCase)).Key;
        if (held is not null) { Delete(full, held); return; }
        for (var attempt = 0; ; attempt++)
        {
            try { using var lease = Lock(full); Delete(full, lease); return; }
            catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33 && attempt < 40) { Thread.Sleep(25); }
            catch (UnauthorizedAccessException error) { throw new IOException(full + " could not be deleted, so the record stays: " + error.Message, error); }
        }
    }

    public static void Delete(string path, FileStream lease)
    {
        var full = Owned(path, lease);
        string[] copies;
        try { copies = Temporaries(full).ToArray(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw new IOException("The copies of " + full + " could not be listed, so the record stays.", error); }
        foreach (var left in copies) File.Delete(left);
        File.Delete(full);
    }

    private static void ClearLeftovers(string full)
    {
        string[] copies;
        try { copies = Temporaries(full).ToArray(); } catch (IOException) { return; } catch (UnauthorizedAccessException) { return; }
        foreach (var left in copies)
            try { File.Delete(left); } catch (IOException) { } catch (UnauthorizedAccessException) { }
    }

    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<FileStream, string> Leases = new();

    private static string Owned(string path, FileStream lease)
    {
        var full = Path.GetFullPath(path);
        if (!lease.CanWrite || !Leases.TryGetValue(lease, out var owned) || !string.Equals(owned, full, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Only the lock for " + full + " may publish it.");
        return full;
    }

    public static void WriteBytes(string path, byte[] bytes, bool replace = true)
    {
        path = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(path);
#endif
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        using (var file = new TemporaryFile(path))
        {
            file.Stream.Write(bytes);
            file.Stream.Flush(flushToDisk: true);
            file.Publish(replace);
        }
        if (Leases.Any(held => held.Key.CanWrite && string.Equals(held.Value, path, StringComparison.OrdinalIgnoreCase))) ClearLeftovers(path);
    }

    public static string TemporaryPrefix(string path) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFileName(path).ToUpperInvariant())))[..16] + ".";

    public static string TemporaryPath(string path) => Path.GetFullPath(path) + "." + Guid.NewGuid().ToString("N")[..8] + ".tmp";

    private static readonly Regex Carried = new(@"^(?<name>.+)\.(?:[0-9a-f]{8}|[0-9a-fA-F]{32})\.tmp$");
    private static readonly Regex Digest = new(@"^[0-9A-F]{16}\.[0-9a-f]{8}\.tmp$");

    public static string? RecordName(string file) =>
        Path.GetFileName(file) is var leaf && !Digest.IsMatch(leaf) && Carried.Match(leaf) is { Success: true } match ? match.Groups["name"].Value : null;

    public static bool Stranded(string temporary)
    {
        var (folder, leaf) = (Path.GetDirectoryName(temporary)!, Path.GetFileName(temporary));
        if (RecordName(leaf) is { } name) return !Path.Exists(Path.Combine(folder, name));
        return Digest.IsMatch(leaf) && !Directory.EnumerateFileSystemEntries(folder).Any(sibling => leaf.StartsWith(TemporaryPrefix(sibling), StringComparison.Ordinal));
    }

    public static RecordFile Classify(string path, Func<byte[], bool>? accept, TimeSpan? settle = null)
    {
        var full = Path.GetFullPath(path);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Read(full);
#endif
        while (true)
        {
            var real = new FileInfo(full);
            if (real.Exists) return new(full, RecordState.Live, full, real.LastWriteTimeUtc);
            var left = Temporaries(full).Select(file => new FileInfo(file)).Where(file => file.Exists)
                .OrderByDescending(file => file.LastWriteTimeUtc).ThenBy(file => file.Name, StringComparer.Ordinal).ToArray();
            if (left.FirstOrDefault(file => DateTime.UtcNow - file.LastWriteTimeUtc < (settle ?? TimeSpan.FromSeconds(5))) is { } fresh)
                return new(full, RecordState.Finishing, null, fresh.LastWriteTimeUtc);
            if (accept is not null && left.FirstOrDefault(file => Accepted(file.FullName, accept)) is { } settled)
                return new(full, RecordState.Recoverable, settled.FullName, settled.LastWriteTimeUtc);
            if (File.Exists(full)) continue;
            return left.Length > 0 ? new(full, RecordState.Corrupt, null, left[0].LastWriteTimeUtc) : new(full, RecordState.Missing, null, default);
        }
    }

    private static bool Accepted(string path, Func<byte[], bool> accept)
    {
        try
        {
            using var handle = CreateFile(Extended(path), GenericRead, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, OpenLink, IntPtr.Zero);
            if (handle.IsInvalid) return false;
            using var file = new FileStream(handle, FileAccess.Read, 1);
            var bytes = new byte[checked((int)file.Length)];
            file.ReadExactly(bytes);
            return accept(bytes);
        }
        catch { return false; }
    }

    public static RecordFile[] States(string folder, string pattern, Func<byte[], bool>? accept)
    {
        var full = Path.GetFullPath(folder);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(full);
#endif
        string?[] names;
        try
        {
            var left = Directory.EnumerateFiles(full, "*.tmp").Select(RecordName)
                .Where(name => name is not null && System.IO.Enumeration.FileSystemName.MatchesSimpleExpression(pattern, name));
            names = Directory.EnumerateFiles(full, pattern).Select(Path.GetFileName).Concat(left).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        }
        catch (DirectoryNotFoundException) { return []; }
        return names.Select(name => Classify(Path.Combine(full, name!), accept)).OrderBy(record => record.Path, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    public static RecordFile[] States<T>(string folder, string pattern) => States(folder, pattern, bytes => Accepts<T>(bytes, null));

    public static string[] Records<T>(string folder, string pattern) => States<T>(folder, pattern).Where(record => record.Present).Select(record => record.Path).ToArray();

    public static RecordFile Classify<T>(string path) => Classify(path, bytes => Accepts<T>(bytes, null));

    public static bool Complete(byte[] bytes) => Deserialize<JsonElement>(bytes).ValueKind != JsonValueKind.Null;

#if GOVERNOR_TEST_HOOKS
    internal static Action<string>? Listing { get; set; }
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
        string[] found;
        try
        {
            found = Directory.EnumerateFiles(directory, prefix + "*.tmp").Where(file => Digest.IsMatch(Path.GetFileName(file)))
                .Concat(Directory.EnumerateFiles(directory, name + ".*.tmp").Where(file => string.Equals(RecordName(file), name, StringComparison.OrdinalIgnoreCase))).ToArray();
        }
        catch (DirectoryNotFoundException) { return []; }
#if GOVERNOR_TEST_HOOKS
        return found.Select(TestStorage.Data);
#else
        return found;
#endif
    }

    public static bool Recover(string path, TimeSpan age, Func<byte[], bool> accept, FileStream lease)
    {
        var full = Owned(path, lease);
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(full);
#endif
        for (var attempt = 0; attempt < 16; attempt++)
        {
            if (Classify(full, accept, age) is not { State: RecordState.Recoverable, Source: { } source }) return false;
            using var file = CreateFile(Extended(source), ReadAndDelete, FileShare.Read, IntPtr.Zero, FileMode.Open, OpenLink, IntPtr.Zero);
            if (file.IsInvalid) continue;
            using var stream = new FileStream(file, FileAccess.Read, 1);
            bool complete;
            try
            {
                var bytes = new byte[checked((int)stream.Length)];
                stream.ReadExactly(bytes);
                complete = accept(bytes);
            }
            catch { complete = false; }
            if (!complete || !Rename(file, Extended(full), RenameInfo, 0)) continue;
            file.Dispose();
            ClearLeftovers(full);
            return true;
        }
        return false;
    }

    public static bool WriteStarted<T>(string path) => WriteStarted(path, bytes => Accepts<T>(bytes, null));

    public static bool WriteStarted(string path, Func<byte[], bool> accept) => Classify(path, accept).Present;

    private static bool Accepts<T>(byte[] bytes, string? expectedHash)
    {
        if (expectedHash is not null && !string.Equals(Hash(bytes), expectedHash, StringComparison.OrdinalIgnoreCase)) return false;
        Deserialize<T>(bytes);
        return true;
    }

    private const uint WriteAndDelete = 0x40010000;
    private const uint ReadAndDelete = 0x80010000;
    private const uint ReadAttributes = 0x80;
    private const uint GenericRead = 0x80000000;
    private const uint OpenLink = 0x200000;
    private const int RenameInfo = 3;
    private const int DispositionInfo = 4;
    private const int RenameInfoEx = 22;
    private const byte ReplaceExisting = 1;
    private const byte Posix = 2;
    private const byte ReplacePosix = 3;
    private const int FileExists = 80;
    private static readonly int[] RenameExUnsupported = [1, 50, 87];

    private sealed class TemporaryFile : IDisposable
    {
        public readonly FileStream Stream;
        private readonly string name, target;
        private string? identity;
        private bool held = true, finished, published;

        public TemporaryFile(string path)
        {
            target = path;
            for (var attempt = 0; ; attempt++)
            {
                name = TemporaryPath(path);
                var file = CreateFile(Extended(name), WriteAndDelete, FileShare.Read, IntPtr.Zero, FileMode.CreateNew, 0, IntPtr.Zero);
                if (!file.IsInvalid) { Stream = new FileStream(file, FileAccess.Write, 1); return; }
                if (Marshal.GetLastWin32Error() != FileExists || attempt == 15) Fail();
            }
        }

        public void Publish(bool replace)
        {
            finished = true;
            var current = new FileInfo(target);
            if (replace && current.Exists) File.SetCreationTimeUtc(Stream.SafeFileHandle, current.CreationTimeUtc);
            if (Rename(Stream.SafeFileHandle, Extended(target), RenameInfoEx, replace ? ReplacePosix : Posix)) { published = true; return; }
            if (!RenameExUnsupported.Contains(Marshal.GetLastWin32Error())) Fail();
            if (Rename(Stream.SafeFileHandle, Extended(target), RenameInfo, replace ? ReplaceExisting : (byte)0)) { published = true; return; }
            if (!replace) Fail();
            identity = Identity(Stream.SafeFileHandle);
            Stream.Dispose();
            held = false;
            if (!Ours()) throw new IOException("Another program replaced the temporary file " + name + ". It was left as it is.");
            try
            {
                if (File.Exists(target)) File.Replace(name, target, null, ignoreMetadataErrors: true);
                else File.Move(name, target);
            }
            catch (IOException error) when ((error.HResult & 0xffff) is 1176 or 1177 && !File.Exists(target))
            {
                File.Move(name, target);
            }
            published = true;
        }

        public void Dispose()
        {
            try
            {
                if (published || finished && !File.Exists(target)) return;
                if (held) SetFileInformationByHandle(Stream.SafeFileHandle, DispositionInfo, [1], 1);
                else if (Ours()) File.Delete(name);
            }
            finally { Stream.Dispose(); }
        }

        private bool Ours()
        {
            using var file = CreateFile(Extended(name), ReadAttributes, FileShare.ReadWrite | FileShare.Delete, IntPtr.Zero, FileMode.Open, OpenLink, IntPtr.Zero);
            return !file.IsInvalid && Identity(file) == identity;
        }
    }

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
        if (!File.Exists(full) && !Directory.Exists(full)) return "it does not exist";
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

    private static FileStream OpenShared(string path, Func<byte[], bool>? accept = null)
    {
#if GOVERNOR_TEST_HOOKS
        TestStorage.Read(path);
#endif
        for (var attempt = 0; ; attempt++)
        {
            var record = Classify(path, accept);
            try
            {
                if (record.Source is { } source) return new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                if (record.State == RecordState.Finishing && attempt >= 40) throw new FileNotFoundException(Finishing, record.Path);
                if (record.State is RecordState.Missing or RecordState.Corrupt && attempt >= 2) return new FileStream(record.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            }
            catch (FileNotFoundException) when (record.Source is not null) { continue; }
            catch (IOException error) when (error.HResult == unchecked((int)0x80070020) && attempt < 40) { Thread.Sleep(25); continue; }
            Thread.Sleep(5);
        }
    }

    private static string Extended(string full) => full.Length > 259 && !full.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\" + full : full;

    private static void CheckProperties(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.Object)
        {
            var names = new HashSet<string>(StringComparer.Ordinal);
            foreach (var property in element.EnumerateObject())
            {
                if (!names.Add(property.Name)) throw new InvalidDataException("Duplicate JSON property: " + property.Name);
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
        var lease = NativeFiles.OpenLock(full + ".lock");
        Leases.AddOrUpdate(lease, full);
        return lease;
    }
}
