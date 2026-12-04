using System;
using System.Diagnostics;
using System.Threading;

public static class RooIndustriesFileReplace
{
    public static readonly TimeSpan Bound = TimeSpan.FromSeconds(2);
    private const int SharingViolation = unchecked((int)0x80070020);

    public static void Run(Action replace)
    {
        Stopwatch held = Stopwatch.StartNew();
        Run(replace, delegate { return held.Elapsed; }, Thread.Sleep);
    }

    public static void Run(Action replace, Func<TimeSpan> elapsed, Action<int> sleep)
    {
        while (true)
        {
            try
            {
                replace();
                return;
            }
            catch (Exception error)
            {
                if (error.HResult != SharingViolation || elapsed() >= Bound) throw;
            }
            sleep(25);
        }
    }
}
