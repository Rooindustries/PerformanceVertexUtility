using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RooIndustriesFixtureFileUsers
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("ntdll.dll")] private static extern int NtQueryInformationFile(SafeFileHandle file, long[] status, IntPtr buffer, int length, int kind);
    [DllImport("ntdll.dll")] private static extern int RtlNtStatusToDosError(int status);
    public static long[] Of(string path)
    {
        using (SafeFileHandle file = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero))
        {
            if (file.IsInvalid) throw new Win32Exception();
            for (int size = 4096; ; size *= 2)
            {
                IntPtr buffer = Marshal.AllocHGlobal(size);
                try
                {
                    int status = NtQueryInformationFile(file, new long[2], buffer, size, 47);
                    if (status == unchecked((int)0xC0000004) && size < 1 << 20) continue;
                    if (status != 0) throw new Win32Exception(RtlNtStatusToDosError(status));
                    long[] ids = new long[Marshal.ReadInt32(buffer)];
                    for (int i = 0; i < ids.Length; i++) ids[i] = Marshal.ReadIntPtr(buffer, IntPtr.Size * (i + 1)).ToInt64();
                    return ids;
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
        }
    }
}
