#nullable enable
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

internal static class WindowsPermissions
{
    internal static RawSecurityDescriptor InheritedDirectory(byte[] parent)
    {
        using var user = WindowsIdentity.GetCurrent();
        var flags = new RawSecurityDescriptor(parent, 0).ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited) ? 1u : 0u;
        if (!CreatePrivateObjectSecurityEx(parent, IntPtr.Zero, out var descriptor, IntPtr.Zero, true, flags, user.AccessToken,
            [0x120089, 0x120116, 0x1200a0, 0x1f01ff])) throw Error("CreatePrivateObjectSecurityEx");
        try
        {
            var bytes = new byte[GetSecurityDescriptorLength(descriptor)];
            Marshal.Copy(descriptor, bytes, 0, bytes.Length);
            return new RawSecurityDescriptor(bytes, 0);
        }
        finally { DestroyPrivateObjectSecurity(ref descriptor); }
    }

    public static void Restore(SafeHandle handle, uint objectType, byte[] security)
    {
        var descriptor = Marshal.AllocHGlobal(security.Length);
        try
        {
            Marshal.Copy(security, 0, descriptor, security.Length);
            if (!GetSecurityDescriptorOwner(descriptor, out var owner, out _)) throw Error("GetSecurityDescriptorOwner");
            if (!GetSecurityDescriptorGroup(descriptor, out var group, out _)) throw Error("GetSecurityDescriptorGroup");
            if (!GetSecurityDescriptorDacl(descriptor, out var present, out var dacl, out _)) throw Error("GetSecurityDescriptorDacl");
            if (!present) throw new InvalidDataException("An absent DACL requires a separate recovery contract.");
            if (objectType == 1)
            {
                var exact = (byte[])security.Clone();
                exact[3] |= 0x01;
                if (!SetKernelObjectSecurity(handle, 7, exact)) throw Error("SetKernelObjectSecurity");
                return;
            }
            var control = unchecked((ushort)Marshal.ReadInt16(descriptor, 2));
            if (objectType == 4 && (control & 0x400) == 0)
            {
                var information = 7u | ((control & 0x1000) != 0 ? 0x80000000u : 0u);
                var result = RegSetKeySecurity(handle, information, security);
                if (result != 0) throw new Win32Exception(result, "RegSetKeySecurity failed: " + result);
                return;
            }
            var protection = (control & 0x1000) != 0 ? 0x80000000u : 0x20000000u;
            var status = SetSecurityInfo(handle, objectType, 7 | protection, owner, group, dacl, IntPtr.Zero);
            if (status != 0) throw new Win32Exception((int)status, "SetSecurityInfo failed: " + status);
        }
        finally { Marshal.FreeHGlobal(descriptor); }
    }

    private static Win32Exception Error(string api) => new(Marshal.GetLastWin32Error(), api + " failed.");
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool CreatePrivateObjectSecurityEx(byte[] parent, IntPtr creator, out IntPtr descriptor, IntPtr type,
        bool container, uint flags, SafeAccessTokenHandle token, uint[] mapping);
    [DllImport("advapi32.dll")] static extern int GetSecurityDescriptorLength(IntPtr descriptor);
    [DllImport("advapi32.dll")] static extern bool DestroyPrivateObjectSecurity(ref IntPtr descriptor);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetSecurityDescriptorOwner(IntPtr security, out IntPtr owner, out bool defaulted);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetSecurityDescriptorGroup(IntPtr security, out IntPtr group, out bool defaulted);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetSecurityDescriptorDacl(IntPtr security, out bool present, out IntPtr dacl, out bool defaulted);
    [DllImport("advapi32.dll")] static extern uint SetSecurityInfo(SafeHandle handle, uint objectType, uint information, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetKernelObjectSecurity(SafeHandle handle, uint information, byte[] descriptor);
    [DllImport("advapi32.dll")] static extern int RegSetKeySecurity(SafeHandle handle, uint information, byte[] descriptor);
}
