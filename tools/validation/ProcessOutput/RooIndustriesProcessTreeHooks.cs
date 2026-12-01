using System;

namespace RooIndustries.Optimization.ProcessOutput
{
    public sealed partial class Tree
    {
        public static Action BeforeNeverRanCheckForTests;
        public static Action BeforeNeverRanStopForTests;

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
