$ErrorActionPreference = 'Stop'
$inputReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Console]::InputEncoding, $true)
try { $job = [IntPtr]::new([long]$inputReader.ReadLine()) }
finally { $inputReader.Dispose() }
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class SuiteConsoles
{
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int kind, byte[] data, int size, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(int id);
    [DllImport("kernel32.dll", SetLastError = true)] static extern int GetConsoleProcessList(int[] ids, int count);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GenerateConsoleCtrlEvent(int kind, int group);

    static HashSet<int> Members(IntPtr job)
    {
        for (int capacity = 32; ; capacity = checked(capacity * 2))
        {
            var data = new byte[checked(8 + capacity * IntPtr.Size)];
            if (!QueryInformationJobObject(job, 3, data, data.Length, IntPtr.Zero))
            {
                int error = Marshal.GetLastWin32Error();
                if (error == 234) continue;
                throw new Win32Exception(error);
            }
            var members = new HashSet<int>();
            int count = BitConverter.ToInt32(data, 4);
            for (int i = 0; i < count; i++) members.Add(BitConverter.ToInt32(data, 8 + i * IntPtr.Size));
            return members;
        }
    }

    public static void Interrupt(IntPtr job)
    {
        int self = Process.GetCurrentProcess().Id;
        var sent = new HashSet<int>();
        var failures = new List<string>();
        if (!FreeConsole()) throw new Win32Exception();
        foreach (int id in Members(job))
        {
            if (sent.Contains(id)) continue;
            if (!AttachConsole(id))
            {
                int error = Marshal.GetLastWin32Error();
                if (error != 6 && error != 87) failures.Add(id + ": " + new Win32Exception(error).Message);
                continue;
            }
            try
            {
                if (!SetConsoleCtrlHandler(IntPtr.Zero, true)) throw new Win32Exception();
                int[] ids = new int[16];
                int count;
                while ((count = GetConsoleProcessList(ids, ids.Length)) > ids.Length) ids = new int[count];
                if (count == 0) throw new Win32Exception();
                var attached = new HashSet<int>(new ArraySegment<int>(ids, 0, count));
                attached.Remove(self);
                if (attached.Count == 0 || attached.Overlaps(sent)) continue;
                if (!attached.IsSubsetOf(Members(job)))
                {
                    failures.Add(id + ": the console includes a process outside the suite job");
                    continue;
                }
                if (!GenerateConsoleCtrlEvent(0, 0)) throw new Win32Exception();
                sent.UnionWith(attached);
            }
            catch (Win32Exception error) { failures.Add(id + ": " + error.Message); }
            finally { if (!FreeConsole()) throw new Win32Exception(); }
        }
        if (failures.Count != 0) throw new InvalidOperationException(String.Join("; ", failures));
    }
}
'@
[SuiteConsoles]::Interrupt($job)
