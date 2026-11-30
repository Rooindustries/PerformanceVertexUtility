#pragma warning disable 649, 8600, 8601, 8602, 8603, 8604, 8618, 8625
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class RooIndustriesJobChild : IDisposable
{
    private IntPtr job;
    private readonly StringBuilder output = new StringBuilder();
    private readonly StringBuilder error = new StringBuilder();
    private FileStream outputStream;
    private FileStream errorStream;
    private volatile bool outputEnded;
    private volatile bool errorEnded;
    private int consumed;
    private int id;
    private int exitCode;
    private bool disposed;

    public Process Process { get; private set; }
    public StreamWriter Input { get; private set; }
    public int Id { get { return id; } }
    public bool HasExited { get { return disposed || Process.HasExited; } }
    public int ExitCode { get { return disposed ? exitCode : Process.ExitCode; } }
    public string Output { get { lock (output) return output.ToString(); } }
    public string Error { get { lock (error) return error.ToString(); } }

    public bool Running
    {
        get
        {
            Accounting info;
            if (job == IntPtr.Zero) return false;
            if (!QueryInformationJobObject(job, 1, out info, (uint)Marshal.SizeOf(typeof(Accounting)), IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The child job could not be read.");
            return info.ActiveProcesses != 0;
        }
    }

    private RooIndustriesJobChild() { }

    public static RooIndustriesJobChild Start(ProcessStartInfo start)
    {
        RooIndustriesJobChild child = new RooIndustriesJobChild();
        IntPtr[] pipes = new IntPtr[6];
        IntPtr attributes = IntPtr.Zero, jobList = IntPtr.Zero, handleList = IntPtr.Zero, environment = IntPtr.Zero;
        bool attributesReady = false;
        try
        {
            child.job = CreateJobObjectW(IntPtr.Zero, null);
            if (child.job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "The child job could not be created.");
            Limits limits = new Limits();
            limits.LimitFlags = 0x2000;
            if (!SetInformationJobObject(child.job, 9, ref limits, (uint)Marshal.SizeOf(typeof(Limits))))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The child job could not be prepared.");
            Security inherit = new Security();
            inherit.Length = Marshal.SizeOf(typeof(Security));
            inherit.InheritHandle = 1;
            if (!CreatePipe(out pipes[0], out pipes[1], ref inherit, 0) || !SetHandleInformation(pipes[1], 1, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The child input pipe could not be created.");
            Outbound(out pipes[2], out pipes[3], ref inherit);
            Outbound(out pipes[4], out pipes[5], ref inherit);
            IntPtr[] inherited = { pipes[0], pipes[3], pipes[5] };
            handleList = Marshal.AllocHGlobal(IntPtr.Size * inherited.Length);
            for (int index = 0; index < inherited.Length; index++) Marshal.WriteIntPtr(handleList, index * IntPtr.Size, inherited[index]);
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref size);
            attributes = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(attributes, 2, 0, ref size)) throw new Win32Exception(Marshal.GetLastWin32Error(), "The child start attributes could not be prepared.");
            attributesReady = true;
            jobList = Marshal.AllocHGlobal(IntPtr.Size);
            Marshal.WriteIntPtr(jobList, child.job);
            if (!UpdateProcThreadAttribute(attributes, 0, new IntPtr(0x2000D), jobList, new IntPtr(IntPtr.Size), IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The child could not be started inside its job.");
            if (!UpdateProcThreadAttribute(attributes, 0, new IntPtr(0x20002), handleList, new IntPtr(IntPtr.Size * inherited.Length), IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The child handles could not be limited.");
            StartupEx startup = new StartupEx();
            startup.Startup.Size = Marshal.SizeOf(typeof(StartupEx));
            startup.Startup.Flags = 0x100;
            startup.Startup.StdInput = pipes[0];
            startup.Startup.StdOutput = pipes[3];
            startup.Startup.StdError = pipes[5];
            startup.AttributeList = attributes;
            environment = Marshal.StringToHGlobalUni(EnvironmentBlock(start.EnvironmentVariables));
            StringBuilder commandLine = new StringBuilder(Quote(start.FileName) + Arguments(start));
            string directory = string.IsNullOrEmpty(start.WorkingDirectory) ? null : start.WorkingDirectory;
            ProcessInformation info;
            if (!CreateProcessW(null, commandLine, IntPtr.Zero, IntPtr.Zero, true, 0x4 | 0x400 | 0x08000000 | 0x80000, environment, directory, ref startup, out info))
                throw new Win32Exception(Marshal.GetLastWin32Error(), start.FileName + " could not be started.");
            try
            {
                child.Process = Process.GetProcessById(info.ProcessId);
                child.id = info.ProcessId;
                GC.KeepAlive(child.Process.Handle);
                if (ResumeThread(info.Thread) == 0xFFFFFFFF) throw new Win32Exception(Marshal.GetLastWin32Error(), start.FileName + " could not be resumed.");
            }
            finally
            {
                CloseHandle(info.Thread);
                CloseHandle(info.Process);
            }
            foreach (int theirs in new[] { 0, 3, 5 }) { CloseHandle(pipes[theirs]); pipes[theirs] = IntPtr.Zero; }
            child.Input = new StreamWriter(new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[1], true), FileAccess.Write, 4096, false), Console.InputEncoding);
            pipes[1] = IntPtr.Zero;
            if (!start.RedirectStandardInput) child.Input.Dispose();
            child.outputStream = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[2], true), FileAccess.Read, 4096, true);
            pipes[2] = IntPtr.Zero;
            child.errorStream = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[4], true), FileAccess.Read, 4096, true);
            pipes[4] = IntPtr.Zero;
            Pump(child.outputStream, start.StandardOutputEncoding ?? Console.OutputEncoding, child.output, start.RedirectStandardOutput ? TextWriter.Null : Console.Out, () => child.outputEnded = true);
            Pump(child.errorStream, start.StandardErrorEncoding ?? Console.OutputEncoding, child.error, start.RedirectStandardError ? TextWriter.Null : Console.Error, () => child.errorEnded = true);
            return child;
        }
        catch
        {
            foreach (IntPtr handle in pipes) if (handle != IntPtr.Zero) CloseHandle(handle);
            child.Dispose();
            throw;
        }
        finally
        {
            if (attributesReady) DeleteProcThreadAttributeList(attributes);
            foreach (IntPtr block in new[] { attributes, jobList, handleList, environment }) if (block != IntPtr.Zero) Marshal.FreeHGlobal(block);
        }
    }

    public string ReadLine(int milliseconds, string label)
    {
        Stopwatch clock = Stopwatch.StartNew();
        while (true)
        {
            bool ended = outputEnded;
            lock (output)
            {
                string text = output.ToString(consumed, output.Length - consumed);
                int end = text.IndexOf('\n');
                if (end >= 0) { consumed += end + 1; return text.Substring(0, end).TrimEnd('\r'); }
                if (ended) { consumed = output.Length; return text.Length == 0 ? null : text; }
            }
            if (clock.ElapsedMilliseconds > milliseconds) Stop(label + " printed no line within " + milliseconds / 1000 + " s");
            Thread.Sleep(20);
        }
    }

    public bool TryFinish(int milliseconds)
    {
        Stopwatch clock = Stopwatch.StartNew();
        while (Running || !outputEnded || !errorEnded)
        {
            if (clock.ElapsedMilliseconds > milliseconds) return false;
            Thread.Sleep(20);
        }
        return true;
    }

    public void Finish(int milliseconds, string label)
    {
        if (TryFinish(milliseconds)) return;
        Stop(label + (!Process.HasExited ? " did not exit" : Running ? " exited but processes it started were still running" : " exited but its output stayed open") + " after " + milliseconds / 1000 + " s");
    }

    public void Stop(string message)
    {
        End();
        throw new TimeoutException(message + ". Output: " + (Output + " " + Error).Trim());
    }

    public void Kill() { End(); }

    public bool WaitForExit(int milliseconds) { return disposed || Process.WaitForExit(milliseconds); }

    public void Dispose()
    {
        if (job != IntPtr.Zero) { End(); CloseHandle(job); job = IntPtr.Zero; }
        Close(outputStream);
        Close(errorStream);
        if (Input != null) Input.Dispose();
        if (Process == null || disposed) return;
        if (Process.HasExited) exitCode = Process.ExitCode;
        Process.Dispose();
        disposed = true;
    }

    private void End()
    {
        if (job == IntPtr.Zero) return;
        TerminateJobObject(job, 1);
        Stopwatch clock = Stopwatch.StartNew();
        while (Running && clock.ElapsedMilliseconds < 30000) Thread.Sleep(20);
        clock.Restart();
        while ((!outputEnded || !errorEnded) && clock.ElapsedMilliseconds < 10000) Thread.Sleep(20);
    }

    private static void Outbound(out IntPtr read, out IntPtr write, ref Security inherit)
    {
        string name = @"\\.\pipe\RooIndustriesJobChild-" + Guid.NewGuid().ToString("N");
        write = IntPtr.Zero;
        read = CreateNamedPipeW(name, 0x1 | 0x40000000 | 0x80000, 0, 1, 4096, 4096, 0, IntPtr.Zero);
        if (read == new IntPtr(-1)) { read = IntPtr.Zero; throw new Win32Exception(Marshal.GetLastWin32Error(), "The child output pipe could not be created."); }
        write = CreateFileW(name, 0x40000000, 0, ref inherit, 3, 0, IntPtr.Zero);
        if (write == new IntPtr(-1)) { write = IntPtr.Zero; throw new Win32Exception(Marshal.GetLastWin32Error(), "The child output pipe could not be opened."); }
    }

    private static async void Pump(FileStream stream, Encoding encoding, StringBuilder target, TextWriter echo, Action ended)
    {
        try
        {
            StreamReader reader = new StreamReader(new EndingReads(stream), encoding);
            char[] chars = new char[4096];
            int count;
            while ((count = await reader.ReadAsync(chars, 0, chars.Length)) > 0)
            {
                lock (target) target.Append(chars, 0, count);
                echo.Write(chars, 0, count);
            }
        }
        catch (IOException) { }
        catch (ObjectDisposedException) { }
        catch (OperationCanceledException) { }
        finally { stream.Dispose(); ended(); }
    }

    private sealed class EndingReads : Stream
    {
        private readonly Stream inner;
        public EndingReads(Stream inner) { this.inner = inner; }
        public override bool CanRead { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override int Read(byte[] buffer, int offset, int count) { return inner.Read(buffer, offset, count); }
        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        {
            return Task<int>.Factory.FromAsync(inner.BeginRead, inner.EndRead, buffer, offset, count, null);
        }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }
        public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    }

    private static void Close(FileStream stream)
    {
        if (stream == null) return;
        try { CancelIoEx(stream.SafeFileHandle, IntPtr.Zero); }
        catch (ObjectDisposedException) { }
        stream.Dispose();
    }

    private static string Arguments(ProcessStartInfo start)
    {
#if NETCOREAPP
        if (start.ArgumentList.Count != 0)
        {
            StringBuilder list = new StringBuilder();
            foreach (string argument in start.ArgumentList) list.Append(' ').Append(Quote(argument));
            return list.ToString();
        }
#endif
        return string.IsNullOrEmpty(start.Arguments) ? "" : " " + start.Arguments;
    }

    private static string Quote(string value)
    {
        if (value.Length != 0 && value.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return value;
        StringBuilder quoted = new StringBuilder("\"");
        int slashes = 0;
        foreach (char letter in value)
        {
            if (letter == '\\') { slashes++; continue; }
            quoted.Append('\\', letter == '"' ? slashes * 2 + 1 : slashes).Append(letter);
            slashes = 0;
        }
        return quoted.Append('\\', slashes * 2).Append('"').ToString();
    }

    private static string EnvironmentBlock(System.Collections.Specialized.StringDictionary values)
    {
        List<string> names = new List<string>();
        foreach (DictionaryEntry entry in values) names.Add((string)entry.Key);
        names.Sort(StringComparer.OrdinalIgnoreCase);
        StringBuilder block = new StringBuilder();
        foreach (string name in names) block.Append(name).Append('=').Append(values[name]).Append('\0');
        return block.Append('\0').ToString();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Accounting
    {
        public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
        public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Limits
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Security
    {
        public int Length;
        public IntPtr Descriptor;
        public int InheritHandle;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Startup
    {
        public int Size;
        public string Reserved, Desktop, Title;
        public int X, Y, XSize, YSize, XCountChars, YCountChars, FillAttribute, Flags;
        public short ShowWindow, Reserved2;
        public IntPtr Reserved3, StdInput, StdOutput, StdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupEx
    {
        public Startup Startup;
        public IntPtr AttributeList;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr Process, Thread;
        public int ProcessId, ThreadId;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateJobObjectW(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr job, int kind, ref Limits value, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool QueryInformationJobObject(IntPtr job, int kind, out Accounting value, uint size, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateNamedPipeW(string name, uint openMode, uint pipeMode, uint instances, uint outSize, uint inSize, uint timeout, IntPtr attributes);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateFileW(string name, uint access, uint share, ref Security attributes, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CreatePipe(out IntPtr read, out IntPtr write, ref Security attributes, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcessW(string application, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref StartupEx startup, out ProcessInformation information);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CancelIoEx(Microsoft.Win32.SafeHandles.SafeFileHandle handle, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CloseHandle(IntPtr handle);
}
