using System.Diagnostics;

namespace RooIndustries.OptimizationSuite.Services;

public sealed partial class OptimizerService
{
    public async Task<ProcessPriorityClass> PreloadOrderAsync(string key, string raise)
    {
        Task Foreground() => TweakReadAsync(key, TimeSpan.Zero, false, () => Task.FromResult("foreground"));
        if (raise == "before preload") await Foreground();
        var priority = default(ProcessPriorityClass);
        await TweakReadAsync(key, TimeSpan.Zero, true, async () =>
        {
            if (raise == "before start") await Foreground();
            using var helper = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /q")
            {
                RedirectStandardInput = true, UseShellExecute = false, CreateNoWindow = true
            }) ?? throw new InvalidOperationException("Could not start the preload helper.");
            try
            {
                if (raise == "during start") await Foreground();
                HostPriority.Value?.Register(helper);
                if (raise == "after registration")
                {
                    if (helper.PriorityClass != ProcessPriorityClass.BelowNormal) throw new InvalidOperationException("The preload did not start at background priority.");
                    await Foreground();
                }
                helper.Refresh();
                priority = helper.PriorityClass;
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
