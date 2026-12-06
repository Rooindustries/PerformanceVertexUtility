#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using RooIndustries.Optimizer;

static class StartRaceChecks
{
    static readonly string[] Orders = ["before", "read", "lookup", "locked", "removing", "decided", "after"];

    public static void Run(Action<bool, string> check)
    {
        var id = DataRootHarness.Name("start-race");
        var data = Path.Combine(DataRootHarness.Local, id);
        var operations = Path.Combine(data, "operations");
        try
        {
            OperationsFolder.Ensure(operations);
            foreach (var order in Orders) Order(check, operations, order);
        }
        finally { DataRootHarness.Forget(data, operations); DataRootHarness.Delete(data); DataRootHarness.Sweep(id); }
    }

    static void Order(Action<bool, string> check, string operations, string order)
    {
        var root = Path.Combine(operations, "game-session-" + Guid.NewGuid().ToString("N"), "session");
        var task = ProtectedSessions.StartTaskName(root);
        var tasks = new[] { task, BrandCompatibility.LegacyGameTaskPrefix + task[^16..] };
        var journal = Path.Combine(root, "session.json");
        var request = Path.Combine(root, "worker-request.json");
        string? published = null;
        Thread? worker = null;
        using var contended = new ManualResetEventSlim();
        void Work()
        {
            for (var until = DateTime.UtcNow.AddSeconds(30); ; Thread.Sleep(10))
                try { new ProtectedSessions(_ => false).Run(Path.Combine(root, "reviewed-preview.json"), "0", root, request, (_, _) => { }, CancellationToken.None); return; }
                catch (OperationCanceledException) { published = "saved"; return; }
                catch (InvalidOperationException error) { published = "refused: " + error.Message; return; }
                catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33 && DateTime.UtcNow < until) { contended.Set(); }
        }
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(request, new { schemaVersion = 1 });
            foreach (var name in tasks)
                check(Schtasks("/Create", "/TN", name, "/SC", "ONCE", "/ST", "23:59", "/SD", "12/31/2099", "/TR", "cmd.exe /d /c exit", "/F") == 0 && Schtasks("/Change", "/TN", name, "/DISABLE") == 0,
                    "A start's sign-in task that can no longer run is registered (" + order + ")");
            ProtectedSessions.Steps = step =>
            {
                if (step == "run") { OperationFiles.Write(journal, new { schemaVersion = 1 }); throw new OperationCanceledException(); }
                if (step != order) return;
                if (order is not ("locked" or "removing")) { Work(); return; }
                worker = new Thread(Work);
                worker.Start();
                contended.Wait(TimeSpan.FromSeconds(10));
            };
            if (order == "before") Work();
            string read;
            try { read = new ProtectedSessions(_ => false).Status(root).State is null ? "ended or starting" : "journal"; }
            catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException) { read = "journal"; }
            if (order == "after") Work();
            worker?.Join(TimeSpan.FromSeconds(40));
            var saved = File.Exists(journal);
            var kept = tasks.Select(name => Schtasks("/Query", "/TN", name) == 0).ToArray();
            Console.WriteLine("MEASURE startRace " + order + " published=" + published + " read=" + read + " journal=" + saved + " task=" + kept[0] + " legacyTask=" + kept[1]);
            check(published is not null && (order is not ("locked" or "removing") || contended.IsSet),
                "A worker already started reaches the worker lock at '" + order + "' and finishes its startup checks");
            check(kept.All(exists => exists == saved),
                "Status with a worker already started reaching its lock at '" + order + "' ends with the journal saved and both sign-in tasks kept, or with no journal and no task");
            check(read == "journal" || !saved || order is "decided" or "after", "Status with the worker saving its journal at '" + order + "' reads the journal once it was saved before status decided");
        }
        finally
        {
            ProtectedSessions.Steps = null;
            worker?.Join(TimeSpan.FromSeconds(40));
            foreach (var name in tasks) if (Schtasks("/Query", "/TN", name) == 0) Schtasks("/Delete", "/TN", name, "/F");
        }
    }

    static int Schtasks(params string[] arguments)
    {
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "schtasks.exe")) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        using var process = Process.Start(start)!;
        process.StandardOutput.ReadToEnd(); process.StandardError.ReadToEnd();
        process.WaitForExit();
        return process.ExitCode;
    }
}
#endif
