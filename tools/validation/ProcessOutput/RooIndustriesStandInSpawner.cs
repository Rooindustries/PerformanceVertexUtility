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
    public static int Main(string[] args) {
        if (args[0] == "wait") { Thread.Sleep(600000); return 0; }
        if (args[0] == "exit") { Thread.Sleep(int.Parse(args[1])); return 0; }
        Security security = new Security();
        security.Length = Marshal.SizeOf(typeof(Security));
        bool denied = args[1] == "1";
        if (denied && !Describe("D:", 1, out security.Descriptor, IntPtr.Zero)) return 2;
        Startup startup = new Startup();
        startup.Size = Marshal.SizeOf(typeof(Startup));
        string self = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
        StringBuilder command = new StringBuilder("\"" + self + "\" " + string.Join(" ", args, 4, args.Length - 4));
        uint flags = 0x00000008u | (args[2] == "1" ? 0x01000000u : 0u);
        Started started;
        bool made = CreateProcessW(self, command, ref security, IntPtr.Zero, false, flags, IntPtr.Zero, null,
            ref startup, out started);
        if (!made) return 3;
        Thread.Sleep(int.Parse(args[3]));
        return 0;
    }
}
