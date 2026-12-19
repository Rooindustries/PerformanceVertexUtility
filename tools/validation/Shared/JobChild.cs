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
    private static readonly List<RooIndustriesJobChild> unreported = new List<RooIndustriesJobChild>();
    private static readonly string deadlineRecords =
        Environment.GetEnvironmentVariable("ROO_INDUSTRIES_DEADLINE_RECORDS");
    private static readonly string deadlineSignalName =
        Environment.GetEnvironmentVariable("ROO_INDUSTRIES_DEADLINE_SIGNAL");
    private static readonly Semaphore deadlineSignal = OpenSignal();
    private IntPtr job;
    private string name;
    private bool shown;
    private int outputShown;
    private int errorShown;
    private Collector output;
    private Collector error;
    private int consumed;
    private int id;
    private int exitCode;
    private bool disposed;

    public Process Process { get; private set; }
    public StreamWriter Input { get; private set; }
    public int Id { get { return id; } }
    public bool HasExited { get { return disposed || Process.HasExited; } }
    public int ExitCode { get { return disposed ? exitCode : Process.ExitCode; } }
    public string Output { get { return output == null ? "" : output.Text(); } }
    public string Error { get { return error == null ? "" : error.Text(); } }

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

    public HashSet<int> GetProcessIds()
    {
        return GetProcessIds(job);
    }

    internal static HashSet<int> GetProcessIds(IntPtr job)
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

    private RooIndustriesJobChild() { }

    static RooIndustriesJobChild()
    {
#if NETCOREAPP
        AppDomain.CurrentDomain.UnhandledException += (sender, failure) => Console.Error.WriteLine(Report());
        AppDomain.CurrentDomain.ProcessExit += (sender, exit) =>
        {
            if (Environment.ExitCode != 0) Console.Error.WriteLine(Report());
        };
#endif
    }

    public static string Report()
    {
        StringBuilder text = new StringBuilder();
        lock (unreported)
        {
            foreach (RooIndustriesJobChild child in unreported.ToArray())
            {
                bool done = child.disposed;
                try { text.Append(child.Unshown()); }
                catch (Exception problem)
                {
                    text.Append(Environment.NewLine).Append("Output of ").Append(child.name).Append(' ').Append(child.id);
                    text.Append(" could not be read: ").Append(problem.Message);
                    continue;
                }
                if (done) unreported.Remove(child);
            }
        }
        return text.ToString();
    }

    private string Unshown()
    {
        string state = State();
        string said = Output;
        string complained = Error;
        string fresh = said.Substring(Math.Min(outputShown, said.Length)) + " ";
        fresh = (fresh + complained.Substring(Math.Min(errorShown, complained.Length))).Trim();
        if (shown && fresh.Length == 0) return "";
        string heading = (shown ? "More output of " : "Output of ") + name + " " + id + " (" + state + "): ";
        Shown(said, complained);
        return Environment.NewLine + heading + fresh;
    }

    private void Shown(string said, string complained)
    {
        shown = true;
        outputShown = said.Length;
        errorShown = complained.Length;
    }

    private string State()
    {
        try { return HasExited ? "exit " + ExitCode : "running"; }
        catch (Exception problem) { return problem.Message; }
    }

    public static string DeadlineRecords { get { return deadlineRecords; } }

    public static void ContainSelf()
    {
        IntPtr job = CreateJobObjectW(IntPtr.Zero, null);
        if (job == IntPtr.Zero)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "The process's own job could not be created.");
        Limits limits = new Limits();
        limits.LimitFlags = 0x2000u;
        if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(Limits))))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "The process's own job could not be prepared.");
        if (!AssignProcessToJobObject(job, new IntPtr(-1)))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "The process could not join its own job.");
    }

    public static RooIndustriesJobChild Start(ProcessStartInfo start)
    {
        return Start(start, false);
    }

    public static RooIndustriesJobChild Start(ProcessStartInfo start, bool allowBreakaway)
    {
        RooIndustriesJobChild child = new RooIndustriesJobChild();
        IntPtr[] pipes = new IntPtr[6];
        IntPtr attributes = IntPtr.Zero, jobList = IntPtr.Zero, handleList = IntPtr.Zero, environment = IntPtr.Zero;
        bool attributesReady = false;
        Microsoft.Win32.SafeHandles.SafeFileHandle inputHandle = null, outputHandle = null, errorHandle = null;
        try
        {
            child.job = CreateJobObjectW(IntPtr.Zero, null);
            if (child.job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "The child job could not be created.");
            Limits limits = new Limits();
            limits.LimitFlags = allowBreakaway ? 0x2800u : 0x2000u;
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
                child.name = Path.GetFileName(start.FileName);
                GC.KeepAlive(child.Process.Handle);
                if (ResumeThread(info.Thread) == 0xFFFFFFFF) throw new Win32Exception(Marshal.GetLastWin32Error(), start.FileName + " could not be resumed.");
            }
            finally
            {
                CloseHandle(info.Thread);
                CloseHandle(info.Process);
            }
            foreach (int theirs in new[] { 0, 3, 5 }) { CloseHandle(pipes[theirs]); pipes[theirs] = IntPtr.Zero; }
            inputHandle = new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[1], true);
            pipes[1] = IntPtr.Zero;
            outputHandle = new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[2], true);
            pipes[2] = IntPtr.Zero;
            errorHandle = new Microsoft.Win32.SafeHandles.SafeFileHandle(pipes[4], true);
            pipes[4] = IntPtr.Zero;
            child.Input = new StreamWriter(new FileStream(inputHandle, FileAccess.Write, 4096, false), Console.InputEncoding);
            if (!start.RedirectStandardInput) child.Input.Dispose();
            child.output = new Collector(new FileStream(outputHandle, FileAccess.Read, 4096, true), start.StandardOutputEncoding ?? Console.OutputEncoding, start.RedirectStandardOutput ? null : Console.OpenStandardOutput());
            child.error = new Collector(new FileStream(errorHandle, FileAccess.Read, 4096, true), start.StandardErrorEncoding ?? Console.OutputEncoding, start.RedirectStandardError ? null : Console.OpenStandardError());
            child.output.Next();
            child.error.Next();
            lock (unreported) unreported.Add(child);
            return child;
        }
        catch (Exception error)
        {
            foreach (IntPtr handle in pipes) if (handle != IntPtr.Zero) CloseHandle(handle);
            foreach (Microsoft.Win32.SafeHandles.SafeFileHandle handle in new[] { inputHandle, outputHandle, errorHandle }) if (handle != null) handle.Dispose();
            try
            {
                child.Dispose();
            }
            catch (Exception cleanup)
            {
                throw new AggregateException("The child process could not start and its cleanup was not complete.", error, cleanup);
            }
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
        Stopwatch exited = null;
        while (true)
        {
            bool ended = output.Ended || exited != null && exited.ElapsedMilliseconds > 1000;
            string text = output.Text();
            string rest = text.Length > consumed ? text.Substring(consumed) : "";
            int end = rest.IndexOf('\n');
            if (end >= 0) { consumed += end + 1; return rest.Substring(0, end).TrimEnd('\r'); }
            if (ended)
            {
                if (output.Failure != null) throw new IOException("The child's output could not be read in full: " + output.Failure);
                consumed = text.Length;
                return rest.Length == 0 ? null : rest;
            }
            if (exited == null && HasExited) exited = Stopwatch.StartNew();
            if (clock.ElapsedMilliseconds > milliseconds) Stop(label + " printed no line within " + milliseconds / 1000 + " s");
            Thread.Sleep(20);
        }
    }

    public const int ChildDeadline = 180000;

#if NETCOREAPP
    public static bool Reached(WaitHandle ready, Process child)
    {
        var clock = Stopwatch.StartNew();
        while (!ready.WaitOne(50))
            if (child.HasExited || clock.ElapsedMilliseconds > ChildDeadline) return false;
        return !child.HasExited;
    }

    public static string Line(Process child, string label, string expected)
    {
        var line = child.StandardOutput.ReadLineAsync();
        var clock = Stopwatch.StartNew();
        while (!line.Wait(50) && !child.HasExited && clock.ElapsedMilliseconds < ChildDeadline) { }
        var reported = line.Wait(1000);
        if (reported && line.Result is { } said && (expected.EndsWith(' ') ? said.StartsWith(expected, StringComparison.Ordinal) : said == expected)) return said;
        var running = !reported && !child.HasExited;
        var missed = label + (running ? " did not print " + expected.Trim() + " within " + ChildDeadline / 1000 + " s" : !reported ? " exited before it printed " + expected.Trim() : line.Result is null ? " closed its output before it printed " + expected.Trim() : " printed something other than " + expected.Trim()) + " (" + Ended(child, line) + ").";
        throw running ? new TimeoutException(missed) : new InvalidOperationException(missed);
    }

    public static string Ended(Process child, Task<string?>? line = null)
    {
        var running = !child.HasExited;
        if (running) child.Kill(true);
        var exited = child.WaitForExit(10000);
        ProcessStartInfo? start;
        try { start = child.StartInfo; } catch (InvalidOperationException) { start = null; }
        var output = (line ?? Task.FromResult<string?>(null)).ContinueWith(read => read.Result + " " + (start?.RedirectStandardOutput == true ? child.StandardOutput.ReadToEnd() : ""), TaskScheduler.Default);
        var error = start?.RedirectStandardError == true ? child.StandardError.ReadToEndAsync() : Task.FromResult("");
        var said = Task.WaitAll([output, error], 10000) ? (output.Result + " " + error.Result).Trim() : "its output stayed open for 10 s";
        return (!exited ? "still running 10 s after it was ended" : (running ? "ended while still running, exit " : "exit ") + child.ExitCode) + ": " + said;
    }
#endif

    public string ReadFailure { get { return output.Failure ?? error.Failure; } }

    public bool TryFinish(int milliseconds)
    {
        Stopwatch clock = Stopwatch.StartNew();
        while (Running || !output.Ended || !error.Ended)
        {
            if (clock.ElapsedMilliseconds > milliseconds) return false;
            Thread.Sleep(20);
        }
        if (ReadFailure != null) throw new IOException("The child's output could not be read in full: " + ReadFailure);
        return true;
    }

    public void InterruptConsoles(string helper)
    {
        if (!Running) return;
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
            "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(helper));
        start.RedirectStandardInput = start.RedirectStandardOutput = start.RedirectStandardError = true;
        using (var sender = Start(start))
        {
            sender.Release();
            IntPtr query;
            if (!DuplicateHandle(new IntPtr(-1), job, sender.Process.Handle, out query, 4, false, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The console helper could not query the suite job.");
            sender.Input.WriteLine(query.ToInt64());
            sender.Input.Close();
            if (!sender.TryFinish(ChildDeadline)) throw new TimeoutException("The console helper did not finish in " + ChildDeadline / 1000 + " seconds: " + (sender.Output + " " + sender.Error).Trim());

            if (sender.ExitCode != 0) throw new IOException("The console helper failed: " + sender.Error);
        }
    }

    public void Release()
    {
        lock (unreported) unreported.Remove(this);
    }

    public void Finish(int milliseconds, string label)
    {
        if (TryFinish(milliseconds)) return;
        Stop(label + (!Process.HasExited ? " did not exit" : Running ? " exited but processes it started were still running" : " exited but its output stayed open") + " after " + milliseconds / 1000 + " s");
    }

    public void Stop(string message)
    {
        string signalProblem = Signal();
        string state = State();
        Exception ending = null;
        try { End(); }
        catch (Exception problem) { ending = problem; }
        string recorded = ending == null ? message : message + " (the child could not be ended: " + ending.Message + ")";
        if (signalProblem != null)
            recorded += " (the runner's deadline signal could not be raised: " + signalProblem + ")";
        Record(recorded, state);
        if (ending != null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(ending).Throw();
        string said = Decode(output);
        string complained = Decode(error);
        lock (unreported) Shown(said, complained);
        throw new TimeoutException(message + ". Output: " + (said + " " + complained).Trim());
    }

    private static Semaphore OpenSignal()
    {
        if (string.IsNullOrEmpty(deadlineSignalName)) return null;
        try { return Semaphore.OpenExisting(deadlineSignalName); }
        catch (Exception) { return null; }
    }

    private static string Signal()
    {
        if (string.IsNullOrEmpty(deadlineSignalName)) return null;
        try
        {
            (deadlineSignal ?? OpenSignal()).Release();
            return null;
        }
        catch (Exception problem) { return problem.Message; }
    }

    private void Record(string message, string state)
    {
        if (string.IsNullOrEmpty(deadlineRecords)) return;
        string record = deadlineRecords + "." + Guid.NewGuid().ToString("N");
        string heading = "Deadline: " + message + Environment.NewLine;
        heading += "Child: " + name + " " + id + " (" + state + " at the deadline)" + Environment.NewLine;
        MemoryStream raw = new MemoryStream();
        Append(raw, heading + "Stdout bytes: ");
        byte[] said = output == null ? new byte[0] : output.Bytes();
        raw.Write(said, 0, said.Length);
        Append(raw, Environment.NewLine + "Stderr bytes: ");
        byte[] complained = error == null ? new byte[0] : error.Bytes();
        raw.Write(complained, 0, complained.Length);
        Append(raw, Environment.NewLine);
        Write(record + ".raw", raw.ToArray());
        string text = heading + "Stdout (" + Named(output) + "): " + Decode(output, said) + Environment.NewLine;
        text += "Stderr (" + Named(error) + "): " + Decode(error, complained) + Environment.NewLine;
        text += "Record length " + deadlineSignalName + ": " + Encoding.UTF8.GetByteCount(text) + Environment.NewLine;
        Write(record + ".txt", Encoding.UTF8.GetBytes(text));
    }

    private static string Named(Collector stream)
    {
        return stream == null ? "none" : stream.EncodingName;
    }

    private static string Decode(Collector stream)
    {
        return stream == null ? "" : Decode(stream, stream.Bytes());
    }

    private static string Decode(Collector stream, byte[] bytes)
    {
        if (stream == null) return "";
        try { return stream.Replaced(bytes); }
        catch (Exception problem) { return "(could not be decoded: " + problem.Message + ")"; }
    }

    private static void Write(string path, byte[] bytes)
    {
        Stopwatch clock = Stopwatch.StartNew();
        while (true)
        {
            try
            {
                using (FileStream log = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read))
                    log.Write(bytes, 0, bytes.Length);
                return;
            }
            catch (Exception problem)
            {
                if (clock.ElapsedMilliseconds < 10000) { Thread.Sleep(20); continue; }
                try
                {
                    Stream console = Console.OpenStandardError();
                    string failure = "The deadline record could not be written to " + path + ": " + problem.Message;
                    string kind = path.EndsWith(".raw", StringComparison.Ordinal) ? "raw" : "text";
                    string block = "Deadline record start " + deadlineSignalName + " ";
                    block += Path.GetFileNameWithoutExtension(path) + " " + kind + " " + Convert.ToBase64String(bytes);
                    block += " Deadline record end " + deadlineSignalName;
                    Append(console, failure + Environment.NewLine + block + Environment.NewLine);
                    console.Flush();
                }
                catch (Exception) { }
                return;
            }
        }
    }

    private static void Append(Stream stream, string text)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(text);
        stream.Write(bytes, 0, bytes.Length);
    }

    public void Kill() { End(); }

    public bool WaitForExit(int milliseconds) { return disposed || Process.WaitForExit(milliseconds); }

    public void Dispose()
    {
        Exception first = null;
        Attempt(End, ref first);
        Attempt(() => { if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; } }, ref first);
        Attempt(() => { if (output != null) output.Close(); }, ref first);
        Attempt(() => { if (error != null) error.Close(); }, ref first);
        Attempt(() => { if (Input != null) Input.Dispose(); }, ref first);
        Attempt(() => { if (Process != null && !disposed && Process.HasExited) exitCode = Process.ExitCode; }, ref first);
        Attempt(() => { if (Process != null && !disposed) { Process.Dispose(); disposed = true; } }, ref first);
        if (first != null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(first).Throw();
    }

    private static void Attempt(Action step, ref Exception first)
    {
        try { step(); }
        catch (Exception error) { if (first == null) first = error; }
    }

    private void End()
    {
        if (job == IntPtr.Zero) return;
        int refused = TerminateJobObject(job, 1) ? 0 : Marshal.GetLastWin32Error();
        Stopwatch clock = Stopwatch.StartNew();
        while (Running && clock.ElapsedMilliseconds < 30000) Thread.Sleep(20);
        if (Running)
            throw new Win32Exception(refused, "The child's processes were still running 30 s after its job was ended.");
        clock.Restart();
        while (((output != null && !output.Ended) || (error != null && !error.Ended)) && clock.ElapsedMilliseconds < 10000) Thread.Sleep(20);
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

    private sealed class Collector
    {
        private readonly FileStream stream;
        private readonly Encoding encoding;
        private readonly Stream echo;
        private readonly MemoryStream received = new MemoryStream();
        private readonly byte[] buffer = new byte[4096];
        private volatile bool ended;
        private volatile string failure;

        public Collector(FileStream stream, Encoding encoding, Stream echo)
        {
            this.stream = stream;
            this.encoding = encoding;
            this.echo = echo;
        }

        public bool Ended { get { return ended; } }

        public string Failure { get { return failure; } }

        public string EncodingName { get { return encoding.WebName; } }

        public void Next()
        {
            while (true)
            {
                IAsyncResult pending;
                try { pending = stream.BeginRead(buffer, 0, buffer.Length, Completed, null); }
                catch (IOException problem) { Note(problem); Finish(); return; }
                catch (ObjectDisposedException) { Finish(); return; }
                if (!pending.CompletedSynchronously || !Take(pending)) return;
            }
        }

        public byte[] Bytes()
        {
            lock (received) return received.ToArray();
        }

        public string Replaced(byte[] bytes)
        {
            Encoding replacing = (Encoding)encoding.Clone();
            replacing.DecoderFallback = DecoderFallback.ReplacementFallback;
            return replacing.GetString(bytes);
        }

        public string Text()
        {
            using (StreamReader reader = new StreamReader(new MemoryStream(Bytes()), encoding))
                return reader.ReadToEnd();
        }

        public void Close()
        {
            try { CancelIoEx(stream.SafeFileHandle, IntPtr.Zero); }
            catch (ObjectDisposedException) { }
            stream.Dispose();
            Stopwatch clock = Stopwatch.StartNew();
            while (!ended && clock.ElapsedMilliseconds < 5000) Thread.Sleep(10);
        }

        private void Completed(IAsyncResult pending)
        {
            if (!pending.CompletedSynchronously && Take(pending)) Next();
        }

        private bool Take(IAsyncResult pending)
        {
            int count;
            try { count = stream.EndRead(pending); }
            catch (IOException problem) { Note(problem); count = 0; }
            catch (ObjectDisposedException) { count = 0; }
            catch (OperationCanceledException) { count = 0; }
            if (count == 0) { Finish(); return false; }
            lock (received) received.Write(buffer, 0, count);
            if (echo != null)
            {
                try { echo.Write(buffer, 0, count); }
                catch (IOException) { }
            }
            return true;
        }

        private void Note(IOException problem)
        {
            int code = problem.HResult & 0xFFFF;
            if (code != 109 && code != 38 && code != 995 && code != 233) failure = problem.Message;
        }

        private void Finish()
        {
            stream.Dispose();
            ended = true;
        }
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
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool QueryInformationJobObject(IntPtr job, int kind, byte[] data, int size, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr source, IntPtr targetProcess, out IntPtr target, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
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

public static class SuiteConsoles
{
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(int id);
    [DllImport("kernel32.dll", SetLastError = true)] static extern int GetConsoleProcessList(int[] ids, int count);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GenerateConsoleCtrlEvent(int kind, int group);

    public static void Interrupt(IntPtr job)
    {
        int self = Process.GetCurrentProcess().Id;
        var sent = new HashSet<int>();
        var failures = new List<string>();
        if (!FreeConsole()) throw new Win32Exception();
        foreach (int id in RooIndustriesJobChild.GetProcessIds(job))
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
                if (!attached.IsSubsetOf(RooIndustriesJobChild.GetProcessIds(job)))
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
