#if GOVERNOR_TEST_HOOKS
namespace RooIndustries.Optimization.ProcessOutput;

public static partial class ProcessStop
{
    internal static int TimeoutForTest { get; set; }

    static partial void WaitHook(int processId, ref uint wait)
    {
        if (processId == TimeoutForTest) wait = 0x102;
    }
}
#endif
