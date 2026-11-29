#nullable enable
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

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
    public static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = false,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        WriteIndented = true,
    };

    public static T Read<T>(string path, string? expectedHash = null)
    {
        using var file = OpenShared(path);
        var bytes = new byte[checked((int)file.Length)];
        file.ReadExactly(bytes);
        if (expectedHash is not null && !string.Equals(Hash(bytes), expectedHash, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Reviewed operation bytes changed. Create a new preview.");
        return Deserialize<T>(bytes);
    }

    public static (T Value, string Hash) ReadHashed<T>(string path)
    {
        using var file = OpenShared(path);
        var bytes = new byte[checked((int)file.Length)];
        file.ReadExactly(bytes);
        return (Deserialize<T>(bytes), Hash(bytes));
    }

    public static T Deserialize<T>(byte[] bytes)
    {
        using var document = JsonDocument.Parse(bytes);
        CheckProperties(document.RootElement);
        return document.RootElement.Deserialize<T>(Json) ?? throw new InvalidDataException("Operation data is empty.");
    }

    public static void Write<T>(string path, T value)
    {
        path = Path.GetFullPath(path);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = WriteTemporary(path, JsonSerializer.SerializeToUtf8Bytes(value, Json));
        try
        {
            var current = new FileInfo(path);
            if (current.Exists) File.SetCreationTimeUtc(temporary, current.CreationTimeUtc);
            if (!RenamedOver(temporary, path))
            {
                try
                {
                    if (File.Exists(path)) File.Replace(temporary, path, null, ignoreMetadataErrors: true);
                    else File.Move(temporary, path);
                }
                catch (IOException error) when ((error.HResult & 0xffff) is 1176 or 1177 && !File.Exists(path))
                {
                    File.Move(temporary, path);
                }
            }
        }
        finally { if (File.Exists(path)) File.Delete(temporary); }
    }

    public static string WriteTemporary(string path, byte[] bytes)
    {
        for (var attempt = 0; ; attempt++)
        {
            var temporary = TemporaryPath(path);
            FileStream output;
            try { output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None); }
            catch (IOException) when (attempt < 15 && File.Exists(temporary)) { continue; }
            try
            {
                using (output) { output.Write(bytes); output.Flush(flushToDisk: true); }
                return temporary;
            }
            catch { File.Delete(temporary); throw; }
        }
    }

    public static string TemporaryPrefix(string path) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFileName(path))))[..16] + ".";

    public static string TemporaryPath(string path) =>
        Path.Combine(Path.GetDirectoryName(Path.GetFullPath(path))!, TemporaryPrefix(path) + Guid.NewGuid().ToString("N")[..8] + ".tmp");

    public static IEnumerable<string> Temporaries(string path)
    {
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        if (!Directory.Exists(directory)) return [];
        var legacy = Directory.EnumerateFiles(directory, Path.GetFileName(path) + ".*.tmp");
        return Directory.EnumerateFiles(directory, TemporaryPrefix(path) + "*.tmp").Concat(legacy);
    }

    private const uint DeleteAccess = 0x110000;
    private const int RenameInfo = 3;
    private const int RenameInfoEx = 22;
    private const byte ReplaceExisting = 1;
    private const byte ReplacePosix = 3;
    private const int UnsupportedHere = 87;

    private static bool RenamedOver(string temporary, string path)
    {
        var share = FileShare.ReadWrite | FileShare.Delete;
        using var file = CreateFile(temporary, DeleteAccess, share, IntPtr.Zero, FileMode.Open, 0, IntPtr.Zero);
        if (file.IsInvalid) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        var name = Encoding.Unicode.GetBytes(path);
        var offset = IntPtr.Size == 8 ? 20 : 12;
        var rename = new byte[offset + 4 + name.Length];
        rename[0] = ReplacePosix;
        BitConverter.TryWriteBytes(rename.AsSpan(offset - 4), name.Length);
        name.CopyTo(rename, offset);
        if (SetFileInformationByHandle(file, RenameInfoEx, rename, rename.Length)) return true;
        if (Marshal.GetLastWin32Error() != UnsupportedHere) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        rename[0] = ReplaceExisting;
        return SetFileInformationByHandle(file, RenameInfo, rename, rename.Length);
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(
        string path, uint access, FileShare share, IntPtr security, FileMode mode, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, byte[] information, int length);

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

    private static FileStream OpenShared(string path)
    {
        for (var attempt = 0; ; attempt++)
        {
            try { return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
            catch (FileNotFoundException) when (attempt < 40 && (attempt < 2 || WriteInProgress(path))) { Thread.Sleep(5); }
            catch (FileNotFoundException) when (attempt < 41 && RecoverOrphan(path)) { }
            catch (IOException error) when (error.HResult == unchecked((int)0x80070020) && attempt < 40) { Thread.Sleep(25); }
        }
    }

    public static bool WriteStarted(string path) => File.Exists(path) || Temporaries(path).Any();

    private static bool RecoverOrphan(string path)
    {
        var full = Path.GetFullPath(path);
        if (File.Exists(full)) return false;
        var aged = Temporaries(full).Where(file => DateTime.UtcNow - File.GetLastWriteTimeUtc(file) >= TimeSpan.FromSeconds(5));
        foreach (var candidate in aged.OrderByDescending(File.GetLastWriteTimeUtc))
        {
            try
            {
                byte[] bytes;
                using (var stream = new FileStream(candidate, FileMode.Open, FileAccess.Read, FileShare.None)) { bytes = new byte[stream.Length]; stream.ReadExactly(bytes); }
                using var document = JsonDocument.Parse(bytes);
                File.Move(candidate, full);
                return true;
            }
            catch (Exception error) when (error is IOException or JsonException or UnauthorizedAccessException) { }
        }
        return false;
    }

    private static bool WriteInProgress(string path)
        => Temporaries(path).Any(file => DateTime.UtcNow - File.GetLastWriteTimeUtc(file) < TimeSpan.FromSeconds(5));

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
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        return NativeFiles.OpenLock(full + ".lock");
    }
}
