using System;

namespace RooIndustries.Optimization.ProcessOutput
{
    public sealed partial class Tree
    {
        public static Action BeforeNeverRanCheckForTests;
        public static Action BeforeNeverRanStopForTests;
        public static Action<string, long> NeverRanTraceForTests;
        public static bool ClockBehindForTests;

        static partial void NeverRanTimeHook(ref long now, long created)
        {
            if (ClockBehindForTests) now = created - 1;
            NeverRanTraceHook("ageTicks", now - created);
        }

        static partial void NeverRanTraceHook(string step, long value)
        {
            if (NeverRanTraceForTests != null) NeverRanTraceForTests(step, value);
        }

        static partial void NeverRanCheckHook()
        {
            if (BeforeNeverRanCheckForTests != null) BeforeNeverRanCheckForTests();
        }

        static partial void NeverRanStopHook()
        {
            if (BeforeNeverRanStopForTests != null) BeforeNeverRanStopForTests();
        }
    }
}
