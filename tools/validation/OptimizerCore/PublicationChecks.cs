#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

static class PublicationChecks
{
    public static void Child(string root, string role)
    {
        void Step(string phase)
        {
            Console.WriteLine(phase);
            if (Console.ReadLine() != "go") throw new IOException("The publication check stopped.");
        }

        var source = Path.Combine(root, "source");
        var file = Directory.Exists(Path.Combine(source, "operations"))
            ? Path.Combine(source, "operations", "state.json") : Path.Combine(source, "state.json");
        if (role == "copy")
        {
            var reported = false;
            PolicyRootSecurity.Progress += value =>
            {
                if (reported || value.Phase != "waiting") return;
                reported = true;
                Console.WriteLine("waiting");
            };
            PolicyRootSecurity.CopyForTest(source, Path.Combine(root, "copy"), Step);
        }
        else
        {
            OperationFiles.Writing = (_, _) => Step("ready");
            Publication.Step = Step;
            OperationFiles.WriteBytes(file, "new"u8.ToArray());
            Step("saved");
        }
    }

    private sealed class ChildProcess(string root, string role) : IDisposable
    {
        private readonly Process child = Process.Start(new ProcessStartInfo(Environment.ProcessPath!)
        {
            UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true,
            ArgumentList = { "--publication-child", root, role }
        })!;

        public void Expect(string phase) => RooIndustriesJobChild.Line(child, role, phase);

        public void Go() => child.StandardInput.WriteLine("go");

        public void Finish(bool kill)
        {
            if (kill) child.Kill();
            else Go();
            if (!child.WaitForExit(kill ? 10000 : RooIndustriesJobChild.ChildDeadline) || (child.ExitCode == 0) == kill)
                throw new IOException($"Unexpected {role} exit at publication ({RooIndustriesJobChild.Ended(child)}).");
        }

        public void Dispose()
        {
            if (!child.HasExited)
            {
                child.Kill();
                if (!child.WaitForExit(5000)) throw new TimeoutException(role + " did not exit (" + RooIndustriesJobChild.Ended(child) + ").");

            }
            child.Dispose();
        }
    }

    public static void Run(Action<bool, string> check, string folder, string label)
    {
        Publication.Record(folder, Publication.Classify(folder));
        using var outer = Publication.Open(Publication.Marker(folder));
        if (!outer.WaitOne(5000)) throw new TimeoutException("Could not hold the lock above the copy root.");
        try { Orders(check, folder, label); }
        finally { outer.ReleaseMutex(); }
    }

    private static void Orders(Action<bool, string> check, string folder, string label)
    {
        var failures = 0;
        string[] save = Publication.SupportsLinks(Path.Combine(folder, "state.json"))
            ? ["locked", "linked", "closed", "saved"] : ["ready", "saved"];
        foreach (var nested in new[] { false, true })
        foreach (var first in new[] { "save", "copy" })
        {
            string[] steps = first == "save" ? save : ["acquired", "copied", "released"];
            foreach (var cut in steps.Append("none"))
            {
                try
                {
                    ReplaceRaceChecks.InFolder(folder, "publication", root => Order(root, first, steps, save, cut, nested));
                    Console.WriteLine($"{label} child={nested} {first} first, kill at {cut}: whole file, one link");
                }
                catch (Exception error)
                {
                    failures++;
                    Console.WriteLine($"{label} child={nested} {first} first, kill at {cut}: {error.GetType().Name}");
                }
            }
        }
        check(failures == 0, $"{label} publication and data folder copy failures: {failures}");
    }

    private static void Order(string root, string first, string[] steps, string[] save, string cut, bool nested)
    {
        var source = Directory.CreateDirectory(Path.Combine(root, "source")).FullName;
        var copy = Directory.CreateDirectory(Path.Combine(root, "copy")).FullName;
        Publication.Record(source, Publication.Classify(source));
        var relative = nested ? Path.Combine("operations", "state.json") : "state.json";
        var path = Path.Combine(source, relative);
        var destination = Path.Combine(copy, relative);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, "old");
        using var leader = new ChildProcess(root, first);
        if (first == "save" && steps[0] != "ready") { leader.Expect("ready"); leader.Go(); }
        leader.Expect(steps[0]);
        using var follower = new ChildProcess(root, first == "save" ? "copy" : "save");
        if (first == "copy") { follower.Expect("waiting"); follower.Go(); }
        foreach (var phase in steps)
        {
            if (phase != steps[0]) leader.Expect(phase);
            if (phase == "linked")
            {
                using var file = NativeFiles.OpenFile(path);
                if (NativeFiles.Info(file).Links != 2) throw new IOException("The writer missed its live link.");
            }
            if (first == "save" && phase == (cut == "locked" || save[0] == "ready" ? save[0] : "linked")) follower.Expect("waiting");
            if (phase == cut || phase == steps[^1]) break;
            leader.Go();
        }
        string[] remaining = cut == "ready" ? [OperationFiles.Temporaries(path).Single()] : [];
        leader.Finish(cut != "none");
        if (first == "save")
        {
            follower.Expect("acquired");
            Holding(source, "copy");
            follower.Go();
            follower.Expect("copied");
            follower.Go();
            follower.Expect("released");
        }
        else
        {
            if (save[0] != "ready") { follower.Expect("ready"); follower.Go(); }
            foreach (var phase in save.SkipLast(1))
            {
                follower.Expect(phase);
                if (phase == save[0]) Holding(source, "save");
                follower.Go();
            }
            follower.Expect("saved");
        }
        follower.Finish(false);
        using var handle = NativeFiles.OpenFile(path);
        var expected = cut == save[0] ? "old" : "new";
        if (NativeFiles.Info(handle).Links != 1 || File.ReadAllText(path) != expected
            || !Directory.EnumerateFiles(source, "*.tmp", SearchOption.AllDirectories).SequenceEqual(remaining)
            || Directory.EnumerateFiles(copy, "*.tmp", SearchOption.AllDirectories).Any())
            throw new IOException("The published generation or its link count changed.");
        if (cut != "acquired" && File.ReadAllText(destination) != (first == "save" ? expected : "old"))
            throw new IOException("The copy did not match the generation held by the folder.");
    }

    private static void Holding(string source, string role)
    {
        using var gate = Publication.Open(Publication.Marker(source));
        bool free;
        try { free = gate.WaitOne(0); }
        catch (AbandonedMutexException) { free = true; }
        if (!free) return;
        gate.ReleaseMutex();
        throw new IOException($"The {role} reported holding the folder lock, but nobody held it.");
    }
}
#endif
