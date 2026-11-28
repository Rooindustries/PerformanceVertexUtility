using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

static class WriterCutChecks
{
    private sealed record State(int Generation, int Check);

    private const int ExceptionEvent = 1, CreateProcessEvent = 3, ExitProcessEvent = 5, LoadDllEvent = 6;
    private const uint Breakpoint = 0x80000003, SingleStep = 0x80000004;
    private const uint Continue = 0x00010002, NotHandled = 0x80010001;
    private const int ContextControl = 0x00100001, ContextSize = 0x4D0;
    private static readonly string[] Calls = ["NtWriteFile", "NtFlushBuffersFile", "NtSetInformationFile"];

    public static void Child(string path)
    {
        OperationFiles.Write(path, new State(1, 1));
        Console.WriteLine("ready " + GetCurrentThreadId());
        Console.ReadLine();
        OperationFiles.Write(path, new State(2, 2));
        Console.WriteLine("done");
        Console.ReadLine();
    }

    public static void Run(Action<bool, string> check, string directory, string label, string scripts, string governor)
    {
        var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var common = Quote(Path.Combine(scripts, "OperationState.Common.ps1"));
        var method = "GetType('RooIndustriesProcessGovernor').GetMethod('WriteJsonFile',[Reflection.BindingFlags]'NonPublic,Static')";
        var kinds = new (string Name, Func<string, ProcessStartInfo> Start)[]
        {
            ("C#", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path } }),
            ("PowerShell", path => Script(shell, ". '" + common + "'",
                "Write-RooIndustriesOperationJson @{generation=$n;check=$n} '" + Quote(path) + "'")),
            ("governor", path => Script(shell, "$w=[Reflection.Assembly]::LoadFrom('" + Quote(governor) + "')." + method,
                "$null=$w.Invoke($null,@(@{generation=$n;check=$n},'" + Quote(path) + "'))")),
        };
        var scores = new List<(string Name, int Lost, int Cuts)>();
        foreach (var (name, start) in kinds)
        {
            var steps = Cut(start(Path.Combine(directory, name + "-census", "state.json")), 0).Labels;
            var lost = 0;
            for (var at = 1; at <= steps.Count; at++)
            {
                var path = Path.Combine(directory, name + "-" + at, "state.json");
                var cut = Cut(start(path), at).Cut;
                var outcome = cut == "none" ? "not cut" : Outcome(path);
                if (outcome is not ("old" or "new")) lost++;
                Console.WriteLine($"Cut {label} {name} {at}/{steps.Count} {Step(steps, at)}, before {cut}: {outcome}");
            }
            Console.WriteLine($"Cut score {label} {name}: {lost} of {steps.Count} cuts lost the saved file");
            scores.Add((name, lost, steps.Count));
        }
        foreach (var (name, lost, cuts) in scores)
            check(cuts > 2 && lost == 0, $"{label}: a {name} writer killed before each file call of a write leaves the whole old or new file");
    }

    private static ProcessStartInfo Script(string shell, string setup, string write)
    {
        var text = "$ErrorActionPreference='Stop'\n" + setup + "\n$n=1;" + write
            + "\n[Console]::Out.WriteLine('ready '+[AppDomain]::GetCurrentThreadId())\n$null=[Console]::In.ReadLine()\n$n=2;" + write
            + "\n[Console]::Out.WriteLine('done')\n$null=[Console]::In.ReadLine()";
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(text));
        return new ProcessStartInfo(shell) { ArgumentList = { "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded } };
    }

    private static string Quote(string text) => text.Replace("'", "''");

    private static string Step(List<string> steps, int at)
    {
        var flushed = steps.IndexOf("flush") + 1;
        var publish = Enumerable.Range(flushed + 1, steps.Count - flushed).Where(at => steps[at - 1] is "rename" or "delete").ToList();
        if (at <= flushed) return "writing the temporary file";
        if (publish.Count == 0 || at > publish[^1]) return "after the publish";
        if (at < publish[0]) return "temporary file flushed";
        return at == publish[0] ? "just before the publish" : "inside the publish";
    }

    private static string Outcome(string path)
    {
        if (!File.Exists(path)) return "missing";
        var bytes = File.ReadAllBytes(path);
        if (bytes.Length == 0) return "empty";
        try
        {
            using var document = JsonDocument.Parse(bytes);
            var generation = document.RootElement.GetProperty("generation").GetInt32();
            if (generation != document.RootElement.GetProperty("check").GetInt32()) return "mixed";
            return generation switch { 1 => "old", 2 => "new", _ => "unknown" };
        }
        catch (Exception error) when (error is JsonException or KeyNotFoundException or InvalidOperationException or FormatException)
        {
            return "unreadable";
        }
    }

    private static (List<string> Labels, string Cut) Cut(ProcessStartInfo start, int at)
    {
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        using var child = Process.Start(start) ?? throw new InvalidOperationException("The writer did not start.");
        var attached = false;
        try
        {
            var ready = child.StandardOutput.ReadLine() ?? throw new InvalidOperationException("The writer exited before its first write.");
            if (!ready.StartsWith("ready ", StringComparison.Ordinal)) throw new InvalidOperationException("The writer printed: " + ready);
            var writer = int.Parse(ready[6..]);
            var done = new ManualResetEventSlim();
            var output = child.StandardOutput;
            new Thread(() =>
            {
                try { while (output.ReadLine() is { } line) if (line == "done") done.Set(); }
                catch (Exception error) when (error is ObjectDisposedException or IOException) { }
            }) { IsBackground = true }.Start();
            if (!DebugActiveProcess(child.Id)) throw new Win32Exception();
            attached = true;
            return Trace(child, writer, done, at);
        }
        finally
        {
            if (!child.HasExited)
            {
                if (attached) DebugActiveProcessStop(child.Id);
                child.Kill();
            }
            child.WaitForExit(TimeSpan.FromSeconds(30));
        }
    }

    private static (List<string> Labels, string Cut) Trace(Process child, int writer, ManualResetEventSlim done, int at)
    {
        var ntdll = NativeLibrary.Load("ntdll.dll");
        var traps = Calls.ToDictionary(call => (long)NativeLibrary.GetExport(ntdll, call), call => (Name: call, Original: (byte)0));
        var rearm = new Dictionary<int, long>();
        var labels = new List<string>();
        var debugEvent = new byte[256];
        var raw = Marshal.AllocHGlobal(ContextSize + 16);
        var context = (IntPtr)(((long)raw + 15) & ~15L);
        var cut = "none";
        var armed = false;
        var killed = false;
        var deadline = DateTime.UtcNow.AddSeconds(120);
        try
        {
            while (true)
            {
                if (DateTime.UtcNow > deadline) throw new TimeoutException("The writer did not finish within 120 seconds.");
                if (done.IsSet && !killed) { killed = true; TerminateProcess(child.Handle, 1); }
                if (!WaitForDebugEvent(debugEvent, 100)) continue;
                var code = BitConverter.ToInt32(debugEvent, 0);
                var process = BitConverter.ToInt32(debugEvent, 4);
                var thread = BitConverter.ToInt32(debugEvent, 8);
                var status = Continue;
                if (code is CreateProcessEvent or LoadDllEvent) CloseHandle((IntPtr)BitConverter.ToInt64(debugEvent, 16));
                if (code == ExitProcessEvent)
                {
                    ContinueDebugEvent(process, thread, Continue);
                    return (labels, cut);
                }
                if (code == ExceptionEvent)
                {
                    var exception = BitConverter.ToUInt32(debugEvent, 16);
                    var address = BitConverter.ToInt64(debugEvent, 32);
                    if (exception == Breakpoint && armed && traps.TryGetValue(address, out var trap))
                    {
                        var handle = OpenThread(0x58, false, thread);
                        try
                        {
                            Marshal.WriteInt32(context, 0x30, ContextControl);
                            if (!GetThreadContext(handle, context)) throw new Win32Exception();
                            if (thread == writer && !killed)
                            {
                                labels.Add(Label(trap.Name, child.Handle, Marshal.ReadInt64(context, 0x98)));
                                if (labels.Count == at) { cut = labels[^1]; killed = true; TerminateProcess(child.Handle, 1); }
                            }
                            if (!killed)
                            {
                                Marshal.WriteInt64(context, 0xF8, address);
                                Marshal.WriteInt32(context, 0x44, Marshal.ReadInt32(context, 0x44) | 0x100);
                                if (!SetThreadContext(handle, context)) throw new Win32Exception();
                                Poke(child.Handle, address, trap.Original);
                                rearm[thread] = address;
                            }
                        }
                        finally { CloseHandle(handle); }
                    }
                    else if (exception == Breakpoint && !armed)
                    {
                        foreach (var trapAddress in traps.Keys.ToList())
                        {
                            var original = new byte[1];
                            if (!ReadProcessMemory(child.Handle, (IntPtr)trapAddress, original, 1, out _)) throw new Win32Exception();
                            traps[trapAddress] = (traps[trapAddress].Name, original[0]);
                            Poke(child.Handle, trapAddress, 0xCC);
                        }
                        armed = true;
                        child.StandardInput.WriteLine("go");
                    }
                    else if (exception == SingleStep && rearm.Remove(thread, out var trapped)) Poke(child.Handle, trapped, 0xCC);
                    else if (exception != Breakpoint) status = NotHandled;
                }
                ContinueDebugEvent(process, thread, status);
            }
        }
        finally { Marshal.FreeHGlobal(raw); }
    }

    private static string Label(string call, IntPtr process, long stack)
    {
        if (call == "NtWriteFile") return "write";
        if (call == "NtFlushBuffersFile") return "flush";
        var kind = new byte[4];
        if (!ReadProcessMemory(process, (IntPtr)(stack + 0x28), kind, 4, out _)) throw new Win32Exception();
        return BitConverter.ToInt32(kind) switch
        {
            4 => "set-times",
            10 or 65 => "rename",
            13 or 64 => "delete",
            var other => "set-info-" + other,
        };
    }

    private static void Poke(IntPtr process, long address, byte value)
    {
        if (!WriteProcessMemory(process, (IntPtr)address, [value], 1, out _)) throw new Win32Exception();
        FlushInstructionCache(process, (IntPtr)address, 1);
    }

    [DllImport("kernel32.dll")] private static extern int GetCurrentThreadId();
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugActiveProcess(int processId);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DebugActiveProcessStop(int processId);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool WaitForDebugEvent([Out] byte[] debugEvent, int milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool ContinueDebugEvent(int processId, int threadId, uint status);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr OpenThread(int access, bool inherit, int threadId);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetThreadContext(IntPtr thread, IntPtr context);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetThreadContext(IntPtr thread, IntPtr context);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(IntPtr process, int exitCode);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool FlushInstructionCache(IntPtr process, IntPtr address, nint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadProcessMemory(IntPtr process, IntPtr address, [Out] byte[] buffer, nint size, out nint read);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool WriteProcessMemory(IntPtr process, IntPtr address, byte[] buffer, nint size, out nint written);
}
