using Microsoft.Win32;

static class MachineKeyBaseline
{
    public static string Snapshot() => string.Join("\n", new[] { @"SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots", @"SOFTWARE\RooIndustries\OptimizationSuite\SuspendedForMove" }.Select(path =>
    {
        using var key = Registry.LocalMachine.OpenSubKey(path);
        if (key is null) return path + " absent";
        var values = key.GetValueNames().Order(StringComparer.OrdinalIgnoreCase).Select(name => name + "=" + key.GetValueKind(name) + ":" + Convert.ToString(key.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames), System.Globalization.CultureInfo.InvariantCulture));
        return path + " keys " + key.SubKeyCount + " " + string.Join("|", values);
    }));
}
