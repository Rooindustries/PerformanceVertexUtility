using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;

static class BoundedChild
{
    public static (string Output, string Error) Read(Process process, TimeSpan limit, string label)
    {
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        var clock = Stopwatch.StartNew();
        if (!process.WaitForExit(limit)) Stop(process, label + " did not exit within " + limit.TotalSeconds + " s", output, error);
        var left = limit - clock.Elapsed;
        if (!Task.WaitAll([output, error], left > TimeSpan.Zero ? left : TimeSpan.Zero))
            Stop(process, label + " exited but a process it started kept its output open", output, error);
        return (output.Result, error.Result);
    }

    public static string? Line(Process process, TimeSpan limit, string label)
    {
        var line = process.StandardOutput.ReadLineAsync();
        if (!line.Wait(limit)) Stop(process, label + " printed nothing within " + limit.TotalSeconds + " s", line);
        return line.Result;
    }

    [DoesNotReturn]
    public static void Stop(Process process, string message, params Task[] reads)
    {
        try { process.Kill(entireProcessTree: true); }
        catch (Exception error) when (error is InvalidOperationException or AggregateException or Win32Exception) { }
        process.WaitForExit(TimeSpan.FromSeconds(30));
        foreach (var read in reads)
        {
            try { read.Wait(TimeSpan.FromSeconds(10)); }
            catch (AggregateException) { }
        }
        var said = reads.OfType<Task<string>>().Where(read => read.IsCompletedSuccessfully).Select(read => read.Result.Trim());
        throw new TimeoutException(message + ". Output: " + string.Join(" ", said));
    }
}
