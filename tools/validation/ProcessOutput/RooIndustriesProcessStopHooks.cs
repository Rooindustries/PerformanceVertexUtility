using System;
using System.Collections.Generic;
using System.Threading;

namespace RooIndustries.Optimization.ProcessOutput
{
    public static partial class ProcessStop
    {
        public static Action<int> AfterOpenForTests;
        public static Action<int> BeforeKillForTests;
        public static Action<int> AfterRefusalForTests;
        public static int RefusalWaitPauseForTests;
        public static int TimeoutForTests;
        public static int IdentityFailureForTests;
        public static readonly Dictionary<int, int> SlowExitForTests = new Dictionary<int, int>();
        private static readonly Dictionary<int, DateTime> Requested = new Dictionary<int, DateTime>();

        static partial void OpenHook(int processId)
        {
            if (AfterOpenForTests != null) AfterOpenForTests(processId);
        }

        static partial void KillHook(int processId)
        {
            if (BeforeKillForTests != null) BeforeKillForTests(processId);
            if (SlowExitForTests.ContainsKey(processId)) Requested[processId] = DateTime.UtcNow;
        }

        static partial void RefusalHook(int processId)
        {
            if (AfterRefusalForTests != null) AfterRefusalForTests(processId);
        }

        static partial void WaitingHook()
        {
            if (RefusalWaitPauseForTests > 0) Thread.Sleep(RefusalWaitPauseForTests);
        }

        static partial void IdentityHook(ref int error)
        {
            if (IdentityFailureForTests != 0) error = IdentityFailureForTests;
        }

        static partial void WaitHook(int processId, int timeoutMilliseconds, ref uint wait)
        {
            DateTime requested;
            int exit;
            if (SlowExitForTests.TryGetValue(processId, out exit) && Requested.TryGetValue(processId, out requested))
            {
                TimeSpan left = requested.AddMilliseconds(exit) - DateTime.UtcNow;
                if (left.TotalMilliseconds > timeoutMilliseconds)
                {
                    Thread.Sleep(timeoutMilliseconds);
                    wait = 0x102;
                }
                else if (left > TimeSpan.Zero) Thread.Sleep(left);
            }
            if (processId == TimeoutForTests) wait = 0x102;
        }
    }
}
