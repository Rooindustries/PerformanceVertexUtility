using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimization.ProcessOutput
{
    public enum ProcessStopResult { Running, Stopped, Gone, Error, Different, Unverified }

    public static partial class ProcessStop
    {
        public static ProcessStopResult Open(int processId, long created, long precision, string image, out SafeProcessHandle process, out int error)
        {
            Task<bool> exited;
            ProcessStopResult result = Open(processId, created, precision, image, out process, out error, out exited);
            if (exited == null) return result;
            result = Settle(exited, -1, ref error);
            process.Dispose();
            process = null;
            return result;
        }

        public static ProcessStopResult Open(int processId, long created, long precision, string image, out SafeProcessHandle process, out int error, out Task<bool> exited)
        {
            exited = null;
            process = OpenProcess(0x1000 | 0x100000, false, processId);
            ProcessStopResult result = process.IsInvalid ? Absent(out error) : Identify(processId, process, created, precision, image, out error, out exited);
            if (result != ProcessStopResult.Running && exited == null)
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
            using (process) return Terminate(processId, process, timeoutMilliseconds, out error);
        }

        public static ProcessStopResult Terminate(int processId, SafeProcessHandle process, int timeoutMilliseconds, out int error)
        {
            ProcessStopResult result = Request(processId, process, out error);
            return result == ProcessStopResult.Running ? Confirm(processId, process, timeoutMilliseconds, out error) : result;
        }

        public static ProcessStopResult Request(int processId, SafeProcessHandle process, out int error)
        {
            Task<bool> exited;
            ProcessStopResult result = Request(processId, process, out error, out exited);
            return exited == null ? result : Settle(exited, -1, ref error);
        }

        public static ProcessStopResult Request(int processId, SafeProcessHandle process, out int error, out Task<bool> exited)
        {
            exited = null;
            KillHook(processId);
            using (SafeProcessHandle terminate = OpenProcess(0x0001, false, processId))
            {
                if (terminate.IsInvalid || !TerminateProcess(terminate, 1)) return Failed(processId, process, out error, out exited);
            }
            error = 0;
            return ProcessStopResult.Running;
        }

        public static ProcessStopResult Settle(Task<bool> exited, int timeoutMilliseconds, ref int error)
        {
            if (!exited.Wait(timeoutMilliseconds) || !exited.Result) return ProcessStopResult.Error;
            error = 0;
            return ProcessStopResult.Gone;
        }

        public static ProcessStopResult Confirm(int processId, SafeProcessHandle process, int timeoutMilliseconds, out int error)
        {
            error = 0;
            uint wait = WaitForSingleObject(process, (uint)timeoutMilliseconds);
            WaitHook(processId, timeoutMilliseconds, ref wait);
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

        private static ProcessStopResult Identify(int processId, SafeProcessHandle process, long created, long precision, string image, out int error, out Task<bool> exited)
        {
            exited = null;
            OpenHook(processId);
            long start, exit, kernel, user;
            if (!GetProcessTimes(process, out start, out exit, out kernel, out user)) return Failed(processId, process, out error, out exited);
            error = 0;
            if (created > 0 && start - start % precision != created - created % precision || Exited(process)) return ProcessStopResult.Gone;
            StringBuilder path = new StringBuilder(32768);
            int size = path.Capacity;
            if (!QueryFullProcessImageNameW(process, 0, path, ref size)) return Failed(processId, process, out error, out exited);
            int same = SameFile(path.ToString(), image);
            if (same == 0 && created > 0) return ProcessStopResult.Running;
            if (Exited(process)) return ProcessStopResult.Gone;
            if (same == 0) return ProcessStopResult.Unverified;
            if (same < 0) return ProcessStopResult.Different;
            error = same;
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Failed(int processId, SafeProcessHandle process, out int error, out Task<bool> exited)
        {
            error = Marshal.GetLastWin32Error();
            long refused = Stopwatch.GetTimestamp();
            RefusalHook(processId);
            exited = Task.Factory.StartNew(() =>
            {
                long left = 1000 - Since(refused);
                WaitingHook();
                return left >= 0 && WaitForSingleObject(process, (uint)left) == 0 && Since(refused) <= 1000;
            }, TaskCreationOptions.LongRunning);
            return ProcessStopResult.Error;
        }

        private static long Since(long timestamp)
        {
            return (Stopwatch.GetTimestamp() - timestamp) * 1000 / Stopwatch.Frequency;
        }

        private static int SameFile(string live, string expected)
        {
            if (string.Equals(live, expected, StringComparison.OrdinalIgnoreCase)) return 0;
            FileIdentity first, second = new FileIdentity();
            int error = Identity(live, out first);
            if (error == 0) error = Identity(expected, out second);
            if (error != 0) return error;
            return first.Volume == second.Volume && first.Low == second.Low && first.High == second.High ? 0 : -1;
        }

        private static int Identity(string path, out FileIdentity identity)
        {
            identity = new FileIdentity();
            using (SafeFileHandle file = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                if (file.IsInvalid) return Marshal.GetLastWin32Error();
                FileIdInfo id;
                int failure = GetFileInformationByHandleEx(file, 18, out id, (uint)Marshal.SizeOf(typeof(FileIdInfo))) ? 0 : Marshal.GetLastWin32Error();
                IdentityHook(ref failure);
                if (failure != 0) return failure;
                if (id.Low == 0 && id.High == 0) return 50;
                StringBuilder name = new StringBuilder(32768);
                uint length = GetFinalPathNameByHandleW(file, name, (uint)name.Capacity, 1);
                if (length == 0) return Marshal.GetLastWin32Error();
                if (length >= name.Capacity) return 122;
                string volume = name.ToString();
                int end = volume.IndexOf('\\', 4);
                identity.Volume = end < 0 ? volume : volume.Substring(0, end);
                identity.Low = id.Low;
                identity.High = id.High;
                return 0;
            }
        }

        private static bool Exited(SafeProcessHandle process)
        {
            return WaitForSingleObject(process, 0) == 0;
        }

        static partial void OpenHook(int processId);
        static partial void KillHook(int processId);
        static partial void WaitHook(int processId, int timeoutMilliseconds, ref uint wait);
        static partial void IdentityHook(ref int error);
        static partial void RefusalHook(int processId);
        static partial void WaitingHook();

        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, int flags, StringBuilder path, ref int size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(SafeProcessHandle process, uint exitCode);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int kind, out FileIdInfo information, uint size);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, uint size, uint flags);

        [StructLayout(LayoutKind.Sequential)]
        private struct FileIdInfo
        {
            public ulong VolumeSerialNumber;
            public ulong Low, High;
        }

        private struct FileIdentity
        {
            public string Volume;
            public ulong Low, High;
        }
    }
}
