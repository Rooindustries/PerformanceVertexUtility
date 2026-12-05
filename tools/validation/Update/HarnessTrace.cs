using System;
using System.Collections.Generic;
using System.Globalization;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;

public sealed class RooIndustriesHarnessProcessTrace : IDisposable
{
    public sealed class StartRecord
    {
        public string EventNonce, TraceNonce, ProcessName, TimeCreatedFileTimeUtc, ReceivedAtUtc, ImagePath, CreationTimeFileTimeUtc, ParentCreationTimeFileTimeUtc;
        public int ProcessId, ParentProcessId;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(int access, bool inherit, int processId);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryFullProcessImageName(IntPtr process, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    readonly object gate = new object();
    readonly Queue<StartRecord> pending = new Queue<StartRecord>();
    readonly ManagementEventWatcher watcher;
    readonly string traceNonce;
    volatile bool stopping;
    volatile string error;
    public string Error { get { return error; } }
    public RooIndustriesHarnessProcessTrace(string traceNonce)
    {
        this.traceNonce = traceNonce;
        watcher = new ManagementEventWatcher(new ManagementScope("\\\\.\\root\\cimv2"),
            new WqlEventQuery("SELECT * FROM Win32_ProcessStartTrace"));
        watcher.EventArrived += Capture;
        watcher.Stopped += Stopped;
        try { watcher.Start(); }
        catch { watcher.Dispose(); throw; }
    }
    void Capture(object sender, EventArrivedEventArgs args)
    {
        try
        {
            var value = args.NewEvent;
            var record = new StartRecord {
                EventNonce = Guid.NewGuid().ToString("N"), TraceNonce = traceNonce,
                ProcessId = Convert.ToInt32(value["ProcessID"], CultureInfo.InvariantCulture),
                ParentProcessId = Convert.ToInt32(value["ParentProcessID"], CultureInfo.InvariantCulture),
                ProcessName = Convert.ToString(value["ProcessName"], CultureInfo.InvariantCulture),
                TimeCreatedFileTimeUtc = Convert.ToInt64(value["TIME_CREATED"], CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture),
                ReceivedAtUtc = DateTime.UtcNow.ToString("o")
            };
            record.ParentCreationTimeFileTimeUtc = Created(record.ParentProcessId);
            Identify(record);
            lock (gate) pending.Enqueue(record);
        }
        catch (Exception failure) { error = failure.ToString(); }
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
    static void Identify(StartRecord record)
    {
        var process = OpenProcess(0x1000, false, record.ProcessId);
        if (process == IntPtr.Zero) return;
        try
        {
            long creation, exit, kernel, user;
            var name = new StringBuilder(32768);
            var size = name.Capacity;
            if (!GetProcessTimes(process, out creation, out exit, out kernel, out user) || !QueryFullProcessImageName(process, 0, name, ref size)) return;
            record.CreationTimeFileTimeUtc = creation.ToString(CultureInfo.InvariantCulture);
            record.ImagePath = name.ToString(0, size);
        }
        finally { CloseHandle(process); }
    }
    void Stopped(object sender, StoppedEventArgs args)
    {
        if (!stopping) error = "Process-start subscription stopped: " + args.Status;
    }
    public StartRecord[] Pending() { lock (gate) return pending.ToArray(); }
    public void Acknowledge(int count)
    {
        lock (gate) { for (int index = 0; index < count; index++) pending.Dequeue(); }
    }
    public void Stop() { if (!stopping) { stopping = true; watcher.Stop(); } }
    public void Dispose() { Stop(); watcher.Dispose(); }
}
