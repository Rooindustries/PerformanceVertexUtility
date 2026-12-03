using System.Diagnostics;
using System.Text.Json;
using RooIndustries.Optimizer;

static class RefusedJournalChecks
{
    public static void Child(string action, int processId, string previewPath, string hash, string journalPath)
    {
        RooIndustriesFileReplace.WaitByDefault();
        var engine = new ProcessControlEngine(identity => identity.ProcessId != processId);
        Console.WriteLine("ready");
        try
        {
            if (action == "apply") engine.Apply(previewPath, hash, journalPath);
            else engine.Restore(journalPath);
            Console.WriteLine("done");
        }
        catch (Exception error) { Console.WriteLine("failed " + error.Message); }
    }

    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-refused-journal-" + Guid.NewGuid().ToString("N"));
        using var probe = Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "PING.EXE"), "-n 400 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true })
            ?? throw new InvalidOperationException("The refused journal fixture did not start.");
        try
        {
            probe.PriorityClass = ProcessPriorityClass.Normal;
            Directory.CreateDirectory(root);
            var previewPath = Path.Combine(root, "preview.json");
            var journalPath = Path.Combine(root, "journal.json");
            var engine = new ProcessControlEngine(identity => identity.ProcessId != probe.Id);
            var plan = engine.Preview(probe.Id, new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") });
            OperationFiles.Write(previewPath, plan);
            var hash = OperationFiles.HashFile(previewPath);
            OperationFiles.Write(journalPath, new ProcessControlJournal
            {
                SchemaVersion = 1, Preview = plan, PreviewPath = Path.GetFullPath(previewPath), ReviewHash = hash, Status = "applying", UpdatedAtUtc = DateTime.UtcNow,
                Changes = plan.Desired.Select(pair => new ControlChange { Name = pair.Key, Original = plan.Original[pair.Key].Require(), Desired = pair.Value, Status = "pending" }).ToList(),
            });
            string Status() => OperationFiles.Read<ProcessControlJournal>(journalPath).Changes.Single().Status;
            ProcessPriorityClass Priority() { probe.Refresh(); return probe.PriorityClass; }

            var refused = Engine("apply", probe.Id, previewPath, hash, journalPath, held: true);
            Console.WriteLine($"Apply under a held journal: {refused} status={Status()} priority={Priority()}");
            check(refused.StartsWith("failed Another program kept", StringComparison.Ordinal) && Status() == "pending" && Priority() == ProcessPriorityClass.Normal,
                "An apply whose journal save is refused fails with the real error and never saves that journal again, even once the hold ends: " + refused);
            var applied = Engine("apply", probe.Id, previewPath, hash, journalPath, held: false);
            check(applied == "done" && Status() == "applied" && Priority() == ProcessPriorityClass.BelowNormal, "The next apply reads the saved journal and finishes: " + applied);

            refused = Engine("restore", probe.Id, previewPath, hash, journalPath, held: true);
            Console.WriteLine($"Undo under a held journal: {refused} status={Status()} priority={Priority()}");
            check(refused.StartsWith("failed Another program kept", StringComparison.Ordinal) && Status() == "applied" && Priority() == ProcessPriorityClass.BelowNormal,
                "An undo whose journal save is refused fails with the real error and never saves that journal again, even once the hold ends: " + refused);
            var restored = Engine("restore", probe.Id, previewPath, hash, journalPath, held: false);
            check(restored == "done" && Status() == "restored" && Priority() == ProcessPriorityClass.Normal, "The next undo reads the saved journal and finishes: " + restored);
        }
        finally
        {
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "The refused journal fixture removes its process and files");
    }

    private static string Engine(string action, int processId, string previewPath, string hash, string journalPath, bool held)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath ?? throw new InvalidOperationException("No child executable.")) { RedirectStandardOutput = true, UseShellExecute = false };
        foreach (var argument in new[] { "--refused-journal", action, processId.ToString(System.Globalization.CultureInfo.InvariantCulture), previewPath, hash, journalPath })
            start.ArgumentList.Add(argument);
        using var hold = held ? new FileStream(journalPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite) : null;
        using var child = Process.Start(start) ?? throw new InvalidOperationException("The journal child did not start.");
        if (child.StandardOutput.ReadLine() != "ready") throw new InvalidOperationException("The journal child never started its engine.");
        if (hold is not null)
        {
            Thread.Sleep(3000);
            hold.Dispose();
        }
        var result = child.StandardOutput.ReadLine() ?? "no result";
        child.WaitForExit();
        return result;
    }
}
