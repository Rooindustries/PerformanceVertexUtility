using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

static class Interrupter
{
    private const string Marker = "roo-industries-interrupt-begin";
    private static readonly int[] FileChanges = [10, 13, 64, 65];

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation { public IntPtr Process, Thread; public int ProcessId, ThreadId; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern void OutputDebugStringW(string text);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcessW(string? application, StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes, bool inherit, int flags, IntPtr environment, string? directory, byte[] startup, out ProcessInformation information);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool WaitForDebugEvent(IntPtr debugEvent, int milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool ContinueDebugEvent(int processId, int threadId, int status);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(IntPtr process, int code);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, nint size, out nint read);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool WriteProcessMemory(IntPtr process, IntPtr address, byte[] buffer, nint size, out nint written);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool VirtualProtectEx(IntPtr process, IntPtr address, nint size, int protect, out int old);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool FlushInstructionCache(IntPtr process, IntPtr address, nint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetThreadContext(IntPtr thread, IntPtr context);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetThreadContext(IntPtr thread, IntPtr context);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

    public static void Begin() => OutputDebugStringW(Marker);

    public static int Run(int kill, string[] command)
    {
        var ntdll = NativeLibrary.Load("ntdll.dll");
        IntPtr[] targets = [NativeLibrary.GetExport(ntdll, "NtSetInformationFile"), NativeLibrary.GetExport(ntdll, "NtAlpcSendWaitReceivePort")];
        var stub = new byte[3];
        foreach (var target in targets)
        {
            Marshal.Copy(target, stub, 0, stub.Length);
            if (!stub.AsSpan().SequenceEqual(new byte[] { 0x4C, 0x8B, 0xD1 })) throw new InvalidOperationException("The system call stubs are not in the expected x64 form.");
        }
        var startup = new byte[104];
        BitConverter.TryWriteBytes(startup, startup.Length);
        if (!CreateProcessW(Environment.ProcessPath, new StringBuilder("\"" + Environment.ProcessPath + "\" " + string.Join(' ', command)), IntPtr.Zero, IntPtr.Zero, false, 0x08000002, IntPtr.Zero, null, startup, out var child)) throw new Win32Exception();
        var threads = new Dictionary<int, IntPtr> { [child.ThreadId] = child.Thread };
        var debugEvent = Marshal.AllocHGlobal(176);
        var buffer = Marshal.AllocHGlobal(1232 + 16);
        var context = (IntPtr)(((long)buffer + 15) & ~15L);
        var (armed, marked, killed, hits) = (false, false, false, 0);
        int? exit = null;
        var deadline = Environment.TickCount64 + 120000;
        try
        {
            while (exit is null)
            {
                var remaining = deadline - Environment.TickCount64;
                if (remaining <= 0 || !WaitForDebugEvent(debugEvent, (int)remaining)) { TerminateProcess(child.Process, 1); throw new TimeoutException("The run did not finish within 120 seconds."); }
                int code = Marshal.ReadInt32(debugEvent), thread = Marshal.ReadInt32(debugEvent, 8), status = 0x00010002;
                switch (code)
                {
                    case 1:
                        var at = Marshal.ReadIntPtr(debugEvent, 32);
                        if (Marshal.ReadInt32(debugEvent, 16) != unchecked((int)0x80000003)) status = unchecked((int)0x80010001);
                        else if (!armed) { foreach (var target in targets) Arm(child.Process, target); armed = true; }
                        else if (targets.Contains(at))
                        {
                            Marshal.WriteInt32(context, 0x30, 0x100003);
                            if (!GetThreadContext(threads[thread], context)) throw new Win32Exception();
                            if (thread == child.ThreadId && marked && (at == targets[1] || FileChanges.Contains(Read(child.Process, Marshal.ReadIntPtr(context, 0x98) + 0x28))) && ++hits == kill)
                            {
                                if (!TerminateProcess(child.Process, 1)) throw new Win32Exception();
                                killed = true;
                            }
                            else
                            {
                                Marshal.WriteInt64(context, 0xC8, Marshal.ReadInt64(context, 0x80));
                                Marshal.WriteInt64(context, 0xF8, (long)at + 3);
                                if (!SetThreadContext(threads[thread], context)) throw new Win32Exception();
                            }
                        }
                        else status = unchecked((int)0x80010001);
                        break;
                    case 2: threads[thread] = Marshal.ReadIntPtr(debugEvent, 16); break;
                    case 3: CloseHandle(Marshal.ReadIntPtr(debugEvent, 16)); break;
                    case 4: threads.Remove(thread); break;
                    case 5: exit = Marshal.ReadInt32(debugEvent, 16); break;
                    case 6: CloseHandle(Marshal.ReadIntPtr(debugEvent, 16)); break;
                    case 8: marked |= Text(child.Process, debugEvent) == Marker; break;
                }
                if (!ContinueDebugEvent(Marshal.ReadInt32(debugEvent, 4), thread, status)) throw new Win32Exception();
            }
        }
        finally { Marshal.FreeHGlobal(buffer); Marshal.FreeHGlobal(debugEvent); CloseHandle(child.Process); CloseHandle(child.Thread); }
        Console.WriteLine("hits=" + hits + " killed=" + killed + " exit=" + exit);
        return 0;
    }

    private static void Arm(IntPtr process, IntPtr address)
    {
        if (!VirtualProtectEx(process, address, 1, 0x40, out var old) || !WriteProcessMemory(process, address, [0xCC], 1, out _) || !VirtualProtectEx(process, address, 1, old, out _) || !FlushInstructionCache(process, address, 1)) throw new Win32Exception();
    }

    private static int Read(IntPtr process, IntPtr address)
    {
        var value = new byte[4];
        if (!ReadProcessMemory(process, address, value, value.Length, out _)) throw new Win32Exception();
        return BitConverter.ToInt32(value);
    }

    private static string Text(IntPtr process, IntPtr debugEvent)
    {
        var unicode = Marshal.ReadInt16(debugEvent, 24) != 0;
        var bytes = new byte[(ushort)Marshal.ReadInt16(debugEvent, 26) * (unicode ? 2 : 1)];
        if (!ReadProcessMemory(process, Marshal.ReadIntPtr(debugEvent, 16), bytes, bytes.Length, out _)) return "";
        return (unicode ? Encoding.Unicode.GetString(bytes) : Encoding.ASCII.GetString(bytes)).TrimEnd('\0');
    }
}
