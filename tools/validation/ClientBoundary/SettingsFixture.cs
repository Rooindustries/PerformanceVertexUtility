using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

internal static class SettingsFixture
{
    public static void Run(Action<string, FileAttributes> check)
    {
        var root = BrandCompatibility.LocalDataRoot;
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, "settings.json");
        byte[]? original = null;
        try
        {
            original = File.ReadAllBytes(path);
        }
        catch (FileNotFoundException)
        {
            if (new SettingsStore().Set("reducedEffects", "1") is { } error)
                throw new InvalidOperationException(error);
        }
        var attributes = File.GetAttributes(path);
        try
        {
            check(path, attributes);
        }
        finally
        {
            if (File.Exists(path)) File.SetAttributes(path, attributes & ~FileAttributes.ReadOnly);
            if (original is null) File.Delete(path);
            else
            {
                File.WriteAllBytes(path, original);
                File.SetAttributes(path, attributes);
            }
        }
    }
}
