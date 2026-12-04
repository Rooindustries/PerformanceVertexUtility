using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using RooIndustries.Optimizer;

static class LockedReplaceChecks
{
    private const int SharingViolation = unchecked((int)0x80070020);
    private const int NotSupported = 50;
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan Tick = TimeSpan.FromMilliseconds(25);

    private enum Step { Saved, SavedLate, Held, HeldAgain, HeldLate, Denied, DeniedLate, Unsupported, UnsupportedLate, CheckedLate, Swapped, SwappedLate }

    private readonly record struct Result(string Outcome, int Attempts, int Sleeps);

    private sealed class NapsUsedUp : Exception;

    private sealed class AskedAgain : Exception;

    public static void Holder(string path, int milliseconds)
    {
        using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        {
            Console.WriteLine("held");
            Thread.Sleep(milliseconds);
        }
    }

    public static void Run(Action<bool, string> check)
    {
        Orders(check);
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-locked-replace-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "state.json");
        FileStream? kept = null;
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.WriteBytes(path, Bytes(1));

            var (error, elapsed) = WriteWhileHeld(path, 2, 700);
            Console.WriteLine($"Save under a 700 ms hold: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is null && File.ReadAllBytes(path).SequenceEqual(Bytes(2)) && elapsed >= TimeSpan.FromMilliseconds(500) && !OperationFiles.Temporaries(path).Any(),
                "A save waits out another program's brief hold on the file and then replaces it: " + error?.Message);

            (error, elapsed) = WriteWhileHeld(path, 3, 5000);
            Console.WriteLine($"Save under a 5 s hold, worst case: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            var expected = Marshal.GetExceptionForHR(SharingViolation)!;
            check(error is not null && error.GetType() == expected.GetType() && error.HResult == SharingViolation && error.Message == expected.Message
                && elapsed >= TimeSpan.FromSeconds(1.9) && elapsed < TimeSpan.FromSeconds(3),
                $"A hold past about 2 s fails the save with the same error as before ({elapsed.TotalMilliseconds:F0} ms): " + error?.Message);
            check(File.ReadAllBytes(path).SequenceEqual(Bytes(2)) && !OperationFiles.Temporaries(path).Any(),
                "A save refused by a long hold leaves the saved file whole and removes its temporary file");

            File.SetAttributes(path, FileAttributes.ReadOnly);
            var clock = Stopwatch.StartNew();
            Exception? denied = null;
            try { OperationFiles.WriteBytes(path, Bytes(4)); } catch (Exception failure) { denied = failure; }
            clock.Stop();
            File.SetAttributes(path, FileAttributes.Normal);
            check(denied is UnauthorizedAccessException && clock.Elapsed < TimeSpan.FromMilliseconds(500) && File.ReadAllBytes(path).SequenceEqual(Bytes(2)),
                $"Access denied fails the save at once, never retried ({clock.ElapsedMilliseconds} ms): " + denied?.Message);

#if GOVERNOR_TEST_HOOKS
            OperationFiles.RenameRefusal = () => NotSupported;
            var calls = 0;
            OperationFiles.Replacing = name =>
            {
                if (++calls != 2) return;
                File.Delete(name);
                File.WriteAllBytes(name, Bytes(99));
            };
            (error, _) = WriteWhileHeld(path, 5, 700);
            check(error is IOException && error.Message.StartsWith("Another program replaced the temporary file", StringComparison.Ordinal) && File.ReadAllBytes(path).SequenceEqual(Bytes(2)),
                "A save whose temporary file another program swaps between retries publishes nothing: " + error?.Message);
            OperationFiles.RenameRefusal = null;
            OperationFiles.Replacing = null;
            foreach (var left in OperationFiles.Temporaries(path)) File.Delete(left);
            OperationFiles.WriteBytes(path, Bytes(2));

            Stopwatch? started = null;
            OperationFiles.RenameRefusal = () => (started ??= Stopwatch.StartNew()).Elapsed < TimeSpan.FromSeconds(1.5) ? 32 : NotSupported;
            (error, elapsed) = WriteWhileHeld(path, 6, 5000);
            Console.WriteLine($"Save refused in both stages: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is not null && error.HResult == SharingViolation && elapsed >= TimeSpan.FromSeconds(1.9) && elapsed < TimeSpan.FromSeconds(2.6) && File.ReadAllBytes(path).SequenceEqual(Bytes(2)),
                $"A save refused first by the handle rename and then by the path replace still stops at one 2 s deadline ({elapsed.TotalMilliseconds:F0} ms): " + error?.Message);

            OperationFiles.RenameRefusal = () =>
            {
                Thread.Sleep(1050);
                return NotSupported;
            };
            var unchanged = File.ReadAllBytes(path);
            var slow = Stopwatch.StartNew();
            error = null;
            try { OperationFiles.WriteBytes(path, Bytes(14)); } catch (Exception failure) { error = failure; }
            Console.WriteLine($"Save whose handle renames answer slowly: {slow.ElapsedMilliseconds} ms {error?.Message}");
            check(error is TimeoutException && File.ReadAllBytes(path).SequenceEqual(unchanged) && !OperationFiles.Temporaries(path).Any(),
                "A save whose handle renames use up its 2 s starts no path replace after the deadline: " + error?.Message);

            OperationFiles.RenameRefusal = () => NotSupported;
            var checks = 0;
            OperationFiles.Replacing = name =>
            {
                if (++checks == 2) Thread.Sleep(2100);
            };
            unchanged = File.ReadAllBytes(path);
            (error, elapsed) = WriteWhileHeld(path, 15, 700);
            Console.WriteLine($"Save whose ownership check ends past the deadline: {elapsed.TotalMilliseconds:F0} ms {error?.Message}");
            check(error is not null && error.HResult == SharingViolation && File.ReadAllBytes(path).SequenceEqual(unchanged),
                "A save whose ownership check ends past the deadline starts no replace after it and reports the hold: " + error?.Message);

            checks = 0;
            OperationFiles.Replacing = name =>
            {
                if (++checks == 2) { Thread.Sleep(2100); throw new IOException("The late ownership check failed."); }
            };
            unchanged = File.ReadAllBytes(path);
            (error, _) = WriteWhileHeld(path, 16, 700);
            check(error is not null && error.HResult == SharingViolation && File.ReadAllBytes(path).SequenceEqual(unchanged),
                "An ownership check that fails past the deadline leaves the hold's error as the save's error: " + error?.Message);
            OperationFiles.Replacing = null;

            OperationFiles.RenameRefusal = null;
            OperationFiles.WriteBytes(path, Bytes(2));
            var refusal = new IOException("The save itself was refused.");
            OperationFiles.RenameRefusal = () => NotSupported;
            OperationFiles.Replacing = name =>
            {
                kept = new FileStream(name, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                throw refusal;
            };
            error = null;
            try { OperationFiles.WriteBytes(path, Bytes(7)); } catch (Exception failure) { error = failure; }
            check(ReferenceEquals(error, refusal) && File.ReadAllBytes(path).SequenceEqual(Bytes(2)),
                "A temporary file another program keeps open never replaces the save's own error: " + error?.Message);
#endif
        }
        finally
        {
#if GOVERNOR_TEST_HOOKS
            OperationFiles.RenameRefusal = null;
            OperationFiles.Replacing = null;
#endif
            kept?.Dispose();
            if (Directory.Exists(root))
            {
                foreach (var file in Directory.GetFiles(root)) File.SetAttributes(file, FileAttributes.Normal);
                Directory.Delete(root, true);
            }
        }
        check(!Directory.Exists(root), "The held save fixture removes its folder");
    }

    private static void Orders(Action<bool, string> check)
    {
        var jumps = new[] { Tick, TimeSpan.FromSeconds(1), Deadline };
        var steps = Enum.GetValues<Step>();
        var wrong = new List<string>();
        var orders = 0;
        for (var length = 1; length <= 4; length++)
        {
            foreach (var script in Sequences(steps.Length, length))
            foreach (var naps in Sequences(jumps.Length, length - 1))
            {
                var plan = script.Select(index => steps[index]).ToArray();
                var sleeps = naps.Select(index => jumps[index]).ToArray();
                if (Expect(plan, sleeps) is not Result expected) continue;
                orders++;
                var actual = Drive(plan, sleeps);
                if (actual != expected)
                    wrong.Add($"{string.Join(",", plan)} / {string.Join(",", sleeps.Select(nap => nap.TotalMilliseconds))}: {actual}, expected {expected}");
            }
        }
        Console.WriteLine($"Every order of a held save: {orders} orders, {wrong.Count} wrong. {string.Join("; ", wrong.Take(5))}");
        check(wrong.Count == 0, "A save retries only another program's hold, starts no attempt past one 2 s deadline across both stages, and reports the last error that came in time, in every order");
    }

    private static Result? Expect(Step[] plan, TimeSpan[] naps)
    {
        var now = TimeSpan.Zero;
        var fallback = false;
        int? lastHold = null;
        var slept = 0;
        var used = 0;
        string Late() => lastHold is int held ? $"error {held}" : "late";
        while (true)
        {
            if (fallback && used < plan.Length && plan[used] is Step.CheckedLate or Step.Swapped or Step.SwappedLate)
            {
                var check = plan[used];
                if (check is Step.CheckedLate or Step.SwappedLate) now += Deadline;
                if (check is Step.Swapped or Step.SwappedLate)
                    return new(now >= Deadline && lastHold is int inTime ? $"error {inTime}" : $"error {used}", used + 1, slept);
                used++;
            }
            if (now >= Deadline) return new(Late(), used, slept);
            if (used == plan.Length) return new("asked again", used + 1, slept);
            var attempt = used++;
            var step = plan[attempt];
            if (step is Step.CheckedLate or Step.Swapped or Step.SwappedLate || step is Step.Unsupported or Step.UnsupportedLate && fallback) return null;
            if (step is Step.SavedLate or Step.HeldLate or Step.DeniedLate or Step.UnsupportedLate) now += Deadline;
            var reported = now >= Deadline && lastHold is int lastInTime ? lastInTime : attempt;
            switch (step)
            {
                case Step.Saved or Step.SavedLate:
                    return new("saved", used, slept);
                case Step.Unsupported or Step.UnsupportedLate:
                    if (now >= Deadline) return new(Late(), used, slept);
                    fallback = true;
                    continue;
                case Step.Denied or Step.DeniedLate:
                    return new($"error {reported}", used, slept);
            }
            if (now >= Deadline) return new($"error {reported}", used, slept);
            lastHold = attempt;
            if (slept == naps.Length) return new("naps used up", used, slept);
            now += naps[slept++];
        }
    }

    private static Result Drive(Step[] plan, TimeSpan[] naps)
    {
        var now = TimeSpan.Zero;
        var used = 0;
        var slept = 0;
        var save = new RooIndustriesFileReplace(() => now, milliseconds =>
        {
            if (milliseconds != 25) throw new InvalidOperationException("slept " + milliseconds);
            if (slept == naps.Length) throw new NapsUsedUp();
            now += naps[slept++];
        });
        bool Attempt(bool fallback)
        {
            if (used == plan.Length) { used++; throw new AskedAgain(); }
            var index = used++;
            var step = plan[index];
            if (step is Step.SavedLate or Step.HeldLate or Step.DeniedLate or Step.UnsupportedLate) now += Deadline;
            return step switch
            {
                Step.Saved or Step.SavedLate => true,
                Step.Unsupported or Step.UnsupportedLate when !fallback => false,
                Step.Held or Step.HeldAgain or Step.HeldLate => throw new IOException($"error {index}", SharingViolation),
                Step.Denied or Step.DeniedLate => throw new UnauthorizedAccessException($"error {index}"),
                _ => throw new InvalidOperationException($"{step} reached attempt {index}"),
            };
        }
        try
        {
            var published = false;
            var legacy = false;
            save.Run(null, () => legacy = !(published = Attempt(false)));
            if (legacy) save.Run(null, () => { });
            if (!published)
                save.Run(() =>
                {
                    if (used == plan.Length || plan[used] is not (Step.CheckedLate or Step.Swapped or Step.SwappedLate)) return;
                    var check = plan[used];
                    if (check is Step.CheckedLate or Step.SwappedLate) now += Deadline;
                    if (check is Step.Swapped or Step.SwappedLate) throw new IOException($"error {used++}");
                    used++;
                }, () => Attempt(true));
            return new("saved", used, slept);
        }
        catch (NapsUsedUp) { return new("naps used up", used, slept); }
        catch (AskedAgain) { return new("asked again", used, slept); }
        catch (TimeoutException) { return new("late", used, slept); }
        catch (Exception failure) { return new(failure.Message, used, slept); }
    }

    private static IEnumerable<int[]> Sequences(int choices, int length)
    {
        var total = (int)Math.Pow(choices, length);
        for (var number = 0; number < total; number++)
        {
            var sequence = new int[length];
            for (int index = 0, rest = number; index < length; index++, rest /= choices) sequence[index] = rest % choices;
            yield return sequence;
        }
    }

    private static (Exception? Error, TimeSpan Elapsed) WriteWhileHeld(string path, int generation, int milliseconds)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath ?? throw new InvalidOperationException("No holder executable.")) { RedirectStandardOutput = true };
        start.ArgumentList.Add("--lock-holder");
        start.ArgumentList.Add(path);
        start.ArgumentList.Add(milliseconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
        using var holder = RooIndustriesJobChild.Start(start);
        if (holder.ReadLine(60000, "The lock holder") != "held") holder.Stop("The lock holder never held the file.");
        var clock = Stopwatch.StartNew();
        Exception? error = null;
        try { OperationFiles.WriteBytes(path, Bytes(generation)); } catch (Exception failure) { error = failure; }
        clock.Stop();
        holder.Finish(30000, "The lock holder");
        return (error, clock.Elapsed);
    }

    private static byte[] Bytes(int generation) => Encoding.UTF8.GetBytes("{\"generation\":" + generation + "}");
}
