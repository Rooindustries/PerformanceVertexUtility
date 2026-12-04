using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

internal static class HeldSettingsChecks
{
    private const int SharingViolation = unchecked((int)0x80070020);

    public static void Run(Action<bool, string> check)
    {
        var path = Path.Combine(BrandCompatibility.LocalDataRoot, "settings.json");
        var original = File.Exists(path) ? File.ReadAllBytes(path) : null;
        try
        {
            var store = new SettingsStore();
            check(store.Set("heldSaveProbe", "before") is null, "Settings save while nothing holds the file");
            var before = File.ReadAllBytes(path);
            var shell = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
            var code = "$s=[IO.File]::Open('" + path.Replace("'", "''") + "','Open','Read','ReadWrite');[Console]::Out.WriteLine('held');Start-Sleep -Milliseconds 5000;$s.Dispose()";
            var start = new ProcessStartInfo(shell) { RedirectStandardOutput = true };
            foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(code)) }) start.ArgumentList.Add(argument);
            string? error;
            var clock = new Stopwatch();
            using (var holder = RooIndustriesJobChild.Start(start))
            {
                if (holder.ReadLine(60000, "The settings holder") != "held") holder.Stop("The settings holder never held the file.");
                clock.Start();
                error = store.Set("heldSaveProbe", "during");
                clock.Stop();
                holder.Finish(30000, "The settings holder");
            }
            Console.WriteLine($"Settings save under a 5 s hold: {clock.ElapsedMilliseconds} ms {error}");
            check(error == Marshal.GetExceptionForHR(SharingViolation)!.Message && clock.Elapsed >= TimeSpan.FromSeconds(1.9) && clock.Elapsed < TimeSpan.FromSeconds(3)
                && store.Get("heldSaveProbe") == "before" && File.ReadAllBytes(path).SequenceEqual(before) && !OperationFiles.Temporaries(path).Any(),
                $"A settings save another program holds past about 2 s returns the sharing error and keeps the saved settings ({clock.ElapsedMilliseconds} ms): {error}");
        }
        finally
        {
            if (original is null) File.Delete(path);
            else File.WriteAllBytes(path, original);
        }
    }
}
