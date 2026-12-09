using Microsoft.Win32;
using RooIndustries.Optimizer;

static class MachineKeyBaseline
{
    private static string[] missing = [];

    public static void Capture()
    {
        var found = new List<string>();
        foreach (var path in new[] { PolicyRootSecurity.MarkerKey, DataFolder.SuspendKey })
        {
            var prefix = "";
            foreach (var part in path.Split('\\'))
            {
                prefix = prefix.Length == 0 ? part : prefix + "\\" + part;
                using var key = Registry.LocalMachine.OpenSubKey(prefix);
                if (key is null && !found.Contains(prefix, StringComparer.OrdinalIgnoreCase)) found.Add(prefix);
            }
        }
        missing = [.. found.OrderByDescending(path => path.Split('\\').Length)];
    }

    public static bool Prune()
    {
        var restored = true;
        foreach (var path in missing)
        {
            using (var key = Registry.LocalMachine.OpenSubKey(path))
            {
                if (key is null) continue;
                if (key.ValueCount != 0 || key.SubKeyCount != 0) { restored = false; continue; }
            }
            Registry.LocalMachine.DeleteSubKey(path, false);
        }
        return restored;
    }
}
