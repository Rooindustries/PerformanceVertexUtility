using System;

namespace RooIndustries.Optimization.ProcessOutput
{
    public static partial class ProcessStop
    {
        public static Action<int> AfterOpenForTests;
        public static Action<int> BeforeKillForTests;
        public static int TimeoutForTests;
        public static int IdentityFailureForTests;

        static partial void OpenHook(int processId)
        {
            if (AfterOpenForTests != null) AfterOpenForTests(processId);
        }

        static partial void KillHook(int processId)
        {
            if (BeforeKillForTests != null) BeforeKillForTests(processId);
        }

        static partial void IdentityHook(ref int error)
        {
            if (IdentityFailureForTests != 0) error = IdentityFailureForTests;
        }

        static partial void WaitHook(int processId, ref uint wait)
        {
            if (processId == TimeoutForTests) wait = 0x102;
        }
    }
}
