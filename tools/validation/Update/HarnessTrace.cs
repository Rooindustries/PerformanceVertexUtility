using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public sealed class RooIndustriesHarnessProcessTrace : IDisposable
{
    public sealed class StartRecord
    {
        public string EventNonce, TraceNonce, ProcessName, TimeCreatedFileTimeUtc, ReceivedAtUtc, ImagePath, CreationTimeFileTimeUtc, ParentCreationTimeFileTimeUtc;
        public int ProcessId, ParentProcessId;
    }
    public sealed class StopRecord
    {
        public int ProcessId;
        public string CreationTimeFileTimeUtc;
        public long ExitCode;
    }
    [StructLayout(LayoutKind.Sequential)] struct PropertyDescriptor { public long Name; public int Index, Reserved; }
    delegate void RecordCallback(IntPtr record);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int StartTraceW(out long session, string name, IntPtr properties);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int ControlTraceW(long session, string name, IntPtr properties, int code);
    [DllImport("advapi32.dll")] static extern int EnableTraceEx2(long session, ref Guid provider, int control, byte level, long any, long all, int timeout, IntPtr parameters);
    [DllImport("advapi32.dll", SetLastError = true)] static extern long OpenTraceW(IntPtr logfile);
    [DllImport("advapi32.dll")] static extern int ProcessTrace(long[] handles, int count, IntPtr start, IntPtr end);
    [DllImport("advapi32.dll")] static extern int CloseTrace(long consumer);
    [DllImport("advapi32.dll")] static extern int EventRegister(ref Guid provider, IntPtr callback, IntPtr context, out long handle);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int EventWriteString(long handle, byte level, long keyword, string text);
    [DllImport("advapi32.dll")] static extern int EventUnregister(long handle);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern int QueryDosDeviceW(string device, StringBuilder target, int size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(int access, bool inherit, int processId);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("tdh.dll")] static extern int TdhGetPropertySize(IntPtr record, int contextCount, IntPtr context, int count, ref PropertyDescriptor property, out int size);
    [DllImport("tdh.dll")] static extern int TdhGetProperty(IntPtr record, int contextCount, IntPtr context, int count, ref PropertyDescriptor property, int size, ref long value);
    static readonly IntPtr ProcessIdName = Marshal.StringToHGlobalUni("ProcessID"), CreateTimeName = Marshal.StringToHGlobalUni("CreateTime"), ExitCodeName = Marshal.StringToHGlobalUni("ExitCode");
    static readonly Guid KernelProcess = new Guid("22fb2cd6-0e7b-422b-a0c7-2fad1fd0e716");
    const int PropertiesSize = 120 + 2048, LogfileSize = 448;
    readonly object gate = new object();
    readonly Queue<StartRecord> pending = new Queue<StartRecord>();
    readonly List<StopRecord> stops = new List<StopRecord>();
    readonly HashSet<string> markers = new HashSet<string>();
    readonly Guid markerProvider = Guid.NewGuid();
    long markerHandle;
    readonly Dictionary<long, long> births = new Dictionary<long, long>();
    readonly Dictionary<string, string> devices = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    readonly string traceNonce, name;
    readonly RecordCallback callback;
    readonly IntPtr logfile, loggerName;
    readonly long session, consumer = -1;
    readonly Thread pump;
    volatile bool stopping;
    bool stopped, disposed;
    volatile string error, stopError;
    public string Error { get { return error; } }
    public string StopError { get { return stopError; } }
    public RooIndustriesHarnessProcessTrace(string traceNonce)
    {
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException("The process-start trace needs 64-bit PowerShell.");
        this.traceNonce = traceNonce;
        name = "RooIndustriesHarnessTrace-" + traceNonce;
        for (var letter = 'A'; letter <= 'Z'; letter++)
        {
            var target = new StringBuilder(1024);
            if (QueryDosDeviceW(letter + ":", target, target.Capacity) > 0) devices[target.ToString()] = letter + ":";
        }
        var properties = Properties();
        try { Check(StartTraceW(out session, name, properties)); }
        finally { Marshal.FreeHGlobal(properties); }
        callback = Capture;
        logfile = Marshal.AllocHGlobal(LogfileSize);
        loggerName = Marshal.StringToHGlobalUni(name);
        try
        {
            var provider = KernelProcess;
            Check(EnableTraceEx2(session, ref provider, 1, 4, 0x10, 0, 0, IntPtr.Zero));
            var marker = markerProvider;
            Check(EventRegister(ref marker, IntPtr.Zero, IntPtr.Zero, out markerHandle));
            Check(EnableTraceEx2(session, ref marker, 1, 4, 0, 0, 10000, IntPtr.Zero));
            for (var offset = 0; offset < LogfileSize; offset++) Marshal.WriteByte(logfile, offset, 0);
            Marshal.WriteIntPtr(logfile, 8, loggerName);
            Marshal.WriteInt32(logfile, 28, 0x100 | 0x10000000);
            Marshal.WriteIntPtr(logfile, 424, Marshal.GetFunctionPointerForDelegate(callback));
            consumer = OpenTraceW(logfile);
            if (consumer == -1) throw new Win32Exception(Marshal.GetLastWin32Error());
            pump = new Thread(Pump) { IsBackground = true };
            pump.Start();
        }
        catch { Dispose(); throw; }
    }
    static void Check(int status) { if (status != 0) throw new Win32Exception(status); }
    static IntPtr Properties()
    {
        var properties = Marshal.AllocHGlobal(PropertiesSize);
        for (var offset = 0; offset < PropertiesSize; offset++) Marshal.WriteByte(properties, offset, 0);
        Marshal.WriteInt32(properties, 0, PropertiesSize);
        Marshal.WriteInt32(properties, 40, 2);
        Marshal.WriteInt32(properties, 44, 0x20000);
        Marshal.WriteInt32(properties, 64, 0x100 | 0x10000000);
        Marshal.WriteInt32(properties, 68, 1);
        Marshal.WriteInt32(properties, 116, 120);
        return properties;
    }
    void Pump()
    {
        var status = ProcessTrace(new[] { consumer }, 1, IntPtr.Zero, IntPtr.Zero);
        if (!stopping) error = "Process-start trace stopped: " + status;
    }
    void Capture(IntPtr record)
    {
        try
        {
            var provider = (Guid)Marshal.PtrToStructure(new IntPtr(record.ToInt64() + 24), typeof(Guid));
            if (provider == markerProvider)
            {
                var text = Marshal.PtrToStringUni(Marshal.ReadIntPtr(record, 96), (Marshal.ReadInt16(record, 86) & 0xffff) / 2).TrimEnd('\0');
                lock (gate) { markers.Add(text); Monitor.PulseAll(gate); }
                return;
            }
            if (provider != KernelProcess) return;
            var id = Marshal.ReadInt16(record, 40) & 0xffff;
            if (id == 2) { Stopped(record); return; }
            if (id != 1) return;
            var version = Marshal.ReadByte(record, 42);
            var length = Marshal.ReadInt16(record, 86) & 0xffff;
            var data = Marshal.ReadIntPtr(record, 96);
            var sequenced = version >= 2;
            var offset = sequenced ? 48 : version == 0 ? 20 : 24;
            if (length < offset + (sequenced ? 2 : 0)) throw new InvalidDataException("A process-start event is shorter than its fixed fields.");
            if (sequenced) offset += 8 + 4 * Marshal.ReadByte(data, 49);
            var image = new StringBuilder();
            for (var at = offset; at + 1 < length; at += 2)
            {
                var character = (char)Marshal.ReadInt16(data, at);
                if (character == '\0') break;
                image.Append(character);
            }
            var path = DosPath(image.ToString());
            var created = Marshal.ReadInt64(data, sequenced ? 12 : 4);
            var parent = Marshal.ReadInt32(data, sequenced ? 20 : 12);
            string parentCreated = null;
            if (sequenced)
                lock (gate)
                {
                    long known;
                    births[Marshal.ReadInt64(data, 4)] = created;
                    if (births.TryGetValue(Marshal.ReadInt64(data, 24), out known)) parentCreated = known.ToString(CultureInfo.InvariantCulture);
                }
            var start = new StartRecord {
                EventNonce = Guid.NewGuid().ToString("N"), TraceNonce = traceNonce,
                ProcessId = Marshal.ReadInt32(data, 0), ParentProcessId = parent,
                ProcessName = path.Length > 0 ? Path.GetFileName(path) : null, ImagePath = path.Length > 0 ? path : null,
                TimeCreatedFileTimeUtc = Marshal.ReadInt64(record, 16).ToString(CultureInfo.InvariantCulture),
                CreationTimeFileTimeUtc = created.ToString(CultureInfo.InvariantCulture),
                ParentCreationTimeFileTimeUtc = parentCreated ?? Created(parent),
                ReceivedAtUtc = DateTime.UtcNow.ToString("o")
            };
            lock (gate) pending.Enqueue(start);
        }
        catch (Exception failure) { error = failure.ToString(); }
    }
    void Stopped(IntPtr record)
    {
        try
        {
            var stop = new StopRecord { ProcessId = (int)Property(record, ProcessIdName), CreationTimeFileTimeUtc = Property(record, CreateTimeName).ToString(CultureInfo.InvariantCulture), ExitCode = Property(record, ExitCodeName) };
            lock (gate) stops.Add(stop);
        }
        catch (Exception failure) { stopError = failure.ToString(); }
    }
    static long Property(IntPtr record, IntPtr name)
    {
        var property = new PropertyDescriptor { Name = name.ToInt64(), Index = -1 };
        int size;
        Check(TdhGetPropertySize(record, 0, IntPtr.Zero, 1, ref property, out size));
        if (size < 1 || size > 8) throw new InvalidDataException("A process-stop property has an unexpected size.");
        long value = 0;
        Check(TdhGetProperty(record, 0, IntPtr.Zero, 1, ref property, size, ref value));
        return value;
    }
    string DosPath(string device)
    {
        foreach (var pair in devices)
            if (device.StartsWith(pair.Key + "\\", StringComparison.OrdinalIgnoreCase)) return pair.Value + device.Substring(pair.Key.Length);
        return device;
    }
    static string Created(int processId)
    {
        var process = OpenProcess(0x1000, false, processId);
        if (process == IntPtr.Zero) return null;
        try
        {
            long creation, exit, kernel, user;
            return GetProcessTimes(process, out creation, out exit, out kernel, out user) ? creation.ToString(CultureInfo.InvariantCulture) : null;
        }
        finally { CloseHandle(process); }
    }
    public StartRecord[] Pending() { lock (gate) return pending.ToArray(); }
    public StopRecord[] Stops() { lock (gate) return stops.ToArray(); }
    public void Acknowledge(int count)
    {
        lock (gate) { for (int index = 0; index < count; index++) pending.Dequeue(); }
    }
    int Control(int code)
    {
        var properties = Properties();
        try { return ControlTraceW(session, null, properties, code); }
        finally { Marshal.FreeHGlobal(properties); }
    }
    public void Drain()
    {
        if (stopped) return;
        if (stopping) throw new InvalidOperationException("The process trace failed to stop, so it was not drained.");
        var nonce = Guid.NewGuid().ToString("N");
        Check(Control(3));
        Check(EventWriteString(markerHandle, 0, 0, nonce));
        Check(Control(3));
        var deadline = DateTime.UtcNow.AddSeconds(30);
        lock (gate)
            while (!markers.Remove(nonce))
            {
                if (error != null) throw new InvalidOperationException("Process-start trace failed: " + error);
                if (DateTime.UtcNow >= deadline) throw new TimeoutException("The process trace did not deliver its drain marker within 30 seconds.");
                Monitor.Wait(gate, 100);
            }
        if (error != null) throw new InvalidOperationException("Process-start trace failed: " + error);
    }
    public void Stop()
    {
        if (stopped) return;
        if (stopping) throw new InvalidOperationException("The process trace failed to stop, so it was not drained.");
        stopping = true;
        var status = Control(1);
        if (status == 0 && pump != null) pump.Join();
        Check(status);
        stopped = true;
    }
    public static void StopSession(string traceNonce)
    {
        var properties = Properties();
        try
        {
            var status = ControlTraceW(0, "RooIndustriesHarnessTrace-" + traceNonce, properties, 1);
            if (status != 4201) Check(status);
        }
        finally { Marshal.FreeHGlobal(properties); }
    }
    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        try { if (!stopping) Stop(); }
        finally
        {
            try
            {
                if (consumer != -1) CloseTrace(consumer);
                if (pump != null) pump.Join();
                if (markerHandle != 0) EventUnregister(markerHandle);
            }
            finally
            {
                Marshal.FreeHGlobal(loggerName);
                Marshal.FreeHGlobal(logfile);
            }
        }
    }
}
