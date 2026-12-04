using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RooIndustriesCloudFolder {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Registration { public uint Size; public string Name; public string Version; public IntPtr RootId; public uint RootIdLength; public IntPtr FileId; public uint FileIdLength; public Guid Provider; }
    [StructLayout(LayoutKind.Sequential)] struct Policies { public uint Size; public ushort Hydration, HydrationModifier, Population, PopulationModifier; public uint InSync, HardLink, Management; }
    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)] static extern int CfRegisterSyncRoot(string path, ref Registration registration, ref Policies policies, uint flags);
    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)] static extern int CfUnregisterSyncRoot(string path);
    [DllImport("cldapi.dll")] static extern int CfConvertToPlaceholder(SafeFileHandle handle, IntPtr id, uint idLength, uint flags, IntPtr usn, IntPtr overlapped);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    public static void Register(string root) {
        IntPtr id = Marshal.StringToHGlobalUni("validation");
        try {
            Registration registration = new Registration { Name = "RooIndustriesValidation", Version = "1", RootId = id, RootIdLength = 20, Provider = Guid.NewGuid() };
            registration.Size = (uint)Marshal.SizeOf(typeof(Registration));
            Policies policies = new Policies { Size = (uint)Marshal.SizeOf(typeof(Policies)), Hydration = 3, Population = 3 };
            Marshal.ThrowExceptionForHR(CfRegisterSyncRoot(root, ref registration, ref policies, 0));
        } finally { Marshal.FreeHGlobal(id); }
    }
    public static void Unregister(string root) { Marshal.ThrowExceptionForHR(CfUnregisterSyncRoot(root)); }
    public static void Convert(string path) {
        using (SafeFileHandle handle = CreateFileW(path, 0xC0000000, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
            Marshal.ThrowExceptionForHR(CfConvertToPlaceholder(handle, IntPtr.Zero, 0, 1, IntPtr.Zero, IntPtr.Zero));
        }
    }
}
