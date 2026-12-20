using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

static class WriterCutChecks
{
    private sealed record State(int Generation, int Check);

    private const int ExceptionEvent = 1, CreateProcessEvent = 3, ExitProcessEvent = 5, LoadDllEvent = 6;
    private const uint Breakpoint = 0x80000003, SingleStep = 0x80000004;
    private const uint Continue = 0x00010002, NotHandled = 0x80010001;
    private const int ContextControl = 0x00100003, ContextSize = 0x4D0, FilePosition = 14;
    private static readonly byte[] Planted = Encoding.UTF8.GetBytes("another program's file");
    private static readonly byte[] SetupMoveSeed = Encoding.UTF8.GetBytes("{\"generation\":2,\"check\":2}");
    private const string SetupMoveName = "123456789.tmp";
    private const string Displaced = "The replacement failed after displacing its target.";
    private const string FirstSaveRefused = "The first save was refused before moving its temporary file.";
    private static readonly string[] Calls = ["NtWriteFile", "NtFlushBuffersFile", "NtSetInformationFile"];

    public static void Child(string path, bool bytes)
    {
        if (Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_SINGLE_WRITE") == "1")
        {
            Console.WriteLine("ready " + GetCurrentThreadId());
            Console.ReadLine();
            try
            {
                Write(path, 2, bytes);
                Console.WriteLine("done");
            }
            catch (Exception error)
            {
                var messages = new List<string>();
                for (var inner = error; inner is not null; inner = inner.InnerException) messages.Add(inner.Message);
                Console.WriteLine("threw " + string.Join(" | ", messages).ReplaceLineEndings(" "));
            }
            Console.ReadLine();
            return;
        }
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
        Directory.CreateDirectory(directory);
        Publication.Record(directory, Publication.Classify(directory));
        var local = Path.Combine(Path.GetTempPath(), "roo-industries-cut-setup-" + Guid.NewGuid().ToString("N"));
        try { Run(check, directory, label, scripts, governor, setups, local); }
        finally { if (Directory.Exists(local)) Directory.Delete(local, true); }
    }

    private static void Run(Action<bool, string> check, string directory, string label, string scripts, string governor, bool setups, string local)
    {
        var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var common = RooIndustriesPowerShellText.Literal(Path.Combine(scripts, "OperationState.Common.ps1"));
        var harness = RooIndustriesPowerShellText.Literal(Path.GetFullPath(Path.Combine(scripts, "..", "..", "LeanClientOptimizer.ps1")));
        var extract = ". " + common + "; $ast=[Management.Automation.Language.Parser]::ParseFile("
            + harness + ",[ref]$null,[ref]$null); $functions=$ast.FindAll({param($a) "
            + "$a -is [Management.Automation.Language.FunctionDefinitionAst] -and "
            + "$a.Name -in 'Register-DataRoot','Write-JsonFile'},$true); "
            + ". ([scriptblock]::Create(($functions.Extent.Text -join [Environment]::NewLine))); ";
        var method = "GetType('RooIndustriesProcessGovernor').GetMethod('WriteJsonFile',[Reflection.BindingFlags]'NonPublic,Static')";
        var alone = Path.Combine(local, "alone", "Invoke-GovernorSetup.ps1");
        var full = Path.Combine(local, "full", "Invoke-GovernorSetup.ps1");
        foreach (var copy in new[] { alone, full })
        {
            Directory.CreateDirectory(Path.GetDirectoryName(copy)!);
            File.Copy(Path.Combine(scripts, "Invoke-GovernorSetup.ps1"), copy);
        }
        var publication = Path.Combine(scripts, "..", "native", "Storage", "RooIndustriesPublication.cs");
        File.Copy(publication, Path.Combine(local, "full", Path.GetFileName(publication)));
        const string brand = "BrandCompatibility.Common.ps1";
        File.Copy(Path.Combine(scripts, brand), Path.Combine(local, "full", brand));
        var app = Directory.CreateDirectory(Path.Combine(local, "app")).FullName;
        Func<string, Func<string, ProcessStartInfo>> suspend = setup => path =>
        {
            var start = Script(shell, "$s=" + RooIndustriesPowerShellText.Literal(setup),
                "& $s -Action Suspend -AppRoot " + RooIndustriesPowerShellText.Literal(app) + " -StatePath $(if($n -eq 1){" + RooIndustriesPowerShellText.Literal(path + ".warm") + "}else{" + RooIndustriesPowerShellText.Literal(path) + "}) *>$null");
            start.Environment["TEMP"] = local;
            start.Environment["TMP"] = local;
            return start;
        };
        Action<string> record = path => Seed(path, "[{\"generation\":1,\"check\":1}]");
        Action<string> parent = path => Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var writers = new List<(string Name, Func<string, ProcessStartInfo> Start, Action<string>? Seed)>
        {
            ("C#", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path } }, null),
            ("PowerShell", path => Script(shell, ". " + common,
                "Write-RooIndustriesOperationJson @{generation=$n;check=$n} " + RooIndustriesPowerShellText.Literal(path)), null),
            ("governor", path => Script(shell, "$w=[Reflection.Assembly]::LoadFrom(" + RooIndustriesPowerShellText.Literal(governor) + ")." + method,
                "$null=$w.Invoke($null,@(@{generation=$n;check=$n}," + RooIndustriesPowerShellText.Literal(path) + "))"), null),
            ("pointer and manifest", path => new ProcessStartInfo(Environment.ProcessPath!) { ArgumentList = { "--cut-writer-child", path, "bytes" } }, parent),
            ("harness", path => Script(shell, extract
                + "$DataRoot=" + RooIndustriesPowerShellText.Literal(Path.GetDirectoryName(path)!),
                "Write-JsonFile @{generation=$n;check=$n} " + RooIndustriesPowerShellText.Literal(path)), parent),
        };
        if (setups) writers.AddRange([("setup fallback", suspend(alone), record), ("setup full", suspend(full), record)]);
        else Console.WriteLine("SKIP setup writers: this PC has governor tasks that a real Suspend would change");
        var links = Publication.SupportsLinks(Path.Combine(directory, "state.json"));
        var kinds = writers.ToList();
        if (setups)
            kinds.Add(("setup fallback move", path => new ProcessStartInfo("cmd.exe", "/d /c \"echo ready 0& set /p go=& move /y \""
                + SetupMoveTemporary(path) + "\" \"" + path + "\"& echo done& set /p end=\""),
                path =>
                {
                    Seed(path, "{\"generation\":1,\"check\":1}");
                    File.WriteAllBytes(SetupMoveTemporary(path), SetupMoveSeed);
                }));
        var named = new List<(string Name, string Outcome)>();
        foreach (var (name, start, _) in writers.Take(3))
        {
            var shortRoot = Path.Combine(Path.GetPathRoot(Path.GetFullPath(directory))!, "rl" + Guid.NewGuid().ToString("N")[..8]);
            var path = Path.Combine(shortRoot, new string('n', 216) + ".json");
            if (path.Length > 259) { Console.WriteLine($"SKIP Long name {label} {name}: the volume root leaves no room for a 221-character name"); continue; }
            try { Cut(start(path), 0); named.Add((name, Saved(name, path))); }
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
            var outcome = Saved(name, path);
            collisions.Add((name, kept && outcome == "new"));
            Console.WriteLine($"Collision {label} {name}: file at the temporary name {(planted is null ? "never planted" : kept ? "kept" : "changed or removed")}, saved file {outcome}");
            RemoveFixtureFile(planted, Planted);
        }
        var scores = new List<(string Name, int Lost, int Cuts, bool Published)>();
        foreach (var (name, start, seed) in kinds)
        {
            var (lost, cuts, published) = (0, 0, false);
            for (var at = 1; at <= 64; at++)
            {
                var path = Path.Combine(directory, name + "-" + at, "state.json");
                seed?.Invoke(path);
                var traced = Cut(start(path), at);
                var cut = traced.Cut;
                if (cut == "none")
                {
                    Console.WriteLine(
                        $"Cut {label} {name} {at}: the write finished in {at - 1} calls, so the cuts end");
                    if (name == "setup fallback move")
                    {
                        check(Saved(name, path) == "new" && !File.Exists(SetupMoveTemporary(path)),
                            $"{label} {name}: the uncut move publishes generation 2 and leaves no source file");
                        RemoveFixtureFile(SetupMoveTemporary(path), SetupMoveSeed);
                    }
                    CheckCutTemporary(check, directory, label, name, at, path, traced.Temporary, links, false);
                    break;
                }
                var outcome = Saved(name, path);
                (cuts, published) = (cuts + 1, published || cut is "rename" or "link");
                if (outcome is not ("old" or "new")) lost++;
                Console.WriteLine($"Cut {label} {name} {at}, before {cut}: {outcome}");
                if (name == "setup fallback move") RemoveFixtureFile(SetupMoveTemporary(path), SetupMoveSeed);
                CheckCutTemporary(check, directory, label, name, at, path, traced.Temporary, links, true);
            }
            published |= name == "setup fallback";
            var publish = name == "setup fallback" ? "its publish runs in cmd (setup fallback move)" : published ? "the publish was cut" : "the publish was never cut";
            Console.WriteLine($"Cut score {label} {name}: {lost} of {cuts} cuts lost the saved file, {publish}");
            scores.Add((name, lost, cuts, published));
        }
        var races = new List<(string Name, string Order, bool Held)>();
        var refusals = links ? new[] { "link refused with 50", "link refused with 1", "link refused with 87" }
            : ["extended rename refused with 50", "extended rename refused with 1"];
        var orders = new[] { "after", "before" }.Concat(links ? [] : new[] { "without the rename" }).Concat(refusals);
        foreach (var (name, start, seed) in writers)
            foreach (var order in name == "setup fallback" ? new[] { "before" } : orders)
            {
                var path = Path.Combine(directory, name + "-" + order.Replace(' ', '-'), "state.json");
                seed?.Invoke(path);
                var traced = Cut(start(path), 0, order);
                var kept = traced.Planted is null || File.Exists(traced.Planted) && File.ReadAllBytes(traced.Planted).SequenceEqual(Planted);
                var outcome = Saved(name, path);
                var exercised = order switch
                {
                    "after" => traced.Planted is not null,
                    "before" => traced.Cut.Contains("swapped in") || traced.Cut.Contains("blocked"),
                    "without the rename" => traced.Cut.StartsWith("rename refused, ") && (traced.Cut.Contains("swapped in") || traced.Cut.Contains("blocked")),
                    _ => traced.Cut == (links ? "link refused" : "extended rename refused"),
                };
                var held = kept && (order switch
                {
                    "before" or "without the rename" => outcome is "old" or "new",
                    "link refused with 87" => outcome == "old",
                    _ when order.StartsWith("link") => outcome == "new",
                    _ => outcome == "new",
                });
                races.Add((name, order, exercised && held));
                Console.WriteLine($"Race {label} {name} {order}: {(exercised ? traced.Cut : "not exercised (" + traced.Cut + ")")}, file at the temporary name "
                    + $"{(traced.Planted is null ? "not planted" : kept ? "kept" : "changed or removed")}, saved file {outcome}");
                RemoveFixtureFile(traced.Planted, Planted);
            }
        var bare = new List<(string Name, bool Saved)>();
        if (setups && label == "NTFS")
            foreach (var (name, setup) in new[] { ("setup fallback", alone), ("setup full", full) })
            {
                var folder = Directory.CreateDirectory(Path.Combine(directory, name + "-bare")).FullName;
                var (exit, printed) = Suspend(shell, setup, app, folder, "bare-state.json");
                bare.Add((name, exit == 0 && File.Exists(Path.Combine(folder, "bare-state.json"))));
                Console.WriteLine($"Bare name {label} {name}: exit {exit}, record saved {File.Exists(Path.Combine(folder, "bare-state.json"))} {printed}");
            }
        string? marked = null;
        if (setups)
        {
            var folder = Directory.CreateDirectory(Path.Combine(directory, "R&D%PATH%^)")).FullName;
            var state = Path.Combine(folder, "state.json");
            var (exit, printed) = Suspend(shell, alone, app, folder, state);
            marked = exit == 0 ? Saved("setup fallback", state) : "exit " + exit;
            Console.WriteLine($"Marked folder {label} setup fallback: {marked} {printed}");
        }
        foreach (var (name, outcome) in named)
            check(outcome == "new", $"{label}: a {name} writer saves a file whose name is 221 characters long");
        foreach (var (name, kept) in collisions)
            check(kept, $"{label}: a {name} writer leaves a file already at its temporary name untouched and still saves");
        foreach (var (name, lost, cuts, published) in scores)
            check(cuts > 0 && published && lost == 0, $"{label}: a {name} writer killed before each file call of a write, its publish included, leaves the whole old or new file");
        foreach (var (name, order, held) in races)
            check(held, order switch
            {
                "after" => $"{label}: a {name} writer leaves a file another program creates at its temporary name after the publish untouched",
                "before" => $"{label}: a {name} writer never publishes or deletes a file another program swaps in at its temporary name before the publish",
                "without the rename" => $"{label}: a {name} writer never publishes or deletes a file another program swaps in at its temporary name when the volume refuses the rename by handle",
                "link refused with 87" => $"{label}: a {name} writer keeps old bytes after {order}",
                _ when order.StartsWith("link") => $"{label}: a {name} writer publishes new bytes after {order}",
                _ => $"{label}: a {name} writer still publishes with the ordinary rename when the {order}",
            });
        if (links)
        {
            var successFolder = Directory.CreateDirectory(
                Path.Combine(directory, "disposition-info-ex-success")).FullName;
            var successPath = Path.Combine(successFolder, "state.json");
            var successTrace = Cut(writers[0].Start(successPath), 0, "link refused with 1");
            var successOutcome = Saved("C#", successPath);
            var successTemps = Directory.GetFiles(successFolder, "*.tmp").Length;
            check(successTrace.Cut == "link refused" && successOutcome == "new" && successTemps == 0,
                $"{label}: FileDispositionInfoEx success publishes new bytes and leaves no temporary file");

            var refusalFolder = Directory.CreateDirectory(
                Path.Combine(directory, "disposition-info-ex-refusal")).FullName;
            var refusalPath = Path.Combine(refusalFolder, "state.json");
            var refusalTrace = Cut(writers[0].Start(refusalPath), 0, "disposition refused");
            var refusalOutcome = Saved("C#", refusalPath);
            var refusalTemps = Directory.GetFiles(refusalFolder, "*.tmp").Length;
            check(refusalTrace.Cut == "FileDispositionInfoEx refused" && refusalOutcome == "old" && refusalTemps == 0,
                $"{label}: FileDispositionInfoEx refusal names the failure, keeps old bytes, and leaves no temp");
        }
        if (label == "NTFS") DisplacedTargetRows(check, shell, scripts, directory, local, method);
        foreach (var (name, saved) in bare)
            check(saved, $"{label}: {name} saves its record when given a bare file name");
        if (marked is not null)
            check(marked == "new", $"{label}: setup fallback saves its record in a folder named with &, %, ^ and )");
        if (label == "NTFS") Mapped(check, shell, governor, method, directory);
        if (label == "NTFS") ReadOnlyTarget(check, shell, governor, method, directory);
        if (setups && label == "NTFS") SetupMapped(check, suspend(alone), directory);
    }

    private static void ReadOnlyTarget(Action<bool, string> check, string shell, string governor, string method, string directory)
    {
        var clock = new Stopwatch();
        ProcessStartInfo Writer(string path) => Script(shell, "$w=[Reflection.Assembly]::LoadFrom(" + RooIndustriesPowerShellText.Literal(governor) + ")." + method,
            "try{$null=$w.Invoke($null,@(@{generation=$n;check=$n}," + RooIndustriesPowerShellText.Literal(path) + "))}"
            + "catch{$e=$_.Exception.GetBaseException();[Console]::Out.WriteLine('failed 0x'+$e.HResult.ToString('X8')+' '+$e.Message)}");
        void Row(Action<string> row) => ReplaceRaceChecks.InFolder(directory, "governor-mapped", folder => row(Path.Combine(folder, "state.json")));
        Row(path =>
        {
            try
            {
                var before = Array.Empty<byte>();
                var outcome = Held(Writer(path), clock, () => { before = File.ReadAllBytes(path); File.SetAttributes(path, FileAttributes.ReadOnly); return null; });
                check(outcome?.Contains("0x80070005") == true && clock.Elapsed < TimeSpan.FromSeconds(1) && Outcome(path) == "old" && Kept(path, before),
                    $"NTFS: a governor writer refuses a read-only file at once with access denied and keeps it whole: {outcome} after {clock.ElapsedMilliseconds} ms");
            }
            finally { if (File.Exists(path)) File.SetAttributes(path, FileAttributes.Normal); }
        });
    }

    private static void SetupMapped(Action<bool, string> check, Func<string, ProcessStartInfo> setup, string directory)
    {
        var clock = new Stopwatch();
        void Row(Action<string> row) => ReplaceRaceChecks.InFolder(directory, "setup-mapped", folder => row(Path.Combine(folder, "state.json")));
        bool Moving(string path) => Directory.EnumerateFiles(Path.GetDirectoryName(path)!, "*.tmp").Any();
        Row(path =>
        {
            ReplaceRaceChecks.Holder? holder = null;
            var (moving, waiting) = (false, false);
            var outcome = Held(setup(path), clock, () => holder = ReplaceRaceChecks.Image(path, 0, hold: true), () =>
            {
                moving = Until(() => Moving(path), 120);
                Thread.Sleep(500);
                waiting = Moving(path);
                holder!.Release();
            });
            check(moving && waiting && outcome == "done" && Saved("setup fallback", path) == "new" && !Moving(path),
                $"NTFS: setup fallback waits while another process maps the file it replaces as an image and lands once the image is unmapped: {outcome}, temporary file {(!moving ? "never seen" : waiting ? "kept through the hold" : "gone within 500 ms")}");
        });
        Row(path =>
        {
            ReplaceRaceChecks.Holder? holder = null;
            var moving = false;
            var outcome = Held(setup(path), clock, () => holder = ReplaceRaceChecks.Image(path, 0, hold: true), () =>
            {
                moving = Until(() => Moving(path), 120);
                Until(() => !Moving(path), 30);
                holder!.Release();
            });
            check(moving && outcome?.Contains("Setup could not save") == true && clock.Elapsed >= TimeSpan.FromSeconds(5) && Kept(path, File.ReadAllBytes(Environment.ProcessPath!)),
                $"NTFS: setup fallback that another process blocks past the wait with an image mapping fails with its error after 5 seconds, keeps the previous file whole and removes its temporary file: {outcome} after {clock.ElapsedMilliseconds} ms");
        });
    }

    private static string? Held(ProcessStartInfo start, Stopwatch clock, Func<IDisposable?> hold, Action? during = null)
    {
        start.RedirectStandardInput = start.RedirectStandardOutput = start.RedirectStandardError = true;
        using var writer = Process.Start(start) ?? throw new InvalidOperationException("The writer did not start.");
        var timeout = TimeSpan.FromMilliseconds(RooIndustriesJobChild.ChildDeadline);
        string? Read() => writer.StandardOutput.ReadLineAsync().WaitAsync(timeout).GetAwaiter().GetResult();
        try
        {
            var errors = writer.StandardError.ReadToEndAsync();
            var outcome = Read();
            if (outcome?.StartsWith("ready ", StringComparison.Ordinal) == true)
                using (hold())
                {
                    clock.Restart();
                    writer.StandardInput.WriteLine();
                    during?.Invoke();
                    outcome = Read();
                    clock.Stop();
                }
            writer.StandardInput.Close();
            var error = errors.WaitAsync(timeout).GetAwaiter().GetResult();
            if (!writer.WaitForExit(10000)) throw new TimeoutException("The writer did not exit.");
            return outcome == "done" ? outcome : outcome + " " + error;
        }
        finally
        {
            if (!writer.HasExited) writer.Kill(true);
            if (!writer.WaitForExit(5000)) throw new TimeoutException("The writer was still running after it was stopped.");
        }
    }

    private static bool Kept(string path, byte[] previous) => File.ReadAllBytes(path).SequenceEqual(previous) && !Directory.GetFiles(Path.GetDirectoryName(path)!, "*.tmp").Any();

    private static bool Until(Func<bool> done, int seconds)
    {
        var clock = Stopwatch.StartNew();
        while (!done())
        {
            if (clock.Elapsed.TotalSeconds > seconds) return false;
            Thread.Sleep(5);
        }
        return true;
    }

    private static void Mapped(Action<bool, string> check, string shell, string governor,
        string method, string directory)
    {
        var clock = new Stopwatch();
        ProcessStartInfo Writer(string path) => Script(shell,
            "$w=[Reflection.Assembly]::LoadFrom(" + RooIndustriesPowerShellText.Literal(governor) + ")." + method,
            "try{$null=$w.Invoke($null,@(@{generation=$n;check=$n}," + RooIndustriesPowerShellText.Literal(path) + "))}"
            + "catch{$e=$_.Exception.GetBaseException();"
            + "[Console]::Out.WriteLine('failed 0x'+$e.HResult.ToString('X8'))}");
        foreach (var duration in new[] { 300, 8000 })
            ReplaceRaceChecks.InFolder(directory, "governor-mapped", folder =>
            {
                var path = Path.Combine(folder, "state.json");
                var start = Writer(path);
                start.RedirectStandardInput = start.RedirectStandardOutput = true;
                using var writer = Process.Start(start) ?? throw new InvalidOperationException("No governor writer.");
                Exception? failure = null;
                try
                {
                    string Read(string phase)
                    {
                        var reading = writer.StandardOutput.ReadLineAsync();
                        if (reading.Wait(RooIndustriesJobChild.ChildDeadline) && reading.Result is { } line) return line;
                        var exited = reading.IsCompleted;
                        var missed = "Governor writer " + (exited ? "exited" : "did not report") + " before " + phase + " (" + RooIndustriesJobChild.Ended(writer, reading) + ")";
                        throw exited ? new IOException(missed) : new TimeoutException(missed);
                    }
                    var ready = Read("ready");
                    if (!ready.StartsWith("ready ", StringComparison.Ordinal))
                        throw new InvalidOperationException("Governor writer printed " + ready + " instead of ready (" + RooIndustriesJobChild.Ended(writer) + ").");
                    string? outcome;
                    var threadId = int.Parse(ready[6..]);
                    using (var image = ReplaceRaceChecks.Image(path, duration, hold: true))
                    {
                        clock.Restart();
                        writer.StandardInput.WriteLine();
                        if (!SpinWait.SpinUntil(() =>
                        {
                            if (writer.HasExited || !Directory.EnumerateFiles(folder, "*.tmp").Any()) return false;
                            writer.Refresh();
                            using var thread = writer.Threads.Cast<ProcessThread>()
                                .FirstOrDefault(t => t.Id == threadId);
                            return thread is { ThreadState: System.Diagnostics.ThreadState.Wait,
                                WaitReason: ThreadWaitReason.ExecutionDelay };
                        }, 10000))
                            throw new TimeoutException("Governor writer never reached the mapped-file retry (" + RooIndustriesJobChild.Ended(writer) + ").");
                        image.Release();
                        outcome = Read("the mapped-file result");
                        clock.Stop();
                        writer.StandardInput.Close();
                    }
                    if (duration == 300)
                        check(outcome == "done" && Outcome(path) == "new",
                            $"The governor saves once the image mapping closes: {outcome}");
                    else
                        check(outcome == "failed 0x80070005" && clock.Elapsed >= TimeSpan.FromSeconds(5)
                            && File.ReadAllBytes(path).SequenceEqual(File.ReadAllBytes(Environment.ProcessPath!))
                            && !Directory.GetFiles(folder, "*.tmp").Any(),
                            $"The governor keeps the mapped file after 5 seconds: {outcome} after {clock.Elapsed}");
                }
                catch (Exception error) { failure = error; throw; }
                finally
                {
                    try
                    {
                        writer.StandardInput.Close();
                        if (!writer.WaitForExit(10000))
                        {
                            writer.Kill();
                            if (!writer.WaitForExit(5000)) throw new TimeoutException("Governor writer did not exit (" + RooIndustriesJobChild.Ended(writer) + ").");
                        }
                    }
                    catch (Exception error) when (failure is not null) { throw new AggregateException("The governor writer check failed and its cleanup was not complete.", failure, error); }
                }
            });
    }

    private static void DisplacedTargetRows(Action<bool, string> check, string shell, string scripts,
        string directory, string local, string method)
    {
        var hookedGovernor = BuildHookedGovernor(scripts, local);
        var core = new Func<string, ProcessStartInfo>(path => new ProcessStartInfo(Environment.ProcessPath!)
        {
            ArgumentList = { "--cut-writer-child", path },
        });
        var native = new Func<string, ProcessStartInfo>(path => GovernorSingleWriter(shell, hookedGovernor, method, path));
        var coreResults = new[] { 1, 50, 87 }.Select(code => DisplacedFailure(
            directory, "core", code, core, path => { Write(path, 2, false); return true; }, true)).ToArray();
        var nativeResults = new[] { 1, 50, 87 }.Select(code => DisplacedFailure(
            directory, "governor", code, native,
            path => Cut(GovernorSingleWriter(shell, hookedGovernor, method, path), 0).Ended == "done", false)).ToArray();
        var coreFirstSave = RefusedFirstSave(directory, "core", core, path => { Write(path, 2, false); return true; });
        var nativeFirstSave = RefusedFirstSave(directory, "governor", native,
            path => Cut(GovernorSingleWriter(shell, hookedGovernor, method, path), 0).Ended == "done");
        var coreOk = coreResults.All(result => result);
        var nativeOk = nativeResults.All(result => result);
        var coreOld = TargetPresent(directory, "core", core);
        var nativeOld = TargetPresent(directory, "governor", native);
        check(coreOk, "NTFS: a displaced target keeps one copy for Core after rename errors 1, 50 and 87, then a later save publishes cleanly");
        check(nativeOk, "NTFS: a displaced target keeps one copy for the governor after rename errors 1, 50 and 87, then a later save publishes cleanly");
        check(coreOld, "NTFS: a displaced target that remains keeps its old bytes and Core removes its temporary copy");
        check(nativeOld, "NTFS: a displaced target that remains keeps its old bytes and the governor removes its temporary copy");
        check(coreFirstSave,
            "NTFS: Core: A refused first save leaves no temporary copy and a same-path retry publishes");
        check(nativeFirstSave,
            "NTFS: Governor: A refused first save leaves no temporary copy and a same-path retry publishes");
    }

    private static bool DisplacedFailure(string directory, string writer, int error,
        Func<string, ProcessStartInfo> start, Func<string, bool> retry, bool retiresTemporary)
    {
        var folder = Directory.CreateDirectory(Path.Combine(directory,
            "displaced-" + writer + "-" + error)).FullName;
        var path = Path.Combine(folder, "state.json");
        var old = Encoding.UTF8.GetBytes("{\"generation\":1,\"check\":1}");
        Seed(path, Encoding.UTF8.GetString(old));
        try
        {
            var process = start(path);
            process.Environment["ROO_INDUSTRIES_TEST_SINGLE_WRITE"] = "1";
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_DISPLACE"] = path;
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_MODE"] = "target-missing";
            var trace = Cut(process, 0, "displaced " + error);
            var temporary = Directory.GetFiles(folder, "*.tmp").SingleOrDefault();
            var preserved = trace.Cut == "both renames refused" && Threw(trace.Ended) && Directory.Exists(path)
                && !File.Exists(path) && File.Exists(path + ".displaced")
                && File.ReadAllBytes(path + ".displaced").SequenceEqual(old)
                && temporary is not null && Outcome(temporary) == "new";
            if (!preserved) return false;
            Directory.Delete(path);
            var retried = retry(path);
            var remaining = Directory.GetFiles(folder, "*.tmp");
            var clean = retried && Outcome(path) == "new" && (retiresTemporary
                ? remaining.Length == 0
                : remaining.All(file => String.Equals(file, temporary, StringComparison.OrdinalIgnoreCase)));
            if (temporary is not null && File.Exists(temporary)) File.Delete(temporary);
            return clean;
        }
        finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }

    private static bool TargetPresent(string directory, string writer, Func<string, ProcessStartInfo> start)
    {
        var folder = Directory.CreateDirectory(Path.Combine(directory, "displaced-present-" + writer)).FullName;
        var path = Path.Combine(folder, "state.json");
        var old = Encoding.UTF8.GetBytes("{\"generation\":1,\"check\":1}");
        Seed(path, Encoding.UTF8.GetString(old));
        try
        {
            var process = start(path);
            process.Environment["ROO_INDUSTRIES_TEST_SINGLE_WRITE"] = "1";
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_DISPLACE"] = path;
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_MODE"] = "target-present";
            var trace = Cut(process, 0, "displaced 87");
            return trace.Cut == "both renames refused" && Threw(trace.Ended, Displaced) && File.Exists(path)
                && File.ReadAllBytes(path).SequenceEqual(old)
                && !File.Exists(path + ".displaced") && !Directory.GetFiles(folder, "*.tmp").Any();
        }
        finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }

    private static bool RefusedFirstSave(string directory, string writer,
        Func<string, ProcessStartInfo> start, Func<string, bool> retry)
    {
        var folder = Directory.CreateDirectory(Path.Combine(directory, "first-save-" + writer)).FullName;
        var path = Path.Combine(folder, "state.json");
        try
        {
            var process = start(path);
            process.Environment["ROO_INDUSTRIES_TEST_SINGLE_WRITE"] = "1";
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_DISPLACE"] = path;
            process.Environment["ROO_INDUSTRIES_TEST_REPLACE_MODE"] = "first-save";
            var clock = Stopwatch.StartNew();
            var trace = Cut(process, 0, "refused first save");
            var refused = trace.Cut == "both renames refused" && Threw(trace.Ended, FirstSaveRefused) && clock.Elapsed >= TimeSpan.FromSeconds(5) && !File.Exists(path)
                && !File.Exists(path + ".displaced") && !Directory.GetFiles(folder, "*.tmp").Any();
            if (!refused) return false;
            return retry(path) && Outcome(path) == "new" && !Directory.GetFiles(folder, "*.tmp").Any();
        }
        finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }

    private static bool Threw(string? ended, string expected = "") =>
        ended is not null && ended.StartsWith("threw ", StringComparison.Ordinal) && ended.Contains(expected, StringComparison.Ordinal);

    private static ProcessStartInfo GovernorSingleWriter(string shell, string governor,
        string method, string path)
    {
        var setup = "$w=[Reflection.Assembly]::LoadFrom(" + RooIndustriesPowerShellText.Literal(governor)
            + ")." + method;
        var write = "$null=$w.Invoke($null,@(@{generation=2;check=2},"
            + RooIndustriesPowerShellText.Literal(path) + "))";
        return SingleScript(shell, setup, write);
    }

    private static ProcessStartInfo SingleScript(string shell, string setup, string write)
    {
        var text = "$ErrorActionPreference='Stop'\n" + setup
            + "\n[Console]::Out.WriteLine('ready '+[AppDomain]::GetCurrentThreadId())"
            + "\n$null=[Console]::In.ReadLine()\ntry{" + write
            + "\n[Console]::Out.WriteLine('done')}catch{$m=@();for($e=$_.Exception;$e;$e=$e.InnerException){$m+=$e.Message}"
            + "\n[Console]::Out.WriteLine('threw '+(($m -join ' | ') -replace '\\r?\\n',' '))}\n$null=[Console]::In.ReadLine()";
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(text));
        return new ProcessStartInfo(shell)
        {
            ArgumentList = { "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded },
        };
    }

    private static string BuildHookedGovernor(string scripts, string local)
    {
        var root = Path.GetFullPath(Path.Combine(scripts, "..", ".."));
        var output = Path.Combine(local, "hooked-governor", "RooIndustriesProcessGovernor.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(output)!);
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        var compiler = Path.Combine(windows, @"Microsoft.NET\Framework64\v4.0.30319\csc.exe");
        if (!File.Exists(compiler)) compiler = Path.Combine(windows, @"Microsoft.NET\Framework\v4.0.30319\csc.exe");
        var publication = Path.Combine(root, "backend", "native", "Storage", "RooIndustriesPublication.cs");
        var testPublication = Path.Combine(local, "hooked-governor", "RooIndustriesPublication.cs");
        var source = File.ReadAllText(publication);
        File.WriteAllText(testPublication, "#undef GOVERNOR_TEST_HOOKS" + Environment.NewLine + source,
            new UTF8Encoding(false));
        var start = new ProcessStartInfo(compiler)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var argument in new[]
        {
            "/nologo", "/optimize+", "/target:exe", "/platform:x64", "/define:GOVERNOR_TEST_HOOKS",
            "/reference:System.Web.Extensions.dll", "/out:" + output,
            Path.Combine(root, "backend", "native", "ProcessGovernor", "RooIndustriesProcessGovernor.cs"),
            Path.Combine(root, "backend", "native", "Optimizer.Core", "ClaimSnapshot.cs"), testPublication,
        }) start.ArgumentList.Add(argument);
        using var process = Process.Start(start) ?? throw new InvalidOperationException("The governor fixture compiler did not start.");
        if (!process.WaitForExit(RooIndustriesJobChild.ChildDeadline))
            throw new TimeoutException("The governor fixture compiler did not exit within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s (" + RooIndustriesJobChild.Ended(process) + ").");
        if (process.ExitCode != 0 || !File.Exists(output))
            throw new InvalidOperationException("The governor fixture did not compile with its test hook.");
        return output;
    }

    private static void Seed(string path, string text)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text);
    }

    private static void RemoveFixtureFile(string? path, byte[] expected)
    {
        if (path is not null && File.Exists(path)
            && File.ReadAllBytes(path).SequenceEqual(expected)) File.Delete(path);
    }

    private static string SetupMoveTemporary(string path) => Path.Combine(Path.GetDirectoryName(path)!, SetupMoveName);

    private static void CheckCutTemporary(Action<bool, string> check, string directory, string label, string name,
        int at, string path, string? temporary, bool links, bool killed)
    {
        var row = Path.GetDirectoryName(path)!;
        var files = Directory.Exists(row)
            ? Directory.GetFiles(row, "*.tmp", SearchOption.AllDirectories)
            : Array.Empty<string>();
        if (files.Length == 0) return;
        bool linkGated = name is "C#" or "PowerShell" or "governor"
            or "pointer and manifest" or "harness" or "setup full";
        bool mayRemain = killed && (name == "setup fallback" || linkGated && !links);
        bool setupName = System.Text.RegularExpressions.Regex.IsMatch(
            Path.GetFileName(temporary ?? ""), "^[0-9]+\\.tmp$");
        bool productName = System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(temporary ?? ""),
            "^[A-F0-9]{16}\\.[0-9a-f]{8}\\.tmp$");
        bool exact = files.Length == 1 && temporary is not null
            && string.Equals(Path.GetFullPath(files[0]), Path.GetFullPath(temporary),
                StringComparison.OrdinalIgnoreCase)
            && string.Equals(Path.GetDirectoryName(Path.GetFullPath(temporary)), Path.GetFullPath(row),
                StringComparison.OrdinalIgnoreCase)
            && (name == "setup fallback" ? setupName : productName);
        if (mayRemain && exact)
        {
            var relative = Path.GetRelativePath(directory, files[0]);
            Console.WriteLine($"KNOWN LIMIT {label} {name} cut {at}: {files.Length} file(s): {relative}");
            return;
        }
        check(false, $"{label} {name} cut {at}: only its exact non-delete-on-close temporary may remain");
        foreach (var file in files)
            Console.WriteLine("Unexpected cut temporary: " + Path.GetRelativePath(directory, file));
    }

    private static ProcessStartInfo Script(string shell, string setup, string write)
    {
        var text = "$ErrorActionPreference='Stop'\n" + setup + "\n$n=1;" + write
            + "\n[Console]::Out.WriteLine('ready '+[AppDomain]::GetCurrentThreadId())\n$null=[Console]::In.ReadLine()\n$n=2;" + write
            + "\n[Console]::Out.WriteLine('done')\n$null=[Console]::In.ReadLine()";
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(text));
        return new ProcessStartInfo(shell) { ArgumentList = { "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded } };
    }


    private static string Saved(string name, string path) => Outcome(path, name is "setup fallback" or "setup full");

    private static (int Exit, string Printed) Suspend(string shell, string setup, string app, string folder, string state)
    {
        var info = new ProcessStartInfo(shell) { WorkingDirectory = folder, UseShellExecute = false, RedirectStandardOutput = true };
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", setup, "-Action", "Suspend", "-AppRoot", app, "-StatePath", state })
            info.ArgumentList.Add(argument);
        using var run = RooIndustriesJobChild.Start(info);
        run.Finish(RooIndustriesJobChild.ChildDeadline, "Setup Suspend");
        var printed = run.Output;
        return (run.ExitCode, printed.Trim().Split('\n')[^1]);
    }

    private static string Outcome(string path, bool setup = false)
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
                if (root.GetArrayLength() == 0) return setup ? "new" : "unreadable";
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

    private static (List<string> Labels, string Cut, string? Planted, string? Temporary, string? Ended) Cut(
        ProcessStartInfo start, int at, string mode = "")
    {
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        using var child = Process.Start(start) ?? throw new InvalidOperationException("The writer did not start.");
        var attached = false;
        Exception? failure = null;
        try
        {
            var ready = RooIndustriesJobChild.Line(child, "The writer", "ready ");
            var writer = int.Parse(ready[6..]);
            var done = new ManualResetEventSlim();
            string? ended = null;
            var output = child.StandardOutput;
            new Thread(() =>
            {
                try
                {
                    while (output.ReadLine() is { } line)
                        if (line == "done" || line.StartsWith("threw ", StringComparison.Ordinal)) { ended = line; done.Set(); }
                }
                catch (Exception error) when (error is ObjectDisposedException or IOException) { }
            }) { IsBackground = true }.Start();
            if (!DebugActiveProcess(child.Id)) throw new Win32Exception();
            attached = true;
            var (labels, cut, planted, temporary) = Trace(child, writer, done, at, mode);
            return (labels, cut, planted, temporary, done.IsSet ? ended : null);
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            try
            {
                if (!child.HasExited)
                {
                    if (attached) DebugActiveProcessStop(child.Id);
                    child.Kill();
                }
                if (!child.WaitForExit(TimeSpan.FromSeconds(30))) throw new TimeoutException("The writer was still running 30 s after it was ended (pid " + child.Id + ").");

            }
            catch (Exception error) when (failure is not null) { throw new AggregateException("The writer cut check failed and its cleanup was not complete.", failure, error); }
        }
    }

    private static (List<string> Labels, string Cut, string? Planted, string? Temporary) Trace(
        Process child, int writer, ManualResetEventSlim done, int at, string mode)
    {
        var ntdll = NativeLibrary.Load("ntdll.dll");
        var calls = mode is "" or "plant" ? Calls.Append("NtCreateFile")
            : Calls.Concat(["NtCreateFile", "NtOpenFile"]).Concat(mode == "before" ? ["NtCreateUserProcess"] : []);
        var (refused, skip) = (false, false);
        var traps = calls.ToDictionary(call => (long)NativeLibrary.GetExport(ntdll, call), call => (Name: call, Original: (byte)0));
        string? planted = null, temporary = null;
        var (wrote, raced, returning, returnOriginal) = (false, "never raced", 0L, (byte)0);
        var forcedRenames = 0;
        void Swap()
        {
            if (planted is not null) return;
            var prefix = refused ? "rename refused, " : "";
            try { File.Move(temporary!, temporary + ".aside"); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                raced = prefix + (error.HResult == unchecked((int)0x80070020) ? "swap blocked by the writer's open file" : "swap failed: " + error.Message.Trim());
                return;
            }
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
                if (done.IsSet && !killed)
                {
                    if (mode == "after" && labels.Contains("link") && temporary != null && !File.Exists(temporary))
                    {
                        using var replacement = File.Open(temporary, FileMode.CreateNew, FileAccess.Write);
                        replacement.Write(Planted);
                        (planted, raced) = (temporary, "planted after the link closed");
                    }
                    killed = true;
                    TerminateProcess(child.Handle, 1);
                }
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
                    return (labels, mode is "" or "plant" ? cut : raced, planted, temporary);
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
                            else if (mine && !killed && !finished && (trap.Name != "NtSetInformationFile" || InfoClass(child.Handle, Marshal.ReadInt64(context, 0x98)) != FilePosition))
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
                                var infoClass = InfoClass(child.Handle, stack);
                                var displaced = mode.StartsWith("displaced ", StringComparison.Ordinal);
                                var firstSave = mode == "refused first save";
                                var displacedRefusal = displaced && forcedRenames < 2
                                    && labels[^1] == "rename" && (infoClass == 65 || infoClass == 10);
                                var firstSaveRefusal = firstSave && forcedRenames < 2
                                    && labels[^1] == "rename" && (infoClass == 65 || infoClass == 10);
                                var refusal = (mode.StartsWith("extended") && labels[^1] == "rename"
                                    && raced == "never raced" && infoClass == 65) || displacedRefusal
                                    || firstSaveRefusal;
                                var linkFailure = (mode.StartsWith("link") || mode == "disposition refused"
                                    || displaced && forcedRenames == 0 || firstSave) && labels[^1] == "link";
                                var dispositionFailure = mode == "disposition refused" && infoClass == 64;
                                if (linkFailure || refusal || dispositionFailure || mode == "without the rename"
                                    && labels[^1] == "rename" && planted is null)
                                {
                                    var back = new byte[8];
                                    if (!ReadProcessMemory(child.Handle, (IntPtr)stack, back, 8, out _)) throw new Win32Exception();
                                    Marshal.WriteInt64(context, 0xF8, BitConverter.ToInt64(back));
                                    Marshal.WriteInt64(context, 0x98, stack + 8);
                                    var rejection = dispositionFailure ? 0xC000000D
                                        : linkFailure ? (displaced || firstSave || mode.EndsWith(" 50") ? 0xC00000BB
                                            : mode.EndsWith(" 87") ? 0xC000000D : 0xC0000010)
                                        : mode.EndsWith(" 50") ? 0xC00000BB
                                        : mode.EndsWith(" 1") ? 0xC0000010 : 0xC000000D;
                                    Marshal.WriteInt64(context, 0x78, rejection);
                                    if (!SetThreadContext(handle, context)) throw new Win32Exception();
                                    refused = !refusal && !linkFailure && !dispositionFailure;
                                    if (displacedRefusal || firstSaveRefusal)
                                    {
                                        forcedRenames++;
                                        raced = forcedRenames == 2
                                            ? "both renames refused" : "extended rename refused";
                                    }
                                    else raced = dispositionFailure ? "FileDispositionInfoEx refused"
                                        : linkFailure ? "link refused"
                                        : refusal ? "extended rename refused" : "rename refused";
                                    skip = true;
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
        return InfoClass(process, stack) switch
        {
            4 => "set-times",
            10 or 65 => "rename",
            72 => "link",
            13 or 64 => "delete",
            var other => "set-info-" + other,
        };
    }

    private static int InfoClass(IntPtr process, long stack)
    {
        var kind = new byte[4];
        if (!ReadProcessMemory(process, (IntPtr)(stack + 0x28), kind, 4, out _)) throw new Win32Exception();
        return BitConverter.ToInt32(kind);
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
