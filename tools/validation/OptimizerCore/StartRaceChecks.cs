#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using RooIndustries.Optimizer;

static class StartRaceChecks
{
    static readonly string[] Orders = ["before", "read", "lookup", "locked", "decided", "after"];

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
        var journal = Path.Combine(root, "session.json");
        string? published = null;
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(Path.Combine(root, "worker-request.json"), new { schemaVersion = 1 });
            check(Schtasks("/Create", "/TN", task, "/SC", "ONCE", "/ST", "23:59", "/SD", "12/31/2099", "/TR", "cmd.exe /d /c exit", "/F") == 0 && Schtasks("/Change", "/TN", task, "/DISABLE") == 0,
                "A start's sign-in task that can no longer run is registered (" + order + ")");
            void Save()
            {
                if (Schtasks("/Query", "/TN", task) != 0) { published = "no task left to start a worker"; return; }
                try
                {
                    using var lease = OperationFiles.Lock(Path.Combine(root, "worker"));
                    OperationFiles.Write(journal, new { schemaVersion = 1 });
                    published = "saved";
                }
                catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33) { published = "refused: the worker lock is held"; }
            }
            if (order == "before") Save();
            ProtectedSessions.StatusSteps = step => { if (step == order) Save(); };
            string read;
            try { read = new ProtectedSessions(_ => false).Status(root).State is null ? "ended or starting" : "journal"; }
            catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException) { read = "journal"; }
            finally { ProtectedSessions.StatusSteps = null; }
            if (order == "after") Save();
            var saved = File.Exists(journal);
            var kept = Schtasks("/Query", "/TN", task) == 0;
            Console.WriteLine("MEASURE startRace " + order + " published=" + published + " read=" + read + " journal=" + saved + " task=" + kept);
            check(!saved || kept, "Status with the worker saving its journal at '" + order + "' never leaves a saved journal without its sign-in task");
            check(read == "journal" || !saved || order is "decided" or "after", "Status with the worker saving its journal at '" + order + "' reads the journal once it was saved before status decided");
        }
        finally
        {
            ProtectedSessions.StatusSteps = null;
            if (Schtasks("/Query", "/TN", task) == 0) Schtasks("/Delete", "/TN", task, "/F");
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
