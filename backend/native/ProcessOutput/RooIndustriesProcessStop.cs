using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimization.ProcessOutput
{
    public enum ProcessStopResult { Running, Stopped, Gone, Error, Different, Unverified }

    public static partial class ProcessStop
    {
        public static ProcessStopResult Open(int processId, long created, long precision, string image, out SafeProcessHandle process, out int error)
        {
            long failed;
            ProcessStopResult result = Read(processId, created, precision, image, out process, out error, out failed);
            if (failed != 0) result = Settle(process, failed, 1000, ref error);
            if (result != ProcessStopResult.Running && process != null)
            {
                process.Dispose();
                process = null;
            }
            return result;
        }

        public static ProcessStopResult Identify(int processId, long created, long precision, string image, out int error)
        {
            SafeProcessHandle process;
            ProcessStopResult result = Open(processId, created, precision, image, out process, out error);
            if (process != null) process.Dispose();
            return result;
        }

        public static ProcessStopResult Stop(int processId, long created, long precision, string image, int timeoutMilliseconds, out int error)
        {
            SafeProcessHandle process;
            ProcessStopResult result = Open(processId, created, precision, image, out process, out error);
            if (result != ProcessStopResult.Running) return result;
            using (process) return Terminate(processId, process, timeoutMilliseconds, out error);
        }

        public static ProcessStopResult[] StopAll(int[] processIds, long[] created, long[] precision, string[] images, int timeoutMilliseconds, out int[] errors)
        {
            int count = processIds.Length;
            ProcessStopResult[] results = new ProcessStopResult[count];
            SafeProcessHandle[] processes = new SafeProcessHandle[count];
            long[] since = new long[count];
            errors = new int[count];
            long limit = Now() + timeoutMilliseconds * 10000L;
            try
            {
                for (int i = 0; i < count; i++)
                {
                    results[i] = Read(processIds[i], created[i], precision[i], images[i], out processes[i], out errors[i], out since[i]);
                    if (results[i] == ProcessStopResult.Running) results[i] = Request(processIds[i], out errors[i], out since[i]);
                }
                for (int i = 0; i < count; i++) if (since[i] != 0) results[i] = Settle(processes[i], since[i], 1000, ref errors[i]);
                for (int i = 0; i < count; i++) if (results[i] == ProcessStopResult.Running) results[i] = Confirm(processIds[i], processes[i], limit, out errors[i]);
            }
            finally
            {
                foreach (SafeProcessHandle process in processes) if (process != null) process.Dispose();
            }
            return results;
        }

        public static ProcessStopResult Terminate(int processId, SafeProcessHandle process, int timeoutMilliseconds, out int error)
        {
            ProcessStopResult result = Request(processId, process, out error);
            return result == ProcessStopResult.Running ? Confirm(processId, process, Now() + timeoutMilliseconds * 10000L, out error) : result;
        }

        public static ProcessStopResult Request(int processId, SafeProcessHandle process, out int error)
        {
            long refused;
            ProcessStopResult result = Request(processId, out error, out refused);
            return refused == 0 ? result : Settle(process, refused, 1000, ref error);
        }

        private static ProcessStopResult Request(int processId, out int error, out long refused)
        {
            KillHook(processId);
            error = 0;
            refused = 0;
            using (SafeProcessHandle terminate = OpenProcess(0x0001, false, processId))
            {
                if (!terminate.IsInvalid && TerminateProcess(terminate, 1)) return ProcessStopResult.Running;
                error = Marshal.GetLastWin32Error();
            }
            refused = Now();
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Confirm(int processId, SafeProcessHandle process, long limit, out int error)
        {
            int left = (int)Math.Max(0, (limit - Now()) / 10000);
            uint wait = WaitForSingleObject(process, (uint)left);
            error = wait == 0 || wait == 0x102 ? 1460 : Marshal.GetLastWin32Error();
            WaitHook(processId, left, ref wait);
            if (wait == 0 && EndedBy(process, limit))
            {
                error = 0;
                return ProcessStopResult.Stopped;
            }
            if (wait == 0x102) error = 1460;
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Settle(SafeProcessHandle process, long since, int windowMilliseconds, ref int error)
        {
            long limit = since + windowMilliseconds * 10000L;
            long left = (limit - Now()) / 10000;
            if (left > 0) WaitForSingleObject(process, (uint)left);
            if (!EndedBy(process, limit)) return ProcessStopResult.Error;
            error = 0;
            return ProcessStopResult.Gone;
        }

        private static bool EndedBy(SafeProcessHandle process, long limit)
        {
            long start, exit, kernel, user;
            return WaitForSingleObject(process, 0) == 0 && GetProcessTimes(process, out start, out exit, out kernel, out user) && exit <= limit;
        }

        private static long Now()
        {
            long now;
            GetSystemTimePreciseAsFileTime(out now);
            return now;
        }

        private static ProcessStopResult Absent(out int error)
        {
            error = Marshal.GetLastWin32Error();
            if (error != 87) return ProcessStopResult.Error;
            error = 0;
            return ProcessStopResult.Gone;
        }

        public static ProcessStopResult Read(int processId, out long created, out string image, out int error)
        {
            SafeProcessHandle process;
            long failed;
            ProcessStopResult result = Read(processId, out process, out created, out image, out error, out failed);
            if (process != null) process.Dispose();
            return result;
        }

        private static ProcessStopResult Read(int processId, out SafeProcessHandle process, out long created, out string image, out int error, out long failed)
        {
            created = 0;
            image = null;
            failed = 0;
            process = OpenProcess(0x1000 | 0x100000, false, processId);
            if (process.IsInvalid)
            {
                ProcessStopResult absent = Absent(out error);
                process.Dispose();
                process = null;
                return absent;
            }
            OpenHook(processId);
            long exit, kernel, user;
            if (!GetProcessTimes(process, out created, out exit, out kernel, out user))
            {
                created = 0;
                return Unread(out error, out failed);
            }
            error = 0;
            if (Exited(process)) return ProcessStopResult.Gone;
            StringBuilder path = new StringBuilder(32768);
            int size = path.Capacity;
            if (!QueryFullProcessImageNameW(process, 0, path, ref size)) return Unread(out error, out failed);
            image = path.ToString();
            return ProcessStopResult.Running;
        }

        private static ProcessStopResult Read(int processId, long created, long precision, string image, out SafeProcessHandle process, out int error, out long failed)
        {
            long start;
            string live;
            ProcessStopResult result = Read(processId, out process, out start, out live, out error, out failed);
            if (start != 0 && created > 0 && start - start % precision != created - created % precision)
            {
                error = 0;
                failed = 0;
                return ProcessStopResult.Gone;
            }
            if (result != ProcessStopResult.Running) return result;
            int same = SameFile(live, image);
            if (same == 0 && created > 0) return ProcessStopResult.Running;
            if (Exited(process)) return ProcessStopResult.Gone;
            if (same == 0) return ProcessStopResult.Unverified;
            if (same < 0) return ProcessStopResult.Different;
            error = same;
            return ProcessStopResult.Error;
        }

        private static ProcessStopResult Unread(out int error, out long failed)
        {
            error = Marshal.GetLastWin32Error();
            failed = Now();
            return ProcessStopResult.Error;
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

        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, int flags, StringBuilder path, ref int size);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(SafeProcessHandle process, uint exitCode);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);
        [DllImport("kernel32.dll")] private static extern void GetSystemTimePreciseAsFileTime(out long time);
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
