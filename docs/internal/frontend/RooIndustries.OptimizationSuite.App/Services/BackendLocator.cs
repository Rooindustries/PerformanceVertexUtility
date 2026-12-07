using System;
using System.IO;
using System.Linq;

namespace RooIndustries.OptimizationSuite.Services;

public sealed class BackendLocator
{
    public string? RepoRoot { get; }
    public string? SamplesDirectory => RepoRoot is null ? null : Path.Combine(RepoRoot, "backend", "samples");
    public string? CatalogsDirectory => RepoRoot is null ? null : Path.Combine(RepoRoot, "backend", "catalogs");
    public string? ScriptsDirectory => RepoRoot is null ? null : Path.Combine(RepoRoot, "backend", "scripts");
    public string? BrandDirectory => RepoRoot is null ? null : Path.Combine(RepoRoot, "assets", "brand", "roo-industries");

    public BackendLocator()
    {
        ClearInstalledOverrides();
        RepoRoot = ResolveRepoRoot();
    }

    public static bool Installed => RooIndustries.Optimizer.RuntimeEnvironment.Release || File.Exists(Path.Combine(AppContext.BaseDirectory, "hostpolicy.dll"));

    private static void ClearInstalledOverrides()
    {
        if (!Installed) return;
        foreach (var name in Environment.GetEnvironmentVariables().Keys.Cast<string>().Where(name => name.StartsWith(RooIndustries.Optimizer.BrandCompatibility.LegacyEnvironmentPrefix, StringComparison.OrdinalIgnoreCase)).ToArray())
        {
#if ROO_INDUSTRIES_TEST_HOOKS
            if (name.StartsWith("ROO_INDUSTRIES_TEST_", StringComparison.OrdinalIgnoreCase)) continue;
#endif
            Environment.SetEnvironmentVariable(name, null);
        }
    }

    public bool SamplesAvailable => SamplesDirectory is not null && Directory.Exists(SamplesDirectory);
    public bool ScriptsAvailable => ScriptsDirectory is not null && Directory.Exists(ScriptsDirectory);

    private static string? ResolveRepoRoot()
    {
        if (RooIndustries.Optimizer.RuntimeEnvironment.Release) return Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory));
        var overrideRoot = RooIndustries.Optimizer.BrandCompatibility.EnvironmentValue("ROO_INDUSTRIES_BACKEND_ROOT");
        if (!string.IsNullOrWhiteSpace(overrideRoot) && IsRepoRoot(overrideRoot))
        {
            return overrideRoot;
        }

        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (IsRepoRoot(dir.FullName))
            {
                return dir.FullName;
            }

            dir = dir.Parent;
        }

        return null;
    }

    private static bool IsRepoRoot(string path)
    {
        return Directory.Exists(Path.Combine(path, "backend", "samples"));
    }
}
