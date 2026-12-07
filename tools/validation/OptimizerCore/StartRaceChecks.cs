#if GOVERNOR_TEST_HOOKS
using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using RooIndustries.Optimizer;

static class StartRaceChecks
{
    static readonly string[] Orders = ["before", "read", "lookup", "locked", "removing", "decided", "after"];
    static readonly string[] Points = ["before", "lookup", "locked", "named", "tasks", "ended", "removing", "deleting", "after"];
    static readonly (string Name, bool Failed, bool Ended, bool Legacy, bool Late)[] Notes =
        [("", true, true, false, true), (", no ended note", true, false, false, true), (", no note", false, false, false, false), (", failed start without an identity", true, false, true, false)];
    static readonly string[] Holders = ["the late worker's removal", "the late worker's removal of a failed start without an identity", "Status", "Stop or Recover with nothing saved"];

    public static void Run(Action<bool, string> check)
    {
        var id = DataRootHarness.Name("start-race");
        var data = Path.Combine(DataRootHarness.Local, id);
        var operations = Path.Combine(data, "operations");
        try
        {
            OperationsFolder.Ensure(operations);
            foreach (var order in Orders) Order(check, operations, order);
            foreach (var notes in Notes)
                foreach (var (schedule, inside) in Schedules(notes.Late, notes.Name == "")) Retry(check, operations, schedule, inside, notes);
            foreach (var holder in Holders) Held(check, operations, holder);
            Refused(check, data, false);
            Refused(check, data, true);
        }
        finally { DataRootHarness.Forget(data, operations); DataRootHarness.Delete(data); DataRootHarness.Sweep(id); }
    }

    static string Worker(string root, string request, string? start)
    {
        try { new ProtectedSessions(_ => false).Run(Path.Combine(root, "reviewed-preview.json"), "0", root, request, (_, _) => { }, CancellationToken.None, start: start); return "ran"; }
        catch (OperationCanceledException) { return "saved"; }
        catch (Exception error)
        {
            try { ProtectedSessions.SaveFailure(Path.Combine(root, "worker-error.json"), new { error = error.Message, startId = start }); }
            catch { }
            if (!File.Exists(Path.Combine(root, "session.json"))) ProtectedSessions.RemoveStartTask(root, start);
            return (error is InvalidOperationException ? "refused: " : "failed: ") + error.Message;
        }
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
        void Work() => published = Worker(root, request, null);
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
                if (step == "waiting") contended.Set();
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
            check(published?.StartsWith("failed: ", StringComparison.Ordinal) == false && (order is not ("locked" or "removing") || contended.IsSet),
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

    static IEnumerable<((string Event, int Point)[] Schedule, string Inside)> Schedules(bool early, bool inside)
    {
        foreach (var events in new[] { new[] { "worker", "cleanup", "retry" }, ["cleanup", "worker", "retry"], ["cleanup", "retry", "worker"] })
            for (var first = 0; first < Points.Length; first++)
                for (var second = first; second < Points.Length; second++)
                    for (var third = second; third < Points.Length; third++)
                    {
                        (string Event, int Point)[] schedule = [(events[0], first), (events[1], second), (events[2], third)];
                        var worker = Array.FindIndex(schedule, item => item.Event == "worker");
                        if (Points[schedule[worker].Point] is not ("after" or "before" or "lookup") || !early && Points[schedule[worker].Point] != "after") continue;
                        yield return (schedule, "");
                        if (inside && worker < 2 && schedule[worker + 1].Point == schedule[worker].Point)
                            foreach (var step in new[] { "checked", "deleting" }) yield return (schedule, step);
                    }
    }

    static void Retry(Action<bool, string> check, string operations, (string Event, int Point)[] schedule, string inside, (string Name, bool Failed, bool Ended, bool Legacy, bool Late) notes)
    {
        var label = string.Join(", ", schedule.Select(item => item.Event + "@" + Points[item.Point])) + (inside == "checked" ? ", inside the late worker's check" : inside == "deleting" ? ", inside the late worker's removal" : "") + notes.Name;
        var root = Path.Combine(operations, "game-session-" + Guid.NewGuid().ToString("N"), "session");
        var task = ProtectedSessions.StartTaskName(root);
        var tasks = new[] { task, BrandCompatibility.LegacyGameTaskPrefix + task[^16..] };
        var journal = Path.Combine(root, "session.json");
        var request = Path.Combine(root, "worker-request.json");
        var failure = Path.Combine(root, "worker-error.json");
        var ended = Path.Combine(root, "start-ended.json");
        var (failed, retry) = (notes.Legacy ? null : Guid.NewGuid().ToString("N"), Guid.NewGuid().ToString("N"));
        string? late = null;
        var (locked, lateAt) = (false, -1);
        var moving = Task.CompletedTask;
        using var blocked = new ManualResetEventSlim();
        void Move(Action action)
        {
            moving = moving.ContinueWith(_ => Locked(root, action, blocked), TaskScheduler.Default);
            SpinWait.SpinUntil(() => moving.IsCompleted || blocked.IsSet, TimeSpan.FromSeconds(10));
        }
        void Do(string name, int point)
        {
            if (name == "worker") { moving.Wait(); lateAt = point; late = Worker(root, request, failed); lateAt = -1; moving.Wait(); }
            else if (name == "cleanup") Move(() => Clean(tasks, request, failure));
            else Move(() => Register(tasks, request, retry));
        }
        var pending = new Queue<(string Event, int Point)>(schedule);
        void Reach(int point) { while (pending.Count > 0 && pending.Peek().Point <= point) { var (name, at) = pending.Dequeue(); Do(name, at); } }
        try
        {
            Directory.CreateDirectory(root);
            OperationFiles.Write(request, new { schemaVersion = 1, startId = failed });
            check(Schtasks("/Create", "/TN", task, "/SC", "ONCE", "/ST", "23:59", "/SD", "12/31/2099", "/TR", "cmd.exe /d /c rem ?" + failed, "/F") == 0 && Schtasks("/Change", "/TN", task, "/DISABLE") == 0,
                "The failed start's sign-in task that can no longer run is registered (" + label + ")");
            if (notes.Failed) OperationFiles.Write(failure, new { error = "The game session is managed by a Governor rule.", startId = failed });
            if (notes.Ended) OperationFiles.Write(ended, new { atUtc = DateTime.UtcNow, startId = failed });
            ProtectedSessions.Steps = step =>
            {
                if (step == "run") { OperationFiles.Write(journal, new { schemaVersion = 1 }); throw new OperationCanceledException(); }
                if (lateAt >= 0) { if (step == inside) Reach(lateAt); return; }
                if (step == "locked") locked = true;
                if (step is "tasks" or "deleting" && !locked) return;
                if (Array.IndexOf(Points, step) is > 0 and var point) Reach(point);
            };
            Reach(0);
            string read;
            try { read = new ProtectedSessions(_ => false).Status(root).HostRunning is true ? "starting" : "ended"; }
            catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException) { read = "journal"; }
            Reach(Points.Length - 1);
            moving.Wait();
            var kept = tasks.Select(name => Schtasks("/Query", "/TN", name) == 0).ToArray();
            var stamped = Named(ended);
            var retried = Worker(root, request, retry);
            var settled = File.Exists(journal) || new ProtectedSessions(_ => false).Status(root).HostRunning == false;
            Console.WriteLine("MEASURE startRetry " + label + " late=" + late + " read=" + read + " task=" + kept[0] + " legacyTask=" + kept[1] + " ended=" + stamped + " retry=" + retried + " settled=" + settled);
            check(late?.StartsWith("refused: ", StringComparison.Ordinal) == true, "A late worker of a failed start never runs, whatever the order (" + label + ")");
            check(kept.All(exists => exists), "Status never removes the sign-in tasks of a retry in the same folder (" + label + ")");
            check(retried == "saved", "The retry's own worker runs after a failed start in the same folder (" + label + ")");
            check(stamped != retry, "Status never names a retry in the same folder as the start that ended (" + label + ")");
            check(settled, "A retry in the same folder never stays starting once its worker is done (" + label + ")");
        }
        finally
        {
            SpinWait.SpinUntil(() => moving.IsCompleted, TimeSpan.FromSeconds(40));
            ProtectedSessions.Steps = null;
            foreach (var name in tasks) if (Schtasks("/Query", "/TN", name) == 0) Schtasks("/Delete", "/TN", name, "/F");
        }
    }

    static void Held(Action<bool, string> check, string operations, string holder)
    {
        var root = Path.Combine(operations, "game-session-" + Guid.NewGuid().ToString("N"), "session");
        var task = ProtectedSessions.StartTaskName(root);
        var tasks = new[] { task, BrandCompatibility.LegacyGameTaskPrefix + task[^16..] };
        var journal = Path.Combine(root, "session.json");
        var request = Path.Combine(root, "worker-request.json");
        var failure = Path.Combine(root, "worker-error.json");
        var (failed, retry) = (holder.EndsWith("identity", StringComparison.Ordinal) ? null : Guid.NewGuid().ToString("N"), Guid.NewGuid().ToString("N"));
        var locked = false;
        var holding = Task.CompletedTask;
        using var held = new ManualResetEventSlim();
        using var arrived = new ManualResetEventSlim();
        void Hold() { if (held.IsSet) return; held.Set(); arrived.Wait(TimeSpan.FromSeconds(5)); }
        try
        {
            Directory.CreateDirectory(root);
            if (holder != "Status") Register(tasks, request, retry);
            else
            {
                check(Schtasks("/Create", "/TN", task, "/SC", "ONCE", "/ST", "23:59", "/SD", "12/31/2099", "/TR", "cmd.exe /d /c rem ?" + failed, "/F") == 0 && Schtasks("/Change", "/TN", task, "/DISABLE") == 0,
                    "The failed start's sign-in task that can no longer run is registered (" + holder + " holds the worker lock)");
                OperationFiles.Write(request, new { schemaVersion = 1, startId = failed });
                OperationFiles.Write(failure, new { error = "The game session is managed by a Governor rule.", startId = failed });
            }
            ProtectedSessions.Steps = step =>
            {
                if (step == "run") { OperationFiles.Write(journal, new { schemaVersion = 1 }); throw new OperationCanceledException(); }
                if (step == "waiting") arrived.Set();
                if (step == "locked") locked = true;
                if (step == "lookup" && holder == "Status") { Locked(root, () => Clean(tasks, request, failure)); Locked(root, () => Register(tasks, request, retry)); }
                if (step == "removal" && holder.StartsWith("the late", StringComparison.Ordinal) || step == "tasks" && locked && holder == "Status") Hold();
            };
            holding = Task.Run(() =>
            {
                if (holder == "Status")
                    try { new ProtectedSessions(_ => false).Status(root); }
                    catch (Exception error) when (error is InvalidDataException or System.Text.Json.JsonException) { }
                else if (holder.StartsWith("Stop", StringComparison.Ordinal)) Locked(root, () => { Hold(); if (!File.Exists(request)) foreach (var each in tasks) Schtasks("/Delete", "/TN", each, "/F"); });
                else Worker(root, request, failed);
            });
            held.Wait(TimeSpan.FromSeconds(10));
            var retried = Worker(root, request, retry);
            SpinWait.SpinUntil(() => holding.IsCompleted, TimeSpan.FromSeconds(40));
            var kept = tasks.Select(name => Schtasks("/Query", "/TN", name) == 0).ToArray();
            var error = Named(failure);
            Console.WriteLine("MEASURE startHeld " + holder + " held=" + held.IsSet + " arrived=" + arrived.IsSet + " holder=" + holding.Status + " retry=" + retried + " task=" + kept[0] + " legacyTask=" + kept[1] + " error=" + error);
            check(held.IsSet && arrived.IsSet && holding.IsCompletedSuccessfully, "The retry's worker reaches the worker lock while " + holder + " holds it");
            check(retried == "saved", "The retry's worker runs its own request when it arrives while " + holder + " holds the worker lock");
            check(kept.All(exists => exists), "The retry keeps its sign-in tasks when its worker arrives while " + holder + " holds the worker lock");
            check(error != retry, "The retry's worker saves no error when it arrives while " + holder + " holds the worker lock");
        }
        finally
        {
            SpinWait.SpinUntil(() => holding.IsCompleted, TimeSpan.FromSeconds(40));
            ProtectedSessions.Steps = null;
            foreach (var name in tasks) if (Schtasks("/Query", "/TN", name) == 0) Schtasks("/Delete", "/TN", name, "/F");
        }
    }

    static void Refused(Action<bool, string> check, string data, bool legacy)
    {
        var open = Path.Combine(data, "refused-" + Guid.NewGuid().ToString("N"));
        var root = Path.Combine(open, "session");
        var task = ProtectedSessions.StartTaskName(root);
        if (legacy) task = BrandCompatibility.LegacyGameTaskPrefix + task[^16..];
        var start = Guid.NewGuid().ToString("N");
        try
        {
            Directory.CreateDirectory(root);
            Register([task], Path.Combine(root, "worker-request.json"), start);
            var security = new DirectoryInfo(open).GetAccessControl();
            security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), FileSystemRights.Modify,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            new DirectoryInfo(open).SetAccessControl(security);
            var before = new ProtectedSessions(_ => false).Status(root).HostRunning;
            ProtectedSessions.RemoveStartTask(root, start);
            var kept = Schtasks("/Query", "/TN", task) == 0;
            var after = new ProtectedSessions(_ => false).Status(root).HostRunning;
            Console.WriteLine("MEASURE startRefused legacy=" + legacy + " before=" + before + " task=" + kept + " after=" + after);
            check(before == true && !kept && after == false, "A failed start in a folder the lease refuses has its sign-in task removed" + (legacy ? " under its legacy name" : "") + ", so Status no longer reports it starting");
        }
        finally { if (Schtasks("/Query", "/TN", task) == 0) Schtasks("/Delete", "/TN", task, "/F"); }
    }

    static void Locked(string root, Action action, ManualResetEventSlim? blocked = null)
    {
        FileStream held;
        for (var until = DateTime.UtcNow.AddSeconds(30); ; Thread.Sleep(10))
            try { held = new FileStream(Path.Combine(root, "worker.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None, 4096, FileOptions.DeleteOnClose); break; }
            catch (Exception error) when (error is UnauthorizedAccessException or IOException && DateTime.UtcNow < until) { if ((error.HResult & 0xffff) is 32 or 33) blocked?.Set(); }
        blocked?.Reset();
        using (held) action();
    }

    static void Clean(string[] tasks, string request, string failure)
    {
        foreach (var each in tasks) Schtasks("/Delete", "/TN", each, "/F");
        OperationFiles.Delete<System.Text.Json.JsonElement>(request);
        OperationFiles.Delete<System.Text.Json.JsonElement>(failure);
    }

    static void Register(string[] tasks, string request, string start)
    {
        foreach (var each in tasks) Schtasks("/Create", "/TN", each, "/SC", "ONCE", "/ST", "23:59", "/SD", "12/31/2099", "/TR", "cmd.exe /d /c rem ?" + start, "/F");
        OperationFiles.Write(request, new { schemaVersion = 1, startId = start });
    }

    static string Named(string path) => File.Exists(path) ? OperationFiles.Read<System.Text.Json.JsonElement>(path).TryGetProperty("startId", out var id) ? id.ToString() : "" : "none";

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
