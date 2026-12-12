using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace RooIndustriesVerification
{
    public sealed class OwnedRegistryKey : IDisposable
    {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegCreateKeyEx(SafeRegistryHandle key, string name, int reserved, string className,
            int options, int access, IntPtr security, out SafeRegistryHandle handle, out int disposition);

        [DllImport("ntdll.dll")]
        static extern int NtDeleteKey(SafeRegistryHandle key);

        readonly Stack<Tuple<RegistryKey, bool>> opened = new Stack<Tuple<RegistryKey, bool>>();

        RegistryKey Open(RegistryKey parent, string name)
        {
            var key = parent.OpenSubKey(name, true);
            int disposition = 0;
            if (key == null)
            {
                SafeRegistryHandle handle;
                int result = RegCreateKeyEx(parent.Handle, name, 0, null, 0, 0x3001d, IntPtr.Zero,
                    out handle, out disposition);
                if (result != 0) throw new Win32Exception(result);
                key = RegistryKey.FromHandle(handle);
            }
            opened.Push(Tuple.Create(key, disposition == 1));
            return key;
        }

        public void Prepare(bool includeSuspension)
        {
            using (var software = Registry.LocalMachine.OpenSubKey("SOFTWARE", true))
            {
                var company = Open(software, "RooIndustries");
                var product = Open(company, "OptimizationSuite");
                Open(product, "GovernorRoots");
                if (includeSuspension) Open(product, "SuspendedForMove");
            }
        }

        public void Dispose()
        {
            try
            {
                while (opened.Count != 0)
                {
                    var entry = opened.Pop();
                    using (var key = entry.Item1)
                    {
                        if (!entry.Item2) continue;
                        if (key.ValueCount != 0 || key.SubKeyCount != 0)
                            throw new InvalidOperationException("Validator registry changes remain. Keys were kept.");
                        int result = NtDeleteKey(key.Handle);
                        if (result != 0) throw new InvalidOperationException("Validator key removal failed: " + result);
                    }
                }
            }
            finally
            {
                while (opened.Count != 0) opened.Pop().Item1.Dispose();
            }
        }
    }
}
