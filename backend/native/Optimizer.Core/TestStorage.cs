#nullable enable
#if GOVERNOR_TEST_HOOKS || ROO_INDUSTRIES_TEST_HOOKS
using System.Text.Json;
using System.Text.RegularExpressions;

namespace RooIndustries.Optimizer;

public static class TestStorage
{
    private const string Refusal = "The test data folder must stay inside a marked test fixture folder, without links.";
    private static readonly HashSet<string> AppFiles = new(StringComparer.OrdinalIgnoreCase);

    public static string? DataRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT") is { Length: > 0 } path ? Folder(RuntimeEnvironment.Fixture(path)) : null;

    public static string RegistryRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT") is { Length: > 0 } key
        ? Regex.IsMatch(key, @"^Software\\RooIndustries[A-Za-z]*Fixture-[0-9a-f]{32}$", RegexOptions.CultureInvariant)
            ? key : throw new InvalidDataException("Test registry data must stay inside the run's own fixture key.")
        : throw new InvalidOperationException(Unset);

    public static string? DataTree => DataRoot is { } root ? Tree(root) : null;

    public const string Unset = "Test builds keep the app's data only in the run's own test folder and registry key. Set ROO_INDUSTRIES_TEST_DATA_ROOT to a folder inside a marked fixture folder and ROO_INDUSTRIES_TEST_REGISTRY_ROOT to the run's fixture key.";

    public static string AppRoot(Func<string, string> resolve)
    {
        if (DataTree is not { } root)
        {
            _ = RegistryRoot;
            return Redirected ? resolve(Unlinked(RuntimeEnvironment.LocalAppData)) : throw new InvalidOperationException(Unset);
        }
        Data(Path.GetDirectoryName(root)!);
        return root;
    }

    public static bool HoldsAppData(string child)
    {
        if (DataRoot is null) _ = RegistryRoot;
        Data(child);
        return DataRoot is not null || Redirected;
    }

    private static bool Redirected => Fixture(Path.GetFullPath(RuntimeEnvironment.LocalAppData)) is not null;

    private static bool ProfileData(string full) => !Redirected && new[] { "RooIndustriesOptimizationSuite", BrandCompatibility.LegacyDataFolder }
        .Select(leaf => Path.Combine(Path.GetFullPath(RuntimeEnvironment.LocalAppData), leaf))
        .Any(folder => full.Equals(folder, StringComparison.OrdinalIgnoreCase) || full.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));

    public static string Unlinked(string path)
    {
        var full = Path.GetFullPath(path);
        for (var item = new DirectoryInfo(full); item is not null; item = item.Parent)
            if ((item.Exists || File.Exists(item.FullName)) && item.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw Refuse();
        if (File.Exists(full) && NativeFiles.Names(full) is not (null or 1)) throw Refuse();
        return full;
    }

    public static string UnlinkedTree(string path) => Tree(Unlinked(path));

    public static void AllowAppFile(string path) => AppFiles.Add(Unlinked(path));

    private static Exception Refuse()
    {
        Console.Out.WriteLine(JsonSerializer.Serialize(new { schemaVersion = 1, status = "failed", error = new { type = "TestStorageRefusal", message = Refusal } }));
        Console.Out.Flush();
        Environment.Exit(1);
        return new InvalidOperationException(Refusal);
    }

    internal static string Read(string path) =>
        DataRoot is not null && AppFiles.Contains(Path.GetFullPath(path)) ? Unlinked(path) : Data(path);

    internal static string Data(string path)
    {
        var full = Path.GetFullPath(path);
        if (DataRoot is not { } root) return ProfileData(full) ? throw new InvalidOperationException(Unset) : path;
        var fixture = Fixture(root)!;
        var inside = full.Equals(fixture, StringComparison.OrdinalIgnoreCase)
            || full.StartsWith(fixture + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        return inside ? Unlinked(full) : throw Refuse();
    }

    private static string Tree(string root)
    {
        var pending = new Stack<DirectoryInfo>([new DirectoryInfo(root)]);
        while (pending.TryPop(out var folder))
        {
            if (!folder.Exists) continue;
            foreach (var item in folder.EnumerateFileSystemInfos())
            {
                if (item.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw Refuse();
                if (item is FileInfo && NativeFiles.Names(item.FullName) is not (null or 1)) throw Refuse();
                if (item is DirectoryInfo child) pending.Push(child);
            }
        }
        return root;
    }

    internal static string Folder(string path)
    {
        var full = Path.GetFullPath(path);
        return Fixture(full) is not null ? Unlinked(full) : throw Refuse();
    }

    private static string? Fixture(string full) => new[] { RuntimeEnvironment.UserTemp, Path.GetTempPath() }
        .Select(temp => Path.TrimEndingDirectorySeparator(Path.GetFullPath(temp)) + Path.DirectorySeparatorChar)
        .Where(temp => full.StartsWith(temp, StringComparison.OrdinalIgnoreCase))
        .Where(temp => Marked(temp + full[temp.Length..].Split(Path.DirectorySeparatorChar)[0]))
        .Select(_ => Innermost(full))
        .FirstOrDefault();

    private static string Innermost(string full)
    {
        var folder = full;
        while (!Marked(folder)) folder = Path.GetDirectoryName(folder)!;
        return folder;
    }

    private static bool Marked(string folder) =>
        Path.GetFileName(folder).StartsWith("roo-industries-", StringComparison.OrdinalIgnoreCase)
        && new FileInfo(Path.Combine(folder, "roo-industries-fixture.marker")) is { Exists: true } marker
        && !marker.Attributes.HasFlag(FileAttributes.ReparsePoint);
}
#endif
