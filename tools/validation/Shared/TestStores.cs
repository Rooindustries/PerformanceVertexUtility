#nullable enable
internal static class TestStores
{
    internal static RooIndustries.Optimizer.TweakChoiceStore Choices(string path)
    {
        var full = Path.GetFullPath(path);
        var temp = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Path.GetTempPath())) + Path.DirectorySeparatorChar;
        if (!full.StartsWith(temp, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Test choices stay in the temp folder: " + full);
#pragma warning disable RS0030
        return new RooIndustries.Optimizer.TweakChoiceStore(full);
#pragma warning restore RS0030
    }
#if ROO_INDUSTRIES_TEST_HOOKS
    internal static RooIndustries.OptimizationSuite.Services.SettingsStore Settings()
    {
#pragma warning disable RS0030
        return new RooIndustries.OptimizationSuite.Services.SettingsStore();
#pragma warning restore RS0030
    }
#endif
}
