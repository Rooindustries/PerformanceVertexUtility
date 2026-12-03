using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class StandInSpawner {
    [StructLayout(LayoutKind.Sequential)]
    struct Security { public int Length; public IntPtr Descriptor; public int Inherit; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Startup {
        public int Size;
        public string Reserved, Desktop, Title;
        public int X, Y, XSize, YSize, XCount, YCount, Fill, Flags;
        public short Show, Reserved2;
        public IntPtr Reserved3, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Started { public IntPtr Process, Thread; public int ProcessId, ThreadId; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string file, StringBuilder command, ref Security process, IntPtr thread,
        bool inherit, uint flags, IntPtr environment, string folder, ref Startup startup, out Started started);
    const string Describer = "ConvertStringSecurityDescriptorToSecurityDescriptorW";
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, EntryPoint = Describer)]
    static extern bool Describe(string text, int revision, out IntPtr descriptor, IntPtr size);
    [DllImport("kernel32.dll")]
    static extern bool WaitForDebugEvent(IntPtr debugEvent, uint milliseconds);
    [DllImport("kernel32.dll")]
    static extern bool ContinueDebugEvent(int processId, int threadId, uint status);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    static int Hold(int linger) {
        IntPtr debugEvent = Marshal.AllocHGlobal(512);
        int union = IntPtr.Size == 8 ? 16 : 12;
        DateTime until = DateTime.UtcNow.AddMilliseconds(linger);
        while (DateTime.UtcNow < until) {
            if (!WaitForDebugEvent(debugEvent, 200)) continue;
            int code = Marshal.ReadInt32(debugEvent, 0);
            int process = Marshal.ReadInt32(debugEvent, 4);
            int thread = Marshal.ReadInt32(debugEvent, 8);
            if (code == 3 || code == 6) CloseHandle(Marshal.ReadIntPtr(debugEvent, union));
            if (code == 5) Thread.Sleep(Math.Max(0, (int)(until - DateTime.UtcNow).TotalMilliseconds));
            bool breakpoint = Marshal.ReadInt32(debugEvent, union) == unchecked((int)0x80000003);
            uint answer = code == 1 && !breakpoint ? 0x80010001 : 0x10002;
            ContinueDebugEvent(process, thread, answer);
        }
        return 0;
    }
    public static int Main(string[] args) {
        if (args[0] == "wait") { Thread.Sleep(600000); return 0; }
        if (args[0] == "exit") { Thread.Sleep(int.Parse(args[1])); return 0; }
        Security security = new Security();
        security.Length = Marshal.SizeOf(typeof(Security));
        bool hold = args[0] == "hold";
        int skip = hold ? 2 : 4;
        bool denied = !hold && args[1] == "1";
        if (denied && !Describe("D:", 1, out security.Descriptor, IntPtr.Zero)) return 2;
        Startup startup = new Startup();
        startup.Size = Marshal.SizeOf(typeof(Startup));
        string self = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
        string rest = string.Join(" ", args, skip, args.Length - skip);
        StringBuilder command = new StringBuilder("\"" + self + "\" " + rest);
        uint flags = 0x00000008u | (hold ? 0x2u : 0u) | (!hold && args[2] == "1" ? 0x01000000u : 0u);
        Started started;
        bool made = CreateProcessW(self, command, ref security, IntPtr.Zero, false, flags, IntPtr.Zero, null,
            ref startup, out started);
        if (!made) return 3;
        int linger = int.Parse(args[hold ? 1 : 3]);
        if (hold) return Hold(linger);
        Thread.Sleep(linger);
        return 0;
    }
}
