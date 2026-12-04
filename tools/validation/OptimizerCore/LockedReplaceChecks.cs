using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using RooIndustries.Optimizer;

static class LockedReplaceChecks
{
    private const int SharingViolation = unchecked((int)0x80070020);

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
        }
        finally
        {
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
        var tick = TimeSpan.FromMilliseconds(25);
        var outcomes = new[] { "saved", "held", "held again", "denied", "disk full" };
        var jumps = new[] { tick, RooIndustriesFileReplace.Bound, RooIndustriesFileReplace.Bound + tick };
        var wrong = new List<string>();
        var orders = 0;
        for (var length = 1; length <= 4; length++)
        {
            foreach (var script in Sequences(outcomes.Length, length))
            foreach (var steps in Sequences(jumps.Length, length))
            {
                orders++;
                var errors = script.Select(index => outcomes[index] switch
                {
                    "held" => new IOException("held", SharingViolation),
                    "held again" => new IOException("held again", SharingViolation),
                    "denied" => new UnauthorizedAccessException("denied"),
                    "disk full" => new IOException("disk full", unchecked((int)0x80070070)),
                    _ => (Exception?)null,
                }).ToArray();
                var expected = Model(errors, steps.Select(index => jumps[index]).ToArray(), out var expectedTries, out var expectedSleeps);
                var now = TimeSpan.Zero;
                var tries = 0;
                var sleeps = 0;
                Exception? actual = null;
                try
                {
                    RooIndustriesFileReplace.Run(() =>
                    {
                        if (tries == errors.Length) { tries++; throw new TimeoutException("asked again"); }
                        var outcome = errors[tries++];
                        if (outcome is not null) throw outcome;
                    }, () => now, milliseconds =>
                    {
                        if (milliseconds != 25 || sleeps >= steps.Length) throw new InvalidOperationException("slept " + milliseconds);
                        now += jumps[steps[sleeps++]];
                    });
                }
                catch (Exception failure) { actual = failure; }
                var same = expected is null ? actual is null : expected is TimeoutException ? actual is TimeoutException : ReferenceEquals(expected, actual);
                if (!same || tries != expectedTries || sleeps != expectedSleeps)
                    wrong.Add(string.Join(",", script.Select(index => outcomes[index])) + " / " + string.Join(",", steps) + ": " + (actual?.Message ?? "saved") + " after " + tries);
            }
        }
        Console.WriteLine($"Every order of a held save: {orders} orders, {wrong.Count} wrong. {string.Join("; ", wrong.Take(5))}");
        check(wrong.Count == 0, "A save retries only another program's hold, only within about 2 s, and otherwise surfaces the latest error unchanged, in every order");
    }

    private static Exception? Model(Exception?[] errors, TimeSpan[] jumps, out int tries, out int sleeps)
    {
        var now = TimeSpan.Zero;
        tries = 0;
        sleeps = 0;
        while (true)
        {
            if (tries == errors.Length) { tries++; return new TimeoutException(); }
            var error = errors[tries++];
            if (error is null) return null;
            if (error.HResult != SharingViolation || now >= RooIndustriesFileReplace.Bound) return error;
            now += jumps[sleeps++];
        }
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
