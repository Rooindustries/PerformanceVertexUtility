using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class GovernorFixtureJob : IDisposable
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle OpenJobObject(uint access, bool inherit, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateJobObject(SafeFileHandle job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool QueryInformationJobObject(SafeFileHandle job, int kind, out Accounting info,
        int size, IntPtr returned);
    [StructLayout(LayoutKind.Sequential)]
    struct Accounting
    {
        public long User, Kernel, PeriodUser, PeriodKernel;
        public uint Faults, Total, Active, Terminated;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref Limits limits, int size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool IsProcessInJob(IntPtr process, SafeFileHandle job, out bool member);
    [StructLayout(LayoutKind.Sequential)]
    struct Limits
    {
        public long PerProcessTime, PerJobTime;
        public uint Flags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
        public uint ProcessLimit;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
        public ulong Reads, Writes, Other, ReadBytes, WriteBytes, OtherBytes;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    readonly SafeFileHandle job;
    readonly MemoryMappedFile errors;
    public readonly string Name = @"Global\RooIndustriesFixture-" + Guid.NewGuid().ToString("N");

    public GovernorFixtureJob()
    {
        job = CreateJobObject(IntPtr.Zero, Name);
        if (job.IsInvalid) throw new Win32Exception();
        try {
            var limits = new Limits { Flags = 0x2000 };
            if (!SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(typeof(Limits))))
                throw new Win32Exception();
            errors = MemoryMappedFile.CreateNew(Name + "-errors", sizeof(int));
        } catch {
            job.Dispose();
            throw;
        }
    }

    public bool Contains(Process process)
    {
        bool member;
        if (!IsProcessInJob(process.Handle, job, out member)) throw new Win32Exception();
        return member;
    }

    public uint Active {
        get {
            Accounting info;
            if (!QueryInformationJobObject(job, 1, out info, Marshal.SizeOf(typeof(Accounting)), IntPtr.Zero))
                throw new Win32Exception();
            return info.Active;
        }
    }

    public void Dispose()
    {
        if (job.IsClosed) return;
        try {
            if (!TerminateJobObject(job, 1)) throw new Win32Exception();
            var clock = Stopwatch.StartNew();
            while (Active != 0 && clock.ElapsedMilliseconds < 10000) Thread.Sleep(20);
            if (Active != 0) throw new TimeoutException("Fixture job still has " + Active + " processes.");
            using (var view = errors.CreateViewAccessor()) {
                int code = view.ReadInt32(0);
                if (code != 0) throw new Win32Exception(code, EnrollmentError(code));
            }
        } finally {
            errors.Dispose();
            job.Dispose();
        }
    }

    static string EnrollmentError(int code)
    {
        return "Fixture job enrollment failed (Win32 " + code + "): " + new Win32Exception(code).Message;
    }

    public static void Main(string[] args)
    {
        bool enroll = args.Length == 2 && args[1].StartsWith(@"Global\RooIndustriesFixture-", StringComparison.Ordinal);
        if (enroll) {
            using (var target = OpenJobObject(1, false, args[1])) {
                if (target.IsInvalid || !AssignProcessToJobObject(target, new IntPtr(-1))) {
                    int code = Marshal.GetLastWin32Error();
                    Console.Error.WriteLine(EnrollmentError(code));
                    try {
                        using (var errors = MemoryMappedFile.OpenExisting(args[1] + "-errors"))
                        using (var view = errors.CreateViewAccessor()) view.Write(0, code);
                    } catch (Exception error) {
                        Console.Error.WriteLine(error.Message);
                    }
                    Environment.Exit(code);
                }
            }
        }
        if (args.Length == 0 || args[0] != "ping") {
            Thread.Sleep(TimeSpan.FromSeconds(args.Length > 0 ? int.Parse(args[0]) : 600));
            return;
        }
        if (!enroll)
            Environment.Exit(1);
        var ping = Path.Combine(Environment.SystemDirectory, "PING.EXE");
        var start = new ProcessStartInfo(ping, "-n 900 127.0.0.1") { UseShellExecute = false };
        using (var child = Process.Start(start)) child.WaitForExit();
    }
}
