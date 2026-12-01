#if GOVERNOR_TEST_HOOKS
namespace RooIndustries.Optimization.ProcessOutput;

public static partial class ProcessStop
{
    internal static int TimeoutForTest { get; set; }
    internal static int IdentityFailureForTest { get; set; }
    internal static Action<int> OpenForTest { get; set; }

    static partial void OpenHook(int processId) => OpenForTest?.Invoke(processId);

    static partial void IdentityHook(ref int error)
    {
        if (IdentityFailureForTest != 0) error = IdentityFailureForTest;
    }

    static partial void WaitHook(int processId, ref uint wait)
    {
        if (processId == TimeoutForTest) wait = 0x102;
    }
}
#endif
