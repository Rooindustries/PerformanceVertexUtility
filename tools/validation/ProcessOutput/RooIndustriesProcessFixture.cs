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
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(IntPtr process, int flags, System.Text.StringBuilder path, ref int size);
    [DllImport("kernel32.dll")] private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    public static int Unreadable(out long created)
    {
        foreach (System.Diagnostics.Process listed in System.Diagnostics.Process.GetProcesses())
        {
            int id = listed.Id;
            listed.Dispose();
            IntPtr handle = OpenProcess(0x101000, false, id);
            if (handle == IntPtr.Zero) continue;
            try
            {
                long exit, kernel, user;
                System.Text.StringBuilder path = new System.Text.StringBuilder(32768);
                int size = path.Capacity;
                if (GetProcessTimes(handle, out created, out exit, out kernel, out user) && WaitForSingleObject(handle, 0) == 0x102 && !QueryFullProcessImageNameW(handle, 0, path, ref size)) return id;
            }
            finally { CloseHandle(handle); }
        }
        created = 0;
        return 0;
    }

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
}
