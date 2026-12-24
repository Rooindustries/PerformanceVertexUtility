using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading;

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
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, char[] buffer, ref int size);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern IntPtr CreateJobObjectW(IntPtr attributes, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits value, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugActiveProcess(int processId);
    [DllImport("kernel32.dll")] private static extern bool DebugActiveProcessStop(int processId);
    [DllImport("kernel32.dll")] private static extern bool DebugSetProcessKillOnExit(bool kill);
    [DllImport("kernel32.dll")] private static extern bool WaitForDebugEvent(byte[] debugEvent, uint milliseconds);
    [DllImport("kernel32.dll")] private static extern bool ContinueDebugEvent(int processId, int threadId, uint status);
    private static int heldThread;
    public static string Events = "";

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

    public static string ImageName(int processId)
    {
        IntPtr handle = OpenProcess(0x1000, false, processId);
        if (handle == IntPtr.Zero) return "unreadable (open error " + Marshal.GetLastWin32Error() + ")";
        try
        {
            char[] buffer = new char[32768];
            int size = buffer.Length;
            if (!QueryFullProcessImageNameW(handle, 0, buffer, ref size)) return "unreadable (error " + Marshal.GetLastWin32Error() + ")";
            return new string(buffer, 0, size);
        }
        finally { CloseHandle(handle); }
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

    public static void Attach(int processId)
    {
        if (!DebugActiveProcess(processId)) throw new Win32Exception(Marshal.GetLastWin32Error());
        DebugSetProcessKillOnExit(false);
        if (NextEvent(processId, 15000, 1) == 0) throw new TimeoutException("The attach breakpoint did not arrive");
        ContinueDebugEvent(processId, heldThread, 0x10002);
    }

    public static bool HoldExit(int processId, int milliseconds) { Events = ""; return NextEvent(processId, milliseconds, 5) != 0; }

    public static void ReleaseExit(int processId) { ContinueDebugEvent(processId, heldThread, 0x10002); }

    public static void Detach(int processId) { DebugActiveProcessStop(processId); }

    public static void KeepClosing(int processId, int milliseconds)
    {
        string failure = "";
        using (ManualResetEvent closing = new ManualResetEvent(false))
        {
            Thread holder = new Thread(delegate()
            {
                try
                {
                    Attach(processId);
                    using (Process target = Process.GetProcessById(processId)) target.Kill();
                    if (!HoldExit(processId, 15000)) throw new TimeoutException("The process did not start closing");
                }
                catch (Exception error) { failure = error.Message; }
                int thread = heldThread;
                closing.Set();
                if (failure.Length == 0) Thread.Sleep(milliseconds);
                ContinueDebugEvent(processId, thread, 0x10002);
                Detach(processId);
            });
            holder.IsBackground = true;
            holder.Start();
            closing.WaitOne();
        }
        if (failure.Length != 0) throw new InvalidOperationException(failure);
    }

    private static int NextEvent(int processId, int milliseconds, int stopAt)
    {
        byte[] debugEvent = new byte[256];
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(milliseconds);
        while (DateTime.UtcNow < deadline)
        {
            if (!WaitForDebugEvent(debugEvent, 100)) continue;
            int code = BitConverter.ToInt32(debugEvent, 0);
            Events += (Events.Length == 0 ? "" : ",") + code;
            heldThread = BitConverter.ToInt32(debugEvent, 8);
            if (code == 3 || code == 6)
            {
                IntPtr file = IntPtr.Size == 8 ? new IntPtr(BitConverter.ToInt64(debugEvent, 16)) : new IntPtr(BitConverter.ToInt32(debugEvent, 12));
                if (file != IntPtr.Zero) CloseHandle(file);
            }
            if (code == stopAt) return code;
            ContinueDebugEvent(BitConverter.ToInt32(debugEvent, 4), heldThread, 0x10002);
        }
        return 0;
    }
}
