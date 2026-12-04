using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.ExceptionServices;
using System.Threading;

public sealed class RooIndustriesFileReplace
{
    private static readonly TimeSpan Bound = TimeSpan.FromSeconds(2);
    private const int SharingViolation = unchecked((int)0x80070020);
    private readonly Func<TimeSpan> elapsed;
    private readonly Action<int> sleep;
    private Exception refused;

    public RooIndustriesFileReplace()
    {
        Stopwatch held = Stopwatch.StartNew();
        elapsed = delegate { return held.Elapsed; };
        sleep = Thread.Sleep;
    }

    public RooIndustriesFileReplace(Func<TimeSpan> elapsed, Action<int> sleep)
    {
        this.elapsed = elapsed;
        this.sleep = sleep;
    }

    public static bool Writing(DateTime written)
    {
        return DateTime.UtcNow - written < TimeSpan.FromSeconds(5);
    }

    public static void Sweep(IEnumerable<string> temporaries)
    {
        try
        {
            foreach (string temporary in temporaries)
            {
                try
                {
                    if (!Writing(File.GetLastWriteTimeUtc(temporary))) File.Delete(temporary);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public void Swap(Action confirm, string temporary, string target)
    {
        Run(confirm, delegate
        {
            try
            {
                if (File.Exists(target)) File.Replace(temporary, target, null, true);
                else File.Move(temporary, target);
            }
            catch (IOException error)
            {
                int code = error.HResult & 0xffff;
                if ((code != 1176 && code != 1177) || File.Exists(target)) throw;
                File.Move(temporary, target);
            }
        });
    }

    public void Run(Action confirm, Action replace)
    {
        while (true)
        {
            if (refused != null && elapsed() >= Bound) ExceptionDispatchInfo.Capture(refused).Throw();
            if (confirm != null) confirm();
            try
            {
                replace();
                return;
            }
            catch (Exception error)
            {
                bool late = elapsed() >= Bound;
                if (late && refused != null) ExceptionDispatchInfo.Capture(refused).Throw();
                if (error.HResult != SharingViolation || late) throw;
                refused = error;
            }
            sleep(25);
        }
    }
}
