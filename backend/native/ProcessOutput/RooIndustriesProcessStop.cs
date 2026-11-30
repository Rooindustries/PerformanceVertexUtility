using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimization.ProcessOutput
{
    public enum ProcessStopResult { Running, Stopped, Gone, Error }

    public static partial class ProcessStop
    {
        public static ProcessStopResult Open(int processId, long created, long precision, string image, out SafeProcessHandle process, out int error)
        {
            process = OpenProcess(0x1000 | 0x100000, false, processId);
            ProcessStopResult result = process.IsInvalid ? Absent(out error) : Identify(processId, process, created, precision, image, out error);
            if (result != ProcessStopResult.Running)
            {
                process.Dispose();
                process = null;
            }
            return result;
        }

        public static ProcessStopResult Stop(int processId, long created, long precision, string image, int timeoutMilliseconds, out int error)
        {
            SafeProcessHandle process;
            ProcessStopResult result = Open(processId, created, precision, image, out process, out error);
            if (result != ProcessStopResult.Running) return result;
            using (process) return End(processId, process, timeoutMilliseconds, out error);
        }

        public static ProcessStopResult End(int processId, SafeProcessHandle process, int timeoutMilliseconds, out int error)
        {
            KillHook(processId);
            using (SafeProcessHandle terminate = OpenProcess(0x0001, false, processId))
            {
                if (terminate.IsInvalid || !TerminateProcess(terminate, 1)) return Failed(process, out error);
            }
            error = 0;
            uint wait = WaitForSingleObject(process, (uint)timeoutMilliseconds);
            WaitHook(processId, ref wait);
            if (wait == 0) return ProcessStopResult.Stopped;
            error = wait == 0x102 ? 1460 : Marshal.GetLastWin32Error();
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Absent(out int error)
        {
            error = Marshal.GetLastWin32Error();
            if (error != 87) return ProcessStopResult.Error;
            error = 0;
            return ProcessStopResult.Gone;
        }

        private static ProcessStopResult Identify(int processId, SafeProcessHandle process, long created, long precision, string image, out int error)
        {
            OpenHook(processId);
            long start, exit, kernel, user;
            if (!GetProcessTimes(process, out start, out exit, out kernel, out user)) return Failed(process, out error);
            error = 0;
            if (created >= 0 && start - start % precision != created - created % precision || Exited(process)) return ProcessStopResult.Gone;
            StringBuilder path = new StringBuilder(32768);
            int size = path.Capacity;
            if (!QueryFullProcessImageNameW(process, 0, path, ref size)) return Failed(process, out error);
            if (SameFile(path.ToString(), image)) return ProcessStopResult.Running;
            if (Exited(process)) return ProcessStopResult.Gone;
            error = 13;
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Failed(SafeProcessHandle process, out int error)
        {
            error = Marshal.GetLastWin32Error();
            if (!Exited(process)) return ProcessStopResult.Error;
            error = 0;
            return ProcessStopResult.Gone;
        }

        private static bool SameFile(string live, string expected)
        {
            if (string.Equals(live, expected, StringComparison.OrdinalIgnoreCase)) return true;
            FileIdentity first, second;
            return Identity(live, out first) && Identity(expected, out second) && first.Volume == second.Volume && first.High == second.High && first.Low == second.Low;
        }

        private static bool Identity(string path, out FileIdentity identity)
        {
            identity = new FileIdentity();
            using (SafeFileHandle file = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                return !file.IsInvalid && GetFileInformationByHandle(file, out identity);
            }
        }

        private static bool Exited(SafeProcessHandle process)
        {
            return WaitForSingleObject(process, 0) == 0;
        }

        static partial void OpenHook(int processId);
        static partial void KillHook(int processId);
        static partial void WaitHook(int processId, ref uint wait);

        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, int flags, StringBuilder path, ref int size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(SafeProcessHandle process, uint exitCode);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileIdentity identity);

        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        private struct FileIdentity
        {
            public uint Attributes;
            public long Created, Accessed, Written;
            public uint Volume, SizeHigh, SizeLow, Links, High, Low;
        }
    }
}
