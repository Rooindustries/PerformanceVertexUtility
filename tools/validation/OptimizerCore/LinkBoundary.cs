using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class LinkBoundary
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, FileShare share, IntPtr security,
        FileMode mode, uint flags, IntPtr template);

    [DllImport("ntdll.dll")]
    static extern int NtSetInformationFile(SafeFileHandle file, out IoStatus result, byte[] data, int size, int kind);

    [StructLayout(LayoutKind.Sequential)]
    struct IoStatus { public IntPtr Result, Information; }

    public static void Child(string root)
    {
        using var file = CreateFileW(Path.Combine(root, "write.tmp"), 0x40010000, FileShare.Read, IntPtr.Zero,
            FileMode.CreateNew, 0x04000000, IntPtr.Zero);
        if (file.IsInvalid) Marshal.ThrowExceptionForHR(Marshal.GetHRForLastWin32Error());
        using var stream = new FileStream(file, FileAccess.Write, 1);
        stream.Write("new"u8);
        stream.Flush(true);
        var name = Encoding.Unicode.GetBytes("record.json");
        var offset = IntPtr.Size == 8 ? 20 : 12;
        var data = new byte[offset + 4 + name.Length];
        data[0] = 3;
        BitConverter.TryWriteBytes(data.AsSpan(offset - 4), name.Length);
        name.CopyTo(data, offset);
        var status = NtSetInformationFile(file, out _, data, data.Length, 72);
        if (status != 0) throw new IOException($"Link failed with NTSTATUS 0x{status:X8}");
        Console.WriteLine("linked");
        Thread.Sleep(Timeout.Infinite);
    }

    public static void Run() => ReplaceRaceChecks.InFolder(Environment.GetEnvironmentVariable("VOLUME")!, "link-boundary", root =>
    {
        var format = new DriveInfo(Path.GetPathRoot(root)!).DriveFormat;
        Console.WriteLine($"Link boundary volume={format}");
        if (format != "ReFS") throw new IOException("Expected NTFS");
        var target = Path.Combine(root, "record.json");
        File.WriteAllText(target, "old");
        using var writer = Process.Start(new ProcessStartInfo(Environment.ProcessPath!)
        {
            UseShellExecute = false, RedirectStandardOutput = true, ArgumentList = { "--link-child", root }
        })!;
        bool Inspect(string phase)
        {
            using var handle = NativeFiles.OpenFile(target);
            var links = NativeFiles.Info(handle).Links;
            var content = new byte[16];
            var saved = Encoding.UTF8.GetString(content, 0, RandomAccess.Read(handle, content, 0));
            var temporary = File.Exists(Path.Combine(root, "write.tmp"));
            Console.WriteLine($"Link boundary {phase} links={links} data={saved} temporary={temporary}");
            return links == 1 && saved == "new";
        }
        bool live;
        try
        {
            var ready = writer.StandardOutput.ReadLineAsync().WaitAsync(TimeSpan.FromSeconds(60)).GetAwaiter();
            if (ready.GetResult() != "linked") throw new IOException("Writer did not link");
            live = Inspect("paused");
        }
        finally
        {
            if (!writer.HasExited) writer.Kill();
            writer.WaitForExit();
            Console.WriteLine($"Link boundary child exit={writer.ExitCode}");
        }
        var killed = Inspect("killed");
        if (writer.ExitCode == 0 || live || !killed) throw new IOException("Single-link invariant failed");
    });
}
