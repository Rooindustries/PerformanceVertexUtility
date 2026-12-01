using System;
using System.Collections.Generic;
using System.Threading;

namespace RooIndustries.Optimization.ProcessOutput
{
    public static partial class ProcessStop
    {
        public static Action<int> AfterOpenForTests;
        public static Action<int> BeforeKillForTests;
        public static int TimeoutForTests;
        public static int IdentityFailureForTests;
        public static int SlowExitForTests;
        private static readonly Dictionary<int, DateTime> Requested = new Dictionary<int, DateTime>();

        static partial void OpenHook(int processId)
        {
            if (AfterOpenForTests != null) AfterOpenForTests(processId);
        }

        static partial void KillHook(int processId)
        {
            if (BeforeKillForTests != null) BeforeKillForTests(processId);
            if (SlowExitForTests > 0) Requested[processId] = DateTime.UtcNow;
        }

        static partial void IdentityHook(ref int error)
        {
            if (IdentityFailureForTests != 0) error = IdentityFailureForTests;
        }

        static partial void WaitHook(int processId, ref uint wait)
        {
            DateTime requested;
            if (SlowExitForTests > 0 && Requested.TryGetValue(processId, out requested))
            {
                TimeSpan left = requested.AddMilliseconds(SlowExitForTests) - DateTime.UtcNow;
                if (left > TimeSpan.Zero) Thread.Sleep(left);
            }
            if (processId == TimeoutForTests) wait = 0x102;
        }
    }
}
