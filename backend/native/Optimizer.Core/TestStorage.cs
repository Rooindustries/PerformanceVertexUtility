#nullable enable
#if GOVERNOR_TEST_HOOKS
using System.Text.RegularExpressions;

namespace RooIndustries.Optimizer;

internal static class TestStorage
{
    public static string? DataRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_DATA_ROOT") is { Length: > 0 } path ? Folder(path) : null;

    public static string? RegistryRoot => Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT") is { Length: > 0 } key
        ? Regex.IsMatch(key, @"^Software\\RooIndustries[A-Za-z]*Fixture-[0-9a-f]{32}$", RegexOptions.CultureInvariant)
            ? key : throw new InvalidDataException("Test registry data must stay inside the run's own fixture key.")
        : null;

    private static string Folder(string path)
    {
        var full = Path.GetFullPath(path);
        foreach (var temp in new[] { RuntimeEnvironment.UserTemp, Path.GetTempPath() })
            if (full.StartsWith(Path.Combine(temp, "roo-industries-"), StringComparison.OrdinalIgnoreCase)) return full;
        throw new InvalidDataException("The test data folder must stay inside an isolated temporary folder.");
    }
}
#endif
