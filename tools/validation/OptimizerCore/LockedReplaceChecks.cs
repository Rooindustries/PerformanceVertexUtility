using System.Diagnostics;
using System.Text;
using RooIndustries.Optimizer;

static class LockedReplaceChecks
{
    public static void Holder(string path, int milliseconds)
    {
        using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        {
            Console.WriteLine("held");
            Thread.Sleep(milliseconds);
        }
        Console.WriteLine("released");
    }

    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-locked-replace-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.WriteBytes(path, Bytes(1));

            var (error, elapsed) = WriteWhileHeld(path, 2, 1500, null);
            Console.WriteLine($"Locked replace by default: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is IOException { HResult: unchecked((int)0x80070020) } && !RooIndustriesFileReplace.Refused(error) && elapsed < TimeSpan.FromMilliseconds(500)
                && File.ReadAllBytes(path).SequenceEqual(Bytes(1)) && !OperationFiles.Temporaries(path).Any(),
                "A process that never asks to wait fails a save under another program's hold at once with the real error, as before: " + error?.Message);

            using (RooIndustriesFileReplace.FailAtOnce())
            {
                (error, _) = WriteWhileHeld(path, 2, 300, null);
                Exception? later = null;
                try { OperationFiles.WriteBytes(path, Bytes(3)); } catch (Exception failure) { later = failure; }
                check(error is IOException && later is null && File.ReadAllBytes(path).SequenceEqual(Bytes(3)),
                    "A loop that fails at once saves the same file again once the hold ends, so one refusal never blocks it for good: " + later?.Message);
            }
            OperationFiles.WriteBytes(path, Bytes(1));

            (error, elapsed) = WriteWhileHeld(path, 2, 700, RooIndustriesFileReplace.Wait);
            Console.WriteLine($"Locked replace, released after 700 ms: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is null && File.ReadAllBytes(path).SequenceEqual(Bytes(2)) && elapsed >= TimeSpan.FromMilliseconds(500) && !OperationFiles.Temporaries(path).Any(),
                "A save waits for another program's brief hold on the file and then replaces it: " + error?.Message);

            (error, elapsed) = WriteWhileHeld(path, 3, 5000, RooIndustriesFileReplace.Wait);
            Console.WriteLine($"Locked replace, held for 5 s: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is IOException { HResult: unchecked((int)0x80070020) } && error.Message.Contains("Another program kept " + path + " open", StringComparison.Ordinal)
                && error.InnerException is not null && elapsed >= TimeSpan.FromSeconds(1.9) && elapsed < TimeSpan.FromSeconds(4),
                "A hold past about 2 s fails the save with the real error and names the lock: " + error?.Message);
            check(File.ReadAllBytes(path).SequenceEqual(Bytes(2)) && !OperationFiles.Temporaries(path).Any(), "A save refused by a held lock leaves the saved file whole and no temporary file");

            Exception? again = null;
            var tries = 0;
            using (var holder = Hold(path, 700))
            using (RooIndustriesFileReplace.Defer())
            using (RooIndustriesFileReplace.Attempt())
            {
                try { OperationFiles.WriteBytes(path, Bytes(3)); } catch (RooIndustriesFileReplace.Deferred) { }
                holder.WaitForExit();
                try { RooIndustriesFileReplace.Run(path, () => tries++); } catch (Exception failure) { again = failure; }
            }
            check(again is RooIndustriesFileReplace.Deferred && tries == 0 && File.ReadAllBytes(path).SequenceEqual(Bytes(2)),
                $"Once a save is refused, the same attempt never saves that file again, even after the hold ends ({tries} saves): " + again?.Message);
            OperationFiles.WriteBytes(path, Bytes(2));

            Exception? terminal = null, fresh = null;
            var refusedAt = new Stopwatch();
            using (var holder = Hold(path, 300))
            {
                refusedAt.Start();
                using (RooIndustriesFileReplace.Defer())
                    try { OperationFiles.WriteBytes(path, Bytes(3)); } catch (RooIndustriesFileReplace.Deferred) { }
                holder.WaitForExit();
            }
            File.SetAttributes(path, FileAttributes.ReadOnly);
            using (RooIndustriesFileReplace.Wait())
                try { OperationFiles.WriteBytes(path, Bytes(3)); } catch (Exception failure) { terminal = failure; }
            File.SetAttributes(path, FileAttributes.Normal);
            var past = TimeSpan.FromSeconds(2.2) - refusedAt.Elapsed;
            if (past > TimeSpan.Zero) Thread.Sleep(past);
            using (var holder = Hold(path, 500))
            {
                using (RooIndustriesFileReplace.Wait())
                    try { OperationFiles.WriteBytes(path, Bytes(4)); } catch (Exception failure) { fresh = failure; }
                holder.WaitForExit();
            }
            check(terminal is UnauthorizedAccessException && fresh is null && File.ReadAllBytes(path).SequenceEqual(Bytes(4)),
                $"An error other than a hold ends the refused save, so a later save gets its own 2 s: {terminal?.GetType().Name} then {fresh?.Message}");
            OperationFiles.WriteBytes(path, Bytes(2));

            Exception? deferred = null;
            var clock = Stopwatch.StartNew();
            using (var holder = Hold(path, 1500))
            using (RooIndustriesFileReplace.Defer())
            {
                try { OperationFiles.WriteBytes(path, Bytes(4)); } catch (Exception failure) { deferred = failure; }
                clock.Stop();
                holder.WaitForExit();
            }
            Console.WriteLine($"Locked replace in a loop: {clock.ElapsedMilliseconds} ms {deferred?.Message}");
            check(deferred is RooIndustriesFileReplace.Deferred && clock.Elapsed < TimeSpan.FromSeconds(1) && File.ReadAllBytes(path).SequenceEqual(Bytes(2)) && !OperationFiles.Temporaries(path).Any(),
                "A loop's save under a held lock is handed back at once for its next pass instead of stalling the loop: " + deferred?.Message);
            using (RooIndustriesFileReplace.Defer()) OperationFiles.WriteBytes(path, Bytes(5));
            check(File.ReadAllBytes(path).SequenceEqual(Bytes(5)), "The loop's next pass saves once the lock is gone");

            var log = Path.Combine(root, "governor.log");
            File.WriteAllText(log, "new");
            File.WriteAllText(log + ".1", "old");
            clock.Restart();
            using (var rotation = Hold(log + ".1", 700))
            using (RooIndustriesFileReplace.Wait())
            {
                RooIndustriesFileReplace.Move(log, log + ".1");
                rotation.WaitForExit();
            }
            check(!File.Exists(log) && File.ReadAllText(log + ".1") == "new" && clock.Elapsed >= TimeSpan.FromMilliseconds(500),
                $"A log rotation waits for another program's brief hold on the older log ({clock.ElapsedMilliseconds} ms)");

            File.WriteAllText(log, "held source");
            Exception? source = null;
            clock.Restart();
            using (var holder = Hold(log, 1500))
            {
                try { RooIndustriesFileReplace.Move(log, log + ".1"); } catch (Exception failure) { source = failure; }
                clock.Stop();
                holder.WaitForExit();
            }
            check(source is IOException && source.Message.Contains(log, StringComparison.Ordinal) && clock.Elapsed < TimeSpan.FromMilliseconds(500),
                $"A move whose source another program holds fails at once and names the source ({clock.ElapsedMilliseconds} ms): {source?.Message}");

            File.WriteAllText(log, "newer");
            bool rotated;
            clock.Restart();
            using (var rotation = Hold(log + ".1", 1500))
            using (RooIndustriesFileReplace.Wait())
            {
                rotated = RooIndustriesFileReplace.Rotate(log, log + ".1");
                clock.Stop();
                rotation.WaitForExit();
            }
            check(!rotated && File.ReadAllText(log) == "newer" && File.ReadAllText(log + ".1") == "new" && clock.Elapsed < TimeSpan.FromMilliseconds(500),
                $"A log rotation never waits: under a hold it keeps writing the current log ({clock.ElapsedMilliseconds} ms)");

            var files = new[] { path, Path.Combine(root, "other.json"), Path.Combine(root, "third.json") };
            foreach (var file in files) OperationFiles.WriteBytes(file, Bytes(6));
            var holders = files.Select(file => Hold(file, 1500)).ToArray();
            var deferredFiles = 0;
            clock.Restart();
            using (RooIndustriesFileReplace.Defer())
                foreach (var file in files)
                    try { OperationFiles.WriteBytes(file, Bytes(7)); } catch (RooIndustriesFileReplace.Deferred) { deferredFiles++; }
            clock.Stop();
            var heldPass = clock.Elapsed;
            foreach (var holder in holders) { holder.WaitForExit(); holder.Dispose(); }
            clock.Restart();
            using (RooIndustriesFileReplace.Defer())
                foreach (var file in files) OperationFiles.WriteBytes(file, Bytes(7));
            var waited = heldPass - clock.Elapsed;
            check(deferredFiles == 3 && waited < TimeSpan.FromMilliseconds(220),
                $"One pass of a loop waits about 100 ms in all, however many of its files are held ({waited.TotalMilliseconds:F0} ms of waiting for 3 held files)");

            Exception? settled = null;
            var final = new Stopwatch();
            using (var holder = Hold(path, 3000))
            {
                using (RooIndustriesFileReplace.Defer())
                    try { OperationFiles.WriteBytes(path, Bytes(8)); } catch (RooIndustriesFileReplace.Deferred) { }
                Thread.Sleep(1000);
                final.Start();
                using (RooIndustriesFileReplace.Wait())
                    try { OperationFiles.WriteBytes(path, Bytes(8)); } catch (Exception failure) { settled = failure; }
                final.Stop();
                holder.WaitForExit();
            }
            check(settled is IOException && final.Elapsed < TimeSpan.FromMilliseconds(1500) && File.ReadAllBytes(path).SequenceEqual(Bytes(7)),
                $"The last save after a deferred pass keeps the first refusal's 2 s deadline instead of starting a new one ({final.ElapsedMilliseconds} ms): {settled?.Message}");
            OperationFiles.WriteBytes(path, Bytes(5));

            Exception? late = null;
            using (var holder = Hold(path, 2300))
            {
                using (RooIndustriesFileReplace.Defer())
                    try { OperationFiles.WriteBytes(path, Bytes(9)); } catch (RooIndustriesFileReplace.Deferred) { }
                holder.WaitForExit();
            }
            using (RooIndustriesFileReplace.Defer())
                try { OperationFiles.WriteBytes(path, Bytes(9)); } catch (Exception failure) { late = failure; }
            var expired = File.ReadAllBytes(path).SequenceEqual(Bytes(5));
            OperationFiles.WriteBytes(path, Bytes(10));
            check(late is IOException && late is not RooIndustriesFileReplace.Deferred && expired && File.ReadAllBytes(path).SequenceEqual(Bytes(10)),
                "A save whose 2 s ran out while the file was held fails even if the file is free by its next pass, and only a new save publishes: " + late?.Message);
            OperationFiles.WriteBytes(path, Bytes(5));

            var second = Path.Combine(root, "settings.json");
            OperationFiles.WriteBytes(second, Bytes(1));
            var writes = 0;
            Func<int, Func<string?>> queued = generation => () =>
            {
                Interlocked.Increment(ref writes);
                try { OperationFiles.WriteBytes(second, Bytes(generation)); return null; } catch (IOException failure) { return failure.Message; }
            };
            string? drained;
            clock.Restart();
            using (var holder = Hold(second, 5000))
            {
                RooIndustriesFileReplace.Later(second, queued(2));
                Thread.Sleep(1000);
                RooIndustriesFileReplace.Later(second, queued(3));
                drained = RooIndustriesFileReplace.Settle(second).Result;
                clock.Stop();
                holder.Kill();
                holder.WaitForExit();
            }
            check(drained is not null && drained.Contains("Another program kept", StringComparison.Ordinal) && clock.Elapsed < TimeSpan.FromSeconds(2.6) && writes == 2 && File.ReadAllBytes(second).SequenceEqual(Bytes(1)),
                $"Two changes queued for one held file share one 2 s from the first change, and settling reports the real error once ({clock.ElapsedMilliseconds} ms, {writes} writes): {drained}");

            clock.Restart();
            var idle = RooIndustriesFileReplace.Settle(Path.Combine(root, "untouched.json")).Result;
            clock.Stop();
            check(idle is null && clock.Elapsed < TimeSpan.FromMilliseconds(100), $"Settling a file with nothing queued returns at once ({clock.ElapsedMilliseconds} ms)");

            using (var holder = Hold(second, 400))
            {
                RooIndustriesFileReplace.Later(second, queued(4));
                drained = RooIndustriesFileReplace.Settle(second).Result;
                holder.WaitForExit();
            }
            check(drained is null && File.ReadAllBytes(second).SequenceEqual(Bytes(4)), "A queued change saves once a brief hold ends: " + drained);

            using (var holder = Hold(second, 5000))
            {
                RooIndustriesFileReplace.Later(second, queued(5));
                RooIndustriesFileReplace.Later(second, () =>
                {
                    holder.Kill();
                    holder.WaitForExit();
                    return queued(6)();
                });
                drained = RooIndustriesFileReplace.Settle(second).Result;
            }
            check(drained is not null && drained.Contains("Another program kept", StringComparison.Ordinal) && File.ReadAllBytes(second).SequenceEqual(Bytes(6)),
                "A queued change whose save failed is still reported when a later change saves before the settle ends: " + drained);

            Task<string?> during;
            using (var holder = Hold(second, 5000))
            {
                RooIndustriesFileReplace.Later(second, queued(7));
                var settling = RooIndustriesFileReplace.Settle(second);
                during = RooIndustriesFileReplace.Later(second, queued(8));
                drained = settling.Result;
                holder.Kill();
                holder.WaitForExit();
            }
            during.Wait();
            string? after;
            using (var holder = Hold(second, 700))
            {
                after = RooIndustriesFileReplace.Later(second, queued(9)).Result;
                holder.WaitForExit();
            }
            check(drained is not null && after is null && File.ReadAllBytes(second).SequenceEqual(Bytes(9)),
                "A change queued while a settle waits leaves later changes their own 2 s once both finish: " + after);

            File.SetAttributes(path, FileAttributes.ReadOnly);
            Exception? denied = null;
            clock.Restart();
            try { OperationFiles.WriteBytes(path, Bytes(6)); } catch (Exception failure) { denied = failure; }
            clock.Stop();
            File.SetAttributes(path, FileAttributes.Normal);
            check(denied is UnauthorizedAccessException && clock.Elapsed < TimeSpan.FromMilliseconds(500) && File.ReadAllBytes(path).SequenceEqual(Bytes(5)),
                $"Access denied is never retried ({clock.ElapsedMilliseconds} ms): " + denied?.Message);
        }
        finally { if (Directory.Exists(root)) { foreach (var file in Directory.GetFiles(root)) File.SetAttributes(file, FileAttributes.Normal); Directory.Delete(root, true); } }
        check(!Directory.Exists(root), "The locked replace fixture removes its directory");
    }

    private static (Exception? Error, TimeSpan Elapsed) WriteWhileHeld(string path, int generation, int milliseconds, Func<IDisposable>? mode)
    {
        using var holder = Hold(path, milliseconds);
        var clock = Stopwatch.StartNew();
        Exception? error = null;
        using (mode?.Invoke())
            try { OperationFiles.WriteBytes(path, Bytes(generation)); } catch (Exception failure) { error = failure; }
        clock.Stop();
        holder.WaitForExit();
        return (error, clock.Elapsed);
    }

    private static Process Hold(string path, int milliseconds)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath ?? throw new InvalidOperationException("No holder executable.")) { RedirectStandardOutput = true, UseShellExecute = false };
        start.ArgumentList.Add("--lock-holder");
        start.ArgumentList.Add(path);
        start.ArgumentList.Add(milliseconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
        var holder = Process.Start(start) ?? throw new InvalidOperationException("No lock holder started.");
        var held = holder.StandardOutput.ReadLineAsync();
        if (!held.Wait(TimeSpan.FromSeconds(60)) || held.Result != "held") { holder.Kill(); throw new InvalidOperationException("The lock holder never held the file."); }
        return holder;
    }

    private static byte[] Bytes(int generation) => Encoding.UTF8.GetBytes("{\"generation\":" + generation + "}");
}
