#nullable enable
#if GOVERNOR_TEST_HOOKS
using System.Text.Json;
using System.Text.RegularExpressions;

namespace RooIndustries.Optimizer;

public static class TestStorage
{
    private const string Refusal = "The test data folder must stay inside a marked test fixture folder, without links.";

    public static string? DataRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT") is { Length: > 0 } path ? Folder(path) : null;

    public static string? RegistryRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT") is { Length: > 0 } key
        ? Regex.IsMatch(key, @"^Software\\RooIndustries[A-Za-z]*Fixture-[0-9a-f]{32}$", RegexOptions.CultureInvariant)
            ? key : throw new InvalidDataException("Test registry data must stay inside the run's own fixture key.")
        : null;

    public static string? DataTree => DataRoot is { } root ? Tree(root) : null;

    public static string Unlinked(string path)
    {
        var full = Path.GetFullPath(path);
        for (var item = new DirectoryInfo(full); item is not null; item = item.Parent)
            if ((item.Exists || File.Exists(item.FullName)) && item.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw Refuse();
        return full;
    }

    public static string UnlinkedTree(string path) => Tree(Unlinked(path));

    private static Exception Refuse()
    {
        Console.Out.WriteLine(JsonSerializer.Serialize(new { schemaVersion = 1, status = "failed", error = new { type = "TestStorageRefusal", message = Refusal } }));
        Console.Out.Flush();
        Console.Error.WriteLine(Refusal);
        Environment.Exit(1);
        return new InvalidOperationException(Refusal);
    }

    internal static string Data(string path)
    {
        if (DataRoot is not { } root) return path;
        var full = Path.GetFullPath(path);
        var inside = full.Equals(root, StringComparison.OrdinalIgnoreCase) || full.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        return inside ? Folder(full) : path;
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
                if (item is DirectoryInfo child) pending.Push(child);
            }
        }
        return root;
    }

    internal static string Folder(string path)
    {
        var full = Path.GetFullPath(path);
        var inside = new[] { RuntimeEnvironment.UserTemp, Path.GetTempPath() }
            .Select(temp => Path.TrimEndingDirectorySeparator(Path.GetFullPath(temp)) + Path.DirectorySeparatorChar)
            .Where(temp => full.StartsWith(temp, StringComparison.OrdinalIgnoreCase))
            .Select(temp => temp + full[temp.Length..].Split(Path.DirectorySeparatorChar)[0])
            .Any(folder => Path.GetFileName(folder).StartsWith("roo-industries-", StringComparison.OrdinalIgnoreCase)
                && File.Exists(Path.Combine(folder, "roo-industries-fixture.marker")));
        return inside ? Unlinked(full) : throw Refuse();
    }
}
#endif
