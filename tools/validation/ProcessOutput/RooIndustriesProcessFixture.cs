using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;

public static class RooIndustriesProcessFixture
{
    [StructLayout(LayoutKind.Sequential, Pack = 4)] private struct Privilege { public int Count; public long Luid; public int Attributes; }
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool LookupPrivilegeValueW(IntPtr system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref Privilege state, int length, ref Privilege previous, out int returned);
    [DllImport("advapi32.dll")] private static extern uint SetSecurityInfo(IntPtr handle, int type, uint information, IntPtr owner, IntPtr group, byte[] dacl, IntPtr sacl);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern IntPtr CreateJobObjectW(IntPtr attributes, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits value, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);

    public static void Allow(IntPtr process, int rights)
    {
        RawAcl acl = new RawAcl(2, 1);
        if (rights != 0) acl.InsertAce(0, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, rights, new SecurityIdentifier(WellKnownSidType.WorldSid, null), false, null));
        byte[] dacl = new byte[acl.BinaryLength];
        acl.GetBinaryForm(dacl, 0);
        uint error = SetSecurityInfo(process, 6, 4, IntPtr.Zero, IntPtr.Zero, dacl, IntPtr.Zero);
        if (error != 0) throw new Win32Exception((int)error);
    }

    public static bool Gone(int processId)
    {
        IntPtr handle = OpenProcess(0x100000, false, processId);
        if (handle == IntPtr.Zero) return true;
        CloseHandle(handle);
        return false;
    }

    public static IntPtr Job()
    {
        IntPtr job = CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
        if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        ExtendedLimits limits = new ExtendedLimits();
        limits.LimitFlags = 0x2000;
        if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits)))) throw new Win32Exception(Marshal.GetLastWin32Error());
        return job;
    }

    public static void Assign(IntPtr job, IntPtr process)
    {
        if (!AssignProcessToJobObject(job, process)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    private static int Adjust(int attributes)
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out token)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            Privilege state = new Privilege { Count = 1, Attributes = attributes }, previous = new Privilege();
            if (!LookupPrivilegeValueW(IntPtr.Zero, "SeDebugPrivilege", out state.Luid)) throw new Win32Exception(Marshal.GetLastWin32Error());
            int returned;
            if (!AdjustTokenPrivileges(token, false, ref state, Marshal.SizeOf(typeof(Privilege)), ref previous, out returned) || Marshal.GetLastWin32Error() != 0) throw new Win32Exception(Marshal.GetLastWin32Error());
            return previous.Count == 0 ? attributes : previous.Attributes;
        }
        finally { CloseHandle(token); }
    }

    public static int SetDebug(bool enabled) { return Adjust(enabled ? 2 : 0); }
    public static void RestoreDebug(int attributes) { Adjust(attributes & 2); }

    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugActiveProcess(int processId);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugActiveProcessStop(int processId);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugSetProcessKillOnExit(bool kill);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool WaitForDebugEvent(IntPtr debugEvent, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool ContinueDebugEvent(int processId, int threadId, uint status);

    public sealed class ExitHold : IDisposable
    {
        private readonly System.Threading.ManualResetEvent attached = new System.Threading.ManualResetEvent(false);
        private readonly System.Threading.ManualResetEvent exiting = new System.Threading.ManualResetEvent(false);
        private readonly System.Threading.ManualResetEvent release = new System.Threading.ManualResetEvent(false);
        private readonly System.Threading.Thread thread;
        private readonly System.Threading.Timer timer;
        private int failure;

        public ExitHold(int processId)
        {
            timer = new System.Threading.Timer(state => release.Set(), null, System.Threading.Timeout.Infinite, System.Threading.Timeout.Infinite);
            thread = new System.Threading.Thread(() => Run(processId)) { IsBackground = true };
            thread.Start();
            attached.WaitOne();
            if (failure != 0) throw new Win32Exception(failure);
        }

        public bool Exiting(int milliseconds) { return exiting.WaitOne(milliseconds); }

        public void ReleaseAfter(int milliseconds)
        {
            timer.Change(milliseconds, System.Threading.Timeout.Infinite);
        }

        public void Dispose()
        {
            release.Set();
            thread.Join();
            timer.Dispose();
        }

        private void Run(int processId)
        {
            if (!DebugActiveProcess(processId) || !DebugSetProcessKillOnExit(false))
            {
                failure = Marshal.GetLastWin32Error();
                attached.Set();
                return;
            }
            attached.Set();
            IntPtr debugEvent = Marshal.AllocHGlobal(512);
            int union = IntPtr.Size == 8 ? 16 : 12;
            try
            {
                while (WaitForDebugEvent(debugEvent, 0xFFFFFFFF))
                {
                    int code = Marshal.ReadInt32(debugEvent, 0), process = Marshal.ReadInt32(debugEvent, 4), threadId = Marshal.ReadInt32(debugEvent, 8);
                    if (code == 3 || code == 6) CloseHandle(Marshal.ReadIntPtr(debugEvent, union));
                    uint answer = code == 1 && Marshal.ReadInt32(debugEvent, union) != unchecked((int)0x80000003) ? 0x80010001 : 0x10002;
                    if (code == 5)
                    {
                        exiting.Set();
                        release.WaitOne();
                        ContinueDebugEvent(process, threadId, 0x10002);
                        break;
                    }
                    ContinueDebugEvent(process, threadId, answer);
                }
            }
            finally
            {
                DebugActiveProcessStop(processId);
                Marshal.FreeHGlobal(debugEvent);
                exiting.Set();
            }
        }
    }
}
