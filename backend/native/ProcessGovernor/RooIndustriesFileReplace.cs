using System;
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

    public void Swap(Action confirm, string temporary, string target, bool ignoreMetadataErrors)
    {
        bool exists = false, gone = false;
        Run(delegate
        {
            exists = File.Exists(target);
            confirm();
        }, delegate
        {
            if (!exists)
            {
                File.Move(temporary, target);
                return;
            }
            try
            {
                File.Replace(temporary, target, null, ignoreMetadataErrors);
            }
            catch (IOException error)
            {
                int code = error.HResult & 0xffff;
                if ((code != 1176 && code != 1177) || File.Exists(target)) throw;
                gone = true;
            }
        });
        if (gone) Run(confirm, delegate { File.Move(temporary, target); });
    }

    public void Run(Action confirm, Action replace)
    {
        while (true)
        {
            try
            {
                if (confirm != null) confirm();
                if (elapsed() >= Bound)
                {
                    if (refused != null) ExceptionDispatchInfo.Capture(refused).Throw();
                    throw new TimeoutException("The save did not finish within 2 seconds, so the file was left as it was.");
                }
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
