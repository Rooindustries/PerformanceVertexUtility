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
        var setup = Path.Combine(directory, "setup-alone", "Invoke-GovernorSetup.ps1");
        Directory.CreateDirectory(Path.GetDirectoryName(setup)!);
        File.Copy(Path.Combine(scripts, "Invoke-GovernorSetup.ps1"), setup);
        var app = Directory.CreateDirectory(Path.Combine(directory, "setup-app")).FullName;
        var writers = new (string Name, Func<string, ProcessStartInfo> Start)[]
        {
            ("C#", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path } }),
            ("PowerShell", path => Script(shell, ". '" + common + "'",
                "Write-RooIndustriesOperationJson @{generation=$n;check=$n} '" + Quote(path) + "'")),
            ("governor", path => Script(shell, "$w=[Reflection.Assembly]::LoadFrom('" + Quote(governor) + "')." + method,
                "$null=$w.Invoke($null,@(@{generation=$n;check=$n},'" + Quote(path) + "'))")),
        };
        var kinds = writers.Select(writer => (writer.Name, writer.Start, Seed: (Action<string>?)null)).Concat(
        [
            ("setup fallback", path => Script(shell, "$s='" + Quote(setup) + "'", "& $s -Action Suspend -AppRoot '" + Quote(app)
                + "' -StatePath $(if($n -eq 1){'" + Quote(path) + ".warm'}else{'" + Quote(path) + "'}) *>$null"),
                path => Seed(path, "[{\"generation\":1,\"check\":1}]")),
            ("setup fallback move", path => new ProcessStartInfo("cmd.exe", "/d /c \"echo ready 0& set /p go=& move /y \""
                + path + ".tmp\" \"" + path + "\"& echo done& set /p end=\""),
                path => { Seed(path, "{\"generation\":1,\"check\":1}"); File.WriteAllText(path + ".tmp", "{\"generation\":2,\"check\":2}"); }),
        ]).ToList();
        var named = new List<(string Name, string Outcome)>();
        foreach (var (name, start) in writers)
        {
            var shortRoot = Path.Combine(Path.GetPathRoot(Path.GetFullPath(directory))!, "rl" + Guid.NewGuid().ToString("N")[..8]);
            var path = Path.Combine(shortRoot, new string('n', 216) + ".json");
            try { Cut(start(path), 0); named.Add((name, Outcome(path))); }
            catch (InvalidOperationException error) { named.Add((name, error.Message)); }
            finally { if (Directory.Exists(shortRoot)) Directory.Delete(shortRoot, true); }
            Console.WriteLine($"Long name {label} {name}: {named[^1].Outcome}");
        }
        var scores = new List<(string Name, int Lost, int Cuts)>();
        foreach (var (name, start, seed) in kinds)
        {
            var census = Path.Combine(directory, name + "-census", "state.json");
            seed?.Invoke(census);
            var steps = Cut(start(census), 0).Labels;
            var lost = 0;
            for (var at = 1; at <= steps.Count; at++)
            {
                var path = Path.Combine(directory, name + "-" + at, "state.json");
                seed?.Invoke(path);
                var cut = Cut(start(path), at).Cut;
                var outcome = cut == "none" ? "not cut" : Outcome(path);
                if (outcome is not ("old" or "new")) lost++;
                Console.WriteLine($"Cut {label} {name} {at}/{steps.Count} {Step(steps, at)}, before {cut}: {outcome}");
            }
            Console.WriteLine($"Cut score {label} {name}: {lost} of {steps.Count} cuts lost the saved file");
            scores.Add((name, lost, steps.Count));
        }
        foreach (var (name, outcome) in named)
            check(outcome == "new", $"{label}: a {name} writer saves a file whose name is 221 characters long");
        foreach (var (name, lost, cuts) in scores)
            check(cuts > 0 && lost == 0, $"{label}: a {name} writer killed before each file call of a write leaves the whole old or new file");
    }

    private static void Seed(string path, string text)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text);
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
            using var document = JsonDocument.Parse(Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF'));
            var root = document.RootElement;
            if (root.ValueKind == JsonValueKind.Array)
            {
                if (root.GetArrayLength() == 0) return "new";
                root = root[0];
            }
            var generation = root.GetProperty("generation").GetInt32();
            if (generation != root.GetProperty("check").GetInt32()) return "mixed";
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
        var finished = false;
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
                            if ((writer == 0 || thread == writer) && !killed && !finished)
                            {
                                var stack = Marshal.ReadInt64(context, 0x98);
                                labels.Add(Label(trap.Name, child.Handle, stack));
                                if (labels.Count == at) { cut = labels[^1]; killed = true; TerminateProcess(child.Handle, 1); }
                                else if (labels[^1] == "write" && WritesDone(child.Handle, stack)) finished = true;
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

    private static bool WritesDone(IntPtr process, long stack)
    {
        var arguments = new byte[16];
        if (!ReadProcessMemory(process, (IntPtr)(stack + 0x30), arguments, 16, out _) || BitConverter.ToInt32(arguments, 8) < 4) return false;
        var text = new byte[4];
        return ReadProcessMemory(process, (IntPtr)BitConverter.ToInt64(arguments, 0), text, 4, out _) && Encoding.ASCII.GetString(text) == "done";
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
