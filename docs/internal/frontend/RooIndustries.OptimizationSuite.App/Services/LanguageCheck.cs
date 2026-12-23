using System;
using System.Diagnostics;
using System.Threading;
using System.Threading.Tasks;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public static class LanguageCheck
{
    public static async Task RequireFullLanguageAsync()
    {
        if (await FailureAsync().ConfigureAwait(false) is { } failure) throw new InvalidOperationException(failure);
    }

    public static Task<string?> FailureAsync() => Task.Run(ReadFailureAsync);

    private static async Task<string?> ReadFailureAsync()
    {
        var start = RuntimeEnvironment.PowerShell(RuntimeEnvironment.HelperScript("FullLanguage.Common.ps1"), []);
        using var process = new Process { StartInfo = start };
        if (!process.Start()) return AppLog.Failed;
        using var readJob = ProcessJob.OwnRead(process);
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(45));
        try { await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
        catch (OperationCanceledException)
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            await process.WaitForExitAsync().ConfigureAwait(false);
            return AppLog.TimedOut;
        }
        await output.ConfigureAwait(false);
        var stderr = await error.ConfigureAwait(false);
        return process.ExitCode == 0 ? null : AppLog.Explain("backend", stderr, AppLog.Failed);
    }
}
