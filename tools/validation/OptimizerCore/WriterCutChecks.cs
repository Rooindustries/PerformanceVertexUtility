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
    private const int ContextControl = 0x00100003, ContextSize = 0x4D0;
    private static readonly byte[] Planted = Encoding.UTF8.GetBytes("another program's file");
    private static readonly string[] Calls = ["NtWriteFile", "NtFlushBuffersFile", "NtSetInformationFile"];

    public static void Child(string path, bool bytes)
    {
        Write(path, 1, bytes);
        Console.WriteLine("ready " + GetCurrentThreadId());
        Console.ReadLine();
        Write(path, 2, bytes);
        Console.WriteLine("done");
        Console.ReadLine();
    }

    private static void Write(string path, int generation, bool bytes)
    {
        if (bytes) OperationFiles.WriteBytes(path, Encoding.UTF8.GetBytes("{\"generation\":" + generation + ",\"check\":" + generation + "}"));
        else OperationFiles.Write(path, new State(generation, generation));
    }

    public static void Run(Action<bool, string> check, string directory, string label, string scripts, string governor, bool setups)
    {
        var local = Path.Combine(Path.GetTempPath(), "roo-industries-cut-setup-" + Guid.NewGuid().ToString("N"));
        try { Run(check, directory, label, scripts, governor, setups, local); }
        finally { if (Directory.Exists(local)) Directory.Delete(local, true); }
    }

    private static void Run(Action<bool, string> check, string directory, string label, string scripts, string governor, bool setups, string local)
    {
        var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var common = Quote(Path.Combine(scripts, "OperationState.Common.ps1"));
        var harness = Quote(Path.GetFullPath(Path.Combine(scripts, "..", "..", "LeanClientOptimizer.ps1")));
        var extract = "[Management.Automation.Language.Parser]::ParseFile('" + harness + "',[ref]$null,[ref]$null).Find({param($a) "
            + "$a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Write-JsonFile'},$true).Extent.Text";
        var method = "GetType('RooIndustriesProcessGovernor').GetMethod('WriteJsonFile',[Reflection.BindingFlags]'NonPublic,Static')";
        var alone = Path.Combine(local, "alone", "Invoke-GovernorSetup.ps1");
        var full = Path.Combine(local, "full", "Invoke-GovernorSetup.ps1");
        foreach (var copy in new[] { alone, full })
        {
            Directory.CreateDirectory(Path.GetDirectoryName(copy)!);
            File.Copy(Path.Combine(scripts, "Invoke-GovernorSetup.ps1"), copy);
        }
        File.Copy(Path.Combine(scripts, "BrandCompatibility.Common.ps1"), Path.Combine(local, "full", "BrandCompatibility.Common.ps1"));
        var app = Directory.CreateDirectory(Path.Combine(local, "app")).FullName;
        Func<string, Func<string, ProcessStartInfo>> suspend = setup => path => Script(shell, "$s='" + Quote(setup) + "'",
            "& $s -Action Suspend -AppRoot '" + Quote(app) + "' -StatePath $(if($n -eq 1){'" + Quote(path) + ".warm'}else{'" + Quote(path) + "'}) *>$null");
        Action<string> record = path => Seed(path, "[{\"generation\":1,\"check\":1}]");
        Action<string> parent = path => Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var writers = new List<(string Name, Func<string, ProcessStartInfo> Start, Action<string>? Seed)>
        {
            ("C#", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path } }, null),
            ("PowerShell", path => Script(shell, ". '" + common + "'",
                "Write-RooIndustriesOperationJson @{generation=$n;check=$n} '" + Quote(path) + "'"), null),
            ("governor", path => Script(shell, "$w=[Reflection.Assembly]::LoadFrom('" + Quote(governor) + "')." + method,
                "$null=$w.Invoke($null,@(@{generation=$n;check=$n},'" + Quote(path) + "'))"), null),
            ("pointer and manifest", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path, "bytes" } }, parent),
            ("harness", path => Script(shell, ". '" + common + "'; . ([scriptblock]::Create(" + extract + "))",
                "Write-JsonFile @{generation=$n;check=$n} '" + Quote(path) + "'"), parent),
        };
        if (setups) writers.AddRange([("setup fallback", suspend(alone), record), ("setup full", suspend(full), record)]);
        else Console.WriteLine("SKIP setup writers: this PC has governor tasks that a real Suspend would change");
        var kinds = writers.ToList();
        if (setups)
            kinds.Add(("setup fallback move", path => new ProcessStartInfo("cmd.exe", "/d /c \"echo ready 0& set /p go=& move /y \""
                + path + ".tmp\" \"" + path + "\"& echo done& set /p end=\""),
                path => { Seed(path, "{\"generation\":1,\"check\":1}"); File.WriteAllText(path + ".tmp", "{\"generation\":2,\"check\":2}"); }));
        var named = new List<(string Name, string Outcome)>();
        foreach (var (name, start, _) in writers.Take(3))
        {
            var shortRoot = Path.Combine(Path.GetPathRoot(Path.GetFullPath(directory))!, "rl" + Guid.NewGuid().ToString("N")[..8]);
            var path = Path.Combine(shortRoot, new string('n', 216) + ".json");
            if (path.Length > 259) { Console.WriteLine($"SKIP Long name {label} {name}: the volume root leaves no room for a 221-character name"); continue; }
            try { Cut(start(path), 0); named.Add((name, Outcome(path))); }
            catch (InvalidOperationException error) { named.Add((name, error.Message)); }
            finally { if (Directory.Exists(shortRoot)) Directory.Delete(shortRoot, true); }
            Console.WriteLine($"Long name {label} {name}: {named[^1].Outcome}");
        }
        var collisions = new List<(string Name, bool Kept)>();
        foreach (var (name, start, seed) in writers)
        {
            var path = Path.Combine(directory, name + "-collision", "state.json");
            seed?.Invoke(path);
            var planted = Cut(start(path), 0, "plant").Planted;
            var kept = planted is not null && File.Exists(planted) && File.ReadAllBytes(planted).SequenceEqual(Planted);
            var outcome = Outcome(path);
            collisions.Add((name, kept && outcome == "new"));
            Console.WriteLine($"Collision {label} {name}: file at the temporary name {(planted is null ? "never planted" : kept ? "kept" : "changed or removed")}, saved file {outcome}");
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
                var outcome = Outcome(path);
                if (outcome is not ("old" or "new")) lost++;
                var point = cut == "none" ? "the write finished in fewer calls" : "before " + cut;
                Console.WriteLine($"Cut {label} {name} {at}/{steps.Count} {Step(steps, at)}, {point}: {outcome}");
            }
            Console.WriteLine($"Cut score {label} {name}: {lost} of {steps.Count} cuts lost the saved file");
            scores.Add((name, lost, steps.Count));
        }
        var races = new List<(string Name, string Order, bool Held)>();
        foreach (var (name, start, seed) in writers)
            foreach (var order in name == "setup fallback" ? new[] { "before" } : new[] { "after", "before", "without the rename" })
            {
                var path = Path.Combine(directory, name + "-" + order, "state.json");
                seed?.Invoke(path);
                var traced = Cut(start(path), 0, order);
                var kept = traced.Planted is null || File.Exists(traced.Planted) && File.ReadAllBytes(traced.Planted).SequenceEqual(Planted);
                var outcome = Outcome(path);
                races.Add((name, order, order == "after" ? traced.Planted is not null && kept && outcome == "new" : kept && outcome is "old" or "new"));
                Console.WriteLine($"Race {label} {name} {order}: {traced.Cut}, file at the temporary name "
                    + $"{(traced.Planted is null ? "not planted" : kept ? "kept" : "changed or removed")}, saved file {outcome}");
            }
        var bare = new List<(string Name, bool Saved)>();
        if (setups && label == "NTFS")
            foreach (var (name, setup) in new[] { ("setup fallback", alone), ("setup full", full) })
            {
                var folder = Directory.CreateDirectory(Path.Combine(directory, name + "-bare")).FullName;
                var info = new ProcessStartInfo(shell) { WorkingDirectory = folder, UseShellExecute = false, RedirectStandardOutput = true };
                foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", setup, "-Action", "Suspend", "-AppRoot", app, "-StatePath", "bare-state.json" })
                    info.ArgumentList.Add(argument);
                using var run = Process.Start(info)!;
                var printed = run.StandardOutput.ReadToEnd();
                run.WaitForExit();
                bare.Add((name, run.ExitCode == 0 && File.Exists(Path.Combine(folder, "bare-state.json"))));
                Console.WriteLine($"Bare name {label} {name}: exit {run.ExitCode}, record saved {File.Exists(Path.Combine(folder, "bare-state.json"))} {printed.Trim().Split('\n')[^1]}");
            }
        foreach (var (name, outcome) in named)
            check(outcome == "new", $"{label}: a {name} writer saves a file whose name is 221 characters long");
        foreach (var (name, kept) in collisions)
            check(kept, $"{label}: a {name} writer leaves a file already at its temporary name untouched and still saves");
        foreach (var (name, lost, cuts) in scores)
            check(cuts > 0 && lost == 0, $"{label}: a {name} writer killed before each file call of a write leaves the whole old or new file");
        foreach (var (name, order, held) in races)
            check(held, order == "after"
                ? $"{label}: a {name} writer leaves a file another program creates at its temporary name after the publish untouched"
                : $"{label}: a {name} writer never publishes or deletes a file another program swaps in at its temporary name "
                    + (order == "before" ? "before the publish" : "when the volume refuses the rename by handle"));
        foreach (var (name, saved) in bare)
            check(saved, $"{label}: {name} saves its record when given a bare file name");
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

    private static (List<string> Labels, string Cut, string? Planted) Cut(ProcessStartInfo start, int at, string mode = "")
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
            return Trace(child, writer, done, at, mode);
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

    private static (List<string> Labels, string Cut, string? Planted) Trace(Process child, int writer, ManualResetEventSlim done, int at, string mode)
    {
        var ntdll = NativeLibrary.Load("ntdll.dll");
        var calls = mode == "" ? Calls : mode == "plant" ? Calls.Append("NtCreateFile")
            : Calls.Concat(["NtCreateFile", "NtOpenFile"]).Concat(mode == "before" ? ["NtCreateUserProcess"] : []);
        var (refused, skip) = (false, false);
        var traps = calls.ToDictionary(call => (long)NativeLibrary.GetExport(ntdll, call), call => (Name: call, Original: (byte)0));
        string? planted = null, temporary = null;
        var (wrote, raced, returning, returnOriginal) = (false, "never raced", 0L, (byte)0);
        void Swap()
        {
            if (planted is not null) return;
            var prefix = refused ? "rename refused, " : "";
            try { File.Move(temporary!, temporary + ".aside"); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { raced = prefix + "swap refused: " + error.Message.Trim(); return; }
            File.WriteAllBytes(temporary!, Planted);
            (planted, raced) = (temporary, prefix + "swapped in another file");
        }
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
                if (code == CreateProcessEvent && writer == 0) writer = thread;
                if (code == ExitProcessEvent)
                {
                    ContinueDebugEvent(process, thread, Continue);
                    return (labels, mode is "" or "plant" ? cut : raced, planted);
                }
                if (code == ExceptionEvent)
                {
                    var exception = BitConverter.ToUInt32(debugEvent, 16);
                    var address = BitConverter.ToInt64(debugEvent, 32);
                    if (exception == Breakpoint && returning != 0 && address == returning)
                    {
                        var handle = OpenThread(0x58, false, thread);
                        try
                        {
                            Marshal.WriteInt32(context, 0x30, ContextControl);
                            if (!GetThreadContext(handle, context)) throw new Win32Exception();
                            Marshal.WriteInt64(context, 0xF8, address);
                            if (!SetThreadContext(handle, context)) throw new Win32Exception();
                            Poke(child.Handle, address, returnOriginal);
                            returning = 0;
                            if (!File.Exists(temporary)) { File.WriteAllBytes(temporary!, Planted); (planted, raced) = (temporary, "planted after the rename"); }
                        }
                        finally { CloseHandle(handle); }
                    }
                    else if (exception == Breakpoint && armed && traps.TryGetValue(address, out var trap))
                    {
                        var handle = OpenThread(0x58, false, thread);
                        try
                        {
                            Marshal.WriteInt32(context, 0x30, ContextControl);
                            if (!GetThreadContext(handle, context)) throw new Win32Exception();
                            var mine = writer == 0 || thread == writer;
                            if (trap.Name is "NtCreateFile" or "NtOpenFile")
                            {
                                var created = mine ? CreatePath(child.Handle, Marshal.ReadInt64(context, 0xB8)) : null;
                                if (temporary is null && created is not null && created.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase))
                                {
                                    temporary = created;
                                    if (mode == "plant") { File.WriteAllBytes(created, Planted); planted = created; }
                                }
                                else if ((mode == "before" && wrote || refused) && created == temporary) Swap();
                            }
                            else if (trap.Name == "NtCreateUserProcess") { if (mine && wrote) Swap(); }
                            else if (mine && !killed && !finished)
                            {
                                var stack = Marshal.ReadInt64(context, 0x98);
                                labels.Add(Label(trap.Name, child.Handle, stack));
                                wrote |= temporary is not null && labels[^1] == "write";
                                if (mode == "before" && wrote && labels[^1] is not ("write" or "flush")) Swap();
                                if (mode == "after" && labels[^1] == "rename" && returning == 0 && raced == "never raced")
                                {
                                    var back = new byte[8];
                                    if (!ReadProcessMemory(child.Handle, (IntPtr)stack, back, 8, out _)) throw new Win32Exception();
                                    returning = BitConverter.ToInt64(back);
                                    var original = new byte[1];
                                    if (!ReadProcessMemory(child.Handle, (IntPtr)returning, original, 1, out _)) throw new Win32Exception();
                                    returnOriginal = original[0];
                                    Poke(child.Handle, returning, 0xCC);
                                }
                                if (mode == "without the rename" && labels[^1] == "rename" && planted is null)
                                {
                                    var back = new byte[8];
                                    if (!ReadProcessMemory(child.Handle, (IntPtr)stack, back, 8, out _)) throw new Win32Exception();
                                    Marshal.WriteInt64(context, 0xF8, BitConverter.ToInt64(back));
                                    Marshal.WriteInt64(context, 0x98, stack + 8);
                                    Marshal.WriteInt64(context, 0x78, 0xC000000D);
                                    if (!SetThreadContext(handle, context)) throw new Win32Exception();
                                    (refused, raced, skip) = (true, "rename refused", true);
                                }
                                else if (labels.Count == at) { cut = labels[^1]; killed = true; TerminateProcess(child.Handle, 1); }
                                else if (labels[^1] == "write" && WritesDone(child.Handle, stack)) finished = true;
                            }
                            if (skip) skip = false;
                            else if (!killed)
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

    private static string? CreatePath(IntPtr process, long attributes)
    {
        var header = new byte[24];
        if (!ReadProcessMemory(process, (IntPtr)attributes, header, 24, out _) || BitConverter.ToInt64(header, 8) != 0) return null;
        var name = new byte[16];
        if (!ReadProcessMemory(process, (IntPtr)BitConverter.ToInt64(header, 16), name, 16, out _)) return null;
        var text = new byte[BitConverter.ToUInt16(name, 0)];
        if (!ReadProcessMemory(process, (IntPtr)BitConverter.ToInt64(name, 8), text, text.Length, out _)) return null;
        var path = Encoding.Unicode.GetString(text);
        if (path.StartsWith(@"\??\UNC\", StringComparison.Ordinal)) return @"\\" + path[8..];
        return path.StartsWith(@"\??\", StringComparison.Ordinal) ? path[4..] : null;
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
