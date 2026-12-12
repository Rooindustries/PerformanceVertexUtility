using System.Diagnostics;

namespace RooIndustries.OptimizationSuite.Services;

public sealed partial class OptimizerService
{
    public async Task<ProcessPriorityClass> PreloadOrderAsync(string key, string raise)
    {
        Task Foreground() => TweakReadAsync(key, TimeSpan.Zero, false, () => Task.FromResult("foreground"));
        if (raise is "before preload" or "on return") await Foreground();
        var priority = default(ProcessPriorityClass);
        await TweakReadAsync(key, TimeSpan.Zero, true, async () =>
        {
            if (raise == "before start") await Foreground();
            using var launcher = Process.GetCurrentProcess();
            var original = launcher.PriorityClass;
            launcher.PriorityClass = ProcessPriorityClass.BelowNormal;
            Process Start()
            {
                try
                {
                    return Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
                        "/d /q /c set /p ready= & powershell.exe -NoProfile -NonInteractive -Command \"[Diagnostics.Process]::GetCurrentProcess().PriorityClass\"")
                    {
                        RedirectStandardInput = true, RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true
                    }) ?? throw new InvalidOperationException("Could not start the preload helper.");
                }
                finally { launcher.PriorityClass = original; }
            }
            using var helper = Start();
            try
            {
                if (raise == "during start") await Foreground();
                HostPriority.Value?.Register(helper);
                if (raise is "after registration" or "on return")
                {
                    if (raise == "after registration" && helper.PriorityClass != ProcessPriorityClass.BelowNormal) throw new InvalidOperationException("The preload did not start at background priority.");
                    await Foreground();
                }
                helper.Refresh();
                priority = helper.PriorityClass;
                helper.StandardInput.WriteLine("ready");
                var child = await helper.StandardOutput.ReadLineAsync();
                if (child != "Normal") throw new InvalidOperationException($"{key} raised {raise}: helper {priority}, later child {child}.");
                return "preloaded";
            }
            finally
            {
                helper.StandardInput.Close();
                await helper.WaitForExitAsync();
            }
        });
        return priority;
    }
}
