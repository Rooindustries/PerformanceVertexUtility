using System.Diagnostics;
using System.Runtime.ExceptionServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;
using RooIndustries.Storage;

static partial class DataFolderChecks
{
    private static string Legacy(string root, params (string Path, string Text)[] files)
    {
        Directory.CreateDirectory(root);
        foreach (var (path, text) in files)
        {
            var full = Path.Combine(root, path);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllText(full, text);
        }
        return root;
    }

    private static void Cleanup(Exception? failure, string check, params Action[] steps)
    {
        var errors = new List<Exception>();
        foreach (var step in steps)
        {
            try { step(); }
            catch (Exception error) { errors.Add(error); }
        }
        if (errors.Count == 0) return;
        if (failure is null && errors.Count == 1) ExceptionDispatchInfo.Capture(errors[0]).Throw();
        throw new AggregateException("The " + check + (failure is null ? " cleanup was not complete." : " failed and its cleanup was not complete."), failure is null ? errors : errors.Prepend(failure));
    }

    private static void Ending(List<Exception> killed, Process child)
    {
        try
        {
            if (child.HasExited) return;
            child.Kill(true);
            if (!child.WaitForExit(10000)) throw new TimeoutException("Process " + child.Id + " was still running 10 s after it was ended.");
        }
        catch (Exception error) { killed.Add(error); }
    }

    private static void Fixture(List<Exception> killed, string name, params Action[] steps)
    {
        if (killed.Count != 0) throw new InvalidOperationException("The child could not be ended, so the fixture is kept: " + name, killed.Count == 1 ? killed[0] : new AggregateException(killed));
        Cleanup(null, "fixture " + name, steps);
    }

    private static void CleanupOrder(Action<bool, string> check)
    {
        var original = new InvalidOperationException("original");
        var first = new IOException("first");
        var third = new IOException("third");
        var secondRan = false;
        var fourthRan = false;
        Exception? thrown = null;
        try { Cleanup(original, "cleanup order check", () => throw first, () => secondRan = true, () => throw third, () => fourthRan = true); }
        catch (Exception error) { thrown = error; }
        check(thrown is AggregateException aggregate && aggregate.InnerExceptions.SequenceEqual(new Exception[] { original, first, third }) && secondRan && fourthRan,
            "A cleanup step that throws does not stop the later steps, and the original failure is reported first with every cleanup error after it: " + thrown?.GetType().Name);
        var only = new IOException("only");
        Exception? rethrown = null;
        try { Cleanup(null, "cleanup single check", () => throw only, () => { }); }
        catch (Exception error) { rethrown = error; }
        check(ReferenceEquals(rethrown, only), "A single cleanup error with no earlier failure is thrown as it is: " + rethrown?.GetType().Name);
        Exception? none = null;
        try { Cleanup(null, "cleanup none check", () => { }, () => { }); }
        catch (Exception error) { none = error; }
        check(none is null, "Cleanup with no failing step throws nothing: " + none?.GetType().Name);
        var kill = new IOException("kill");
        var deleted = 0;
        Exception? kept = null;
        try { Fixture([kill], "fixture check", () => deleted++); }
        catch (Exception error) { kept = error; }
        check(deleted == 0 && kept is InvalidOperationException { InnerException: var inner } && ReferenceEquals(inner, kill), "A fixture whose child could not be ended is kept, with the kill error inside: " + kept?.GetType().Name);
        Fixture([], "fixture check", () => deleted++);
        check(deleted == 1, "A fixture whose child ended is deleted");
    }

    private static string WorkerState(string timerFolder, int processId, long created, string executable)
        => JsonSerializer.Serialize(new TimerWorkerState(new TimerLaunch(OperationOwner.Current(), "forged-session", timerFolder, "assembly.dll", "hash"), processId, created, executable, true, false, 0, null, 5000, null), OperationFiles.Json);

    private static void TimerState(Action<bool, string> check)
    {
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        H.Ready(probeJob);
        using var lookalike = H.Start(["--timer-worker-fake"]);
        using var fake = H.Start(["--timer-worker-fake", "--timer-worker"]);
        var csrss = Process.GetProcessesByName("csrss").FirstOrDefault()?.Id ?? 4;
        var cases = new List<(string Label, Func<string, string> Content, bool EndsWorker)>
        {
            ("a launch that is null", _ => "{\"launch\":null}", false),
            ("a huge file", _ => new string('x', 300_000), false),
            ("an empty object", _ => "{}", false),
            ("a duplicate property", _ => "{\"launch\":{},\"launch\":{}}", false),
            ("the process id of a protected system process", folder => WorkerState(folder, 4, 1, "System"), false),
            ("the process id of a protected service process", folder => WorkerState(folder, csrss, 1, @"C:\Windows\System32\csrss.exe"), false),
            ("the identity of an ordinary program that is not a timer worker", folder => WorkerState(folder, probe.Id, probe.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), false),
            ("the identity of a program whose command line only contains the text --timer-worker inside a longer argument", folder => WorkerState(folder, lookalike.Id, lookalike.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), false),
            ("the identity of a real timer worker", folder => WorkerState(folder, fake.Id, fake.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!), true),
        };
        var state = Path.Combine(H.Local, H.Name("timerstate"));
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        Exception? stateFailure = null;
        try
        {
            foreach (var item in cases)
            {
                var id = H.Name("state");
                var root = Path.Combine(H.Local, id);
                var operations = Path.Combine(root, "operations");
                var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
                Exception? caseFailure = null;
                try
                {
                    Legacy(root, (@"operations\journal.json", "journal bytes"), (@"operations\windows-timer\session.json", item.Content(PolicyRootSecurity.Normalize(timer))));
                    Exception? failure = null; var migrated = false;
                    try { migrated = PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
                    check(failure is null && migrated && H.Read(Path.Combine(operations, "journal.json")) == "journal bytes", "The first migration completes when the old timer state holds " + item.Label + ": " + failure?.Message);
                    check(!probe.HasExited, "No program is ended because of " + item.Label);
                    if (item.EndsWorker) check(fake.HasExited, "A timer worker identified by the old state, its executable and its command line has exited by the time the folder move returns" + (fake.HasExited ? "" : " (" + RooIndustriesJobChild.Ended(fake) + ")"));
                    else check(!fake.HasExited && !lookalike.HasExited, "The timer worker of another case keeps running");
                    check(!lookalike.HasExited, "A program whose command line only contains --timer-worker inside a longer argument is never ended");
                }
                catch (Exception error) { caseFailure = error; throw; }
                finally { Cleanup(caseFailure, "old timer state check for " + item.Label, () => H.Forget(root, operations), () => H.Delete(root), () => H.Sweep(id)); }
            }
        }
        catch (Exception error) { stateFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(stateFailure, "old timer state check",
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null),
                () => { try { probeJob.Dispose(); } catch (Exception error) { killed.Add(error); } },
                () => Ending(killed, fake),
                () => Ending(killed, lookalike),
                () => Fixture(killed, state, () => H.Delete(state)));
        }
    }

#if GOVERNOR_TEST_HOOKS
    internal static void EveryOrderPublication(Action<bool, string> check, SecurityIdentifier owner,
        SafeAccessTokenHandle otherToken)
    {
        var other = WindowsIdentity.RunImpersonated(otherToken, () =>
        {
            using var identity = WindowsIdentity.GetCurrent();
            return identity.User ?? throw new InvalidOperationException("The other test account has no identity.");
        });
        foreach (var phase in new[] { "no-record", "moving", "copied", "migrated", "protected-at", "marked", "tidied" })
        {
            EveryOrderPhase(check, owner, otherToken, other, phase, crash: false);
            EveryOrderPhase(check, owner, otherToken, other, phase, crash: true);
        }
        EveryOrderUnrecordedSave(check, owner, other, otherToken,
            "C1 root file (owner)", "settings.json", false);
        EveryOrderUnrecordedSave(check, owner, other, otherToken,
            "C1 root file (other account)", "settings.json", true);
        EveryOrderUnrecordedSave(check, owner, other, otherToken,
            "C2 child file (owner)", Path.Combine("sub", "settings.json"), false);
        EveryOrderUnrecordedSave(check, owner, other, otherToken,
            "C2 child file (other account)", Path.Combine("sub", "settings.json"), true);
    }

    private static void EveryOrderUnrecordedSave(Action<bool, string> check, SecurityIdentifier owner,
        SecurityIdentifier other, SafeAccessTokenHandle otherToken, string label, string relativePath,
        bool otherAccount)
    {
        var id = H.Name("orders");
        var root = Path.Combine(H.Local, id);
        var path = Path.Combine(root, relativePath);
        var marker = PolicyRootSecurity.MarkerName(root);
        var signal = "Local\\RooIndustries.Order." + Guid.NewGuid().ToString("N");
        var value = label + "-" + Guid.NewGuid().ToString("N");
        EventWaitHandle? saveLocked = null;
        ManualResetEventSlim? saveRelease = null;
        EventWaitHandle? movingReady = null;
        EventWaitHandle? movingRelease = null;
        Task<Exception?>? save = null;
        RooIndustriesJobChild? move = null;

        string Failure(string message)
        {
            var details = "";
            try
            {
                if (move is not null && move.HasExited)
                {
                    var drain = "";
                    try
                    {
                        if (!move.TryFinish(1000)) drain = "; output drain timed out";
                    }
                    catch (Exception error) { drain = "; output drain failed: " + error.GetType().FullName; }
                    details = " Mover exit code " + move.ExitCode + drain + ": " + (move.Output + " " + move.Error).Trim();
                }
            }
            catch (Exception error) { details = " Mover diagnostics failed: " + error.GetType().FullName; }
            return label + ": " + message + details;
        }

        void Clean(string message, Action cleanup)
        {
            try { cleanup(); }
            catch (Exception error) { check(false, Failure(message + ": " + error.GetType().Name)); }
        }

        try
        {
            var saveReady = new EventWaitHandle(false, EventResetMode.ManualReset, signal + ".save");
            saveLocked = saveReady;
            var releaseSave = new ManualResetEventSlim();
            saveRelease = releaseSave;
            var moveReady = new EventWaitHandle(false, EventResetMode.ManualReset, signal + ".moving");
            movingReady = moveReady;
            var releaseMove = new EventWaitHandle(false, EventResetMode.ManualReset, signal + ".moving-continue");
            movingRelease = releaseMove;
            H.Forget(root);
            H.WritableRoot(root, owner, other);
            check(!PolicyRootSecurity.Marked(marker), Failure("the data root starts without a record."));
            check(!File.Exists(path), Failure("the setting is absent before its first save."));
            Publication.Step = step =>
            {
                if (step != "locked") return;
                saveReady.Set();
                if (!releaseSave.Wait(RooIndustriesJobChild.ChildDeadline + 60000))
                    throw new TimeoutException(label + ": the held save was not released.");
            };
            var pendingSave = Task.Run<Exception?>(() =>
            {
                try
                {
                    void Write() => OperationFiles.WriteBytes(path, System.Text.Encoding.UTF8.GetBytes(value));
                    if (otherAccount) WindowsIdentity.RunImpersonated(otherToken, Write);
                    else Write();
                    return null;
                }
                catch (Exception error) { return error; }
            });
            save = pendingSave;
            if (!saveReady.WaitOne(10000))
            {
                check(false, Failure("the save did not reach Publication Step locked."));
                return;
            }

            var env = new Dictionary<string, string>
            {
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000",
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "moving",
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_READY"] = signal + ".moving",
                ["ROO_INDUSTRIES_TEST_MIGRATION_CONTINUE"] = signal + ".moving-continue"
            };
            var mover = H.Job(["--child-secure-data", root], env);
            move = mover;
            var movingClock = System.Diagnostics.Stopwatch.StartNew();
            var movingSeen = false;
            while (movingClock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline)
            {
                movingSeen = PolicyRootSecurity.Moving(marker);
                if (movingSeen || mover.HasExited) break;
                Thread.Sleep(50);
            }
            if (!movingSeen)
            {
                var movingExited = mover.HasExited;
                if (!movingExited) mover.Kill();
                check(false, Failure(movingExited
                    ? "the mover exited before MOVING became visible."
                    : "MOVING did not become visible within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s, so the still running mover was ended."));
                return;
            }

            releaseSave.Set();
            var saveFinished = pendingSave.Wait(15000);
            if (!saveFinished) check(false, Failure("the save did not finish after MOVING."));

            var readyClock = System.Diagnostics.Stopwatch.StartNew();
            var ready = false;
            while (readyClock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline)
            {
                ready = moveReady.WaitOne(0);
                if (ready || mover.HasExited) break;
                Thread.Sleep(50);
            }
            if (!ready)
            {
                var readyExited = mover.HasExited;
                if (!readyExited) mover.Kill();
                check(false, Failure(readyExited
                    ? "the mover exited before READY at moving."
                    : "the mover did not reach READY at moving within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s, so it was ended while still running."));
                return;
            }
            releaseMove.Set();

            var moveFinished = false;
            try { moveFinished = mover.TryFinish(RooIndustriesJobChild.ChildDeadline); }
            catch (Exception error) { check(false, Failure("the mover failed while exiting: " + error.GetType().FullName)); }
            if (!moveFinished) { mover.Kill(); check(false, Failure("the mover did not finish within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s after CONTINUE, so it was ended.")); }
            else if (mover.ExitCode != 0) check(false, Failure("the mover exited unsuccessfully."));
            if (!saveFinished || !moveFinished) return;

            var saveError = pendingSave.Result;
            var finalValue = File.Exists(path) ? OperationFiles.ReadAllText(path) : null;
            var namedRefusal = saveError is InvalidDataException &&
                Publication.Refusal(saveError) == LockRecordProblem.Moving &&
                saveError.Message.Contains(marker, StringComparison.OrdinalIgnoreCase) &&
                saveError.Message.Contains("Nothing was saved");
            var saved = saveError is null && finalValue == value;
            var saveDetails = saveError is null || namedRefusal ? "" :
                " Save exception: " + saveError.GetType().Name;
            if (otherAccount)
            {
                check(saveError is null || namedRefusal,
                    Failure("the other-account save completed or returned the named D43 refusal." + saveDetails));
                var expected = System.Text.Encoding.UTF8.GetBytes(value);
                var untrustedCopies = H.Aside(root).Count(folder =>
                {
                    var oldPath = Path.Combine(folder, relativePath);
                    return File.Exists(oldPath) && File.ReadAllBytes(oldPath).SequenceEqual(expected);
                });
                if (saveError is null)
                {
                    check(finalValue is null,
                        Failure("the other-account save is absent from the protected folder." + saveDetails));
                    check(untrustedCopies == 1,
                        Failure("the other-account bytes are retained in exactly one untrusted folder." + saveDetails));
                    var logPath = Path.Combine(root, "logs", "data-folder-migration.log");
                    var loggedPath = relativePath.Replace(Path.AltDirectorySeparatorChar, Path.DirectorySeparatorChar);
                    const string prefix = "Not carried over: ";
                    var logged = File.Exists(logPath) && File.ReadAllLines(logPath).Any(line =>
                    {
                        if (!line.StartsWith(prefix, StringComparison.Ordinal)) return false;
                        var detail = line.Substring(prefix.Length);
                        var reason = detail.IndexOf(" (", StringComparison.Ordinal);
                        var excluded = reason < 0 ? detail : detail.Substring(0, reason);
                        var parent = excluded.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
                        return string.Equals(excluded, loggedPath, StringComparison.OrdinalIgnoreCase) ||
                            excluded == "." || loggedPath.StartsWith(parent, StringComparison.OrdinalIgnoreCase);
                    });
                    check(logged, Failure("the move log names the excluded other-account path." + saveDetails));
                }
                else if (namedRefusal)
                {
                    check(finalValue is null,
                        Failure("the D43 refusal leaves no file in the protected folder." + saveDetails));
                    check(untrustedCopies == 0,
                        Failure("the D43 refusal leaves no matching untrusted copy." + saveDetails));
                }
            }
            else
            {
                check(saved || namedRefusal && finalValue is null,
                    Failure("the final folder has the save or D43 refused without changing it." + saveDetails));
                var oldOnly = !saved && H.Aside(root, "legacy").Any(folder =>
                {
                    var oldPath = Path.Combine(folder, relativePath);
                    return File.Exists(oldPath) && OperationFiles.ReadAllText(oldPath) == value;
                });
                check(!oldOnly, Failure("no post-MOVING value remains only in the old tree."));
            }
        }
        catch (Exception error) { check(false, Failure("the race setup failed: " + error.GetType().Name)); }
        finally
        {
            saveRelease?.Set();
            movingRelease?.Set();
            Publication.Step = null!;
            var moverStopped = move is null;
            if (move is { } moverToClean)
                Clean("the mover did not stop during cleanup", () =>
                {
                    if (!moverToClean.TryFinish(10000)) moverToClean.Kill();
                    moverStopped = moverToClean.TryFinish(10000);
                    if (!moverStopped) check(false, Failure("the mover remained active after cleanup."));
                });
            var saveStopped = save is null;
            if (save is { } saveToClean)
                Clean("the save did not stop during cleanup", () =>
                {
                    saveStopped = saveToClean.Wait(70000);
                    if (!saveStopped) check(false, Failure("the save did not stop during cleanup."));
                });
            if (!moverStopped || !saveStopped)
                check(false, Failure("the fixture is kept because a worker may still write to it: " + id));
            else
            {
                Clean("the mover could not be disposed", () => move?.Dispose());
                Clean("the save event could not be disposed", () => saveLocked?.Dispose());
                Clean("the save release could not be disposed", () => saveRelease?.Dispose());
                Clean("the moving event could not be disposed", () => movingReady?.Dispose());
                Clean("the moving release could not be disposed", () => movingRelease?.Dispose());
                Clean("the data root could not be forgotten", () => H.Forget(root));
                Clean("the data root fixture could not be deleted", () => H.Delete(root));
                Clean("the fixture sweep failed", () => H.Sweep(id));
            }
        }
    }

    private static void EveryOrderPhase(Action<bool, string> check, SecurityIdentifier owner,
        SafeAccessTokenHandle otherToken, SecurityIdentifier other, string phase, bool crash)
    {
        var id = H.Name("orders");
        var root = Path.Combine(H.Local, id);
        var marker = PolicyRootSecurity.MarkerName(root);
        var paths = new[] { Path.Combine(root, "settings.json"), Path.Combine(root, "sub", "settings.json") };
        var values = new[] { "root", "child" };
        var label = phase + (crash ? " (crash)" : " (finish)");
        var moving = phase is "moving" or "copied" or "migrated" or "protected-at";
        var recorded = phase != "no-record";
        var signal = "Local\\RooIndustries.Order." + Guid.NewGuid().ToString("N");
        using var reached = new EventWaitHandle(false, EventResetMode.ManualReset, signal);
        using var proceed = new EventWaitHandle(false, EventResetMode.ManualReset, signal + ".continue");
        using var waiting = new CountdownEvent(paths.Length);
        using var release = new ManualResetEventSlim();
        Task<Exception?>[] saves = [];
        RooIndustriesJobChild? child = null;
        Exception? failure = null;
        try
        {
            H.WritableRoot(root, owner, other);
            var source = FileLease.IdentityOf(root);
            Directory.CreateDirectory(Path.Combine(root, "sub"));
            for (var i = 0; i < paths.Length; i++) File.WriteAllText(paths[i], values[i]);
            OperationFiles.Writing = (_, _) =>
            {
                if (!PolicyRootSecurity.Marked(marker)) return;
                using var identity = WindowsIdentity.GetCurrent();
                if (identity.User != owner || FileLease.IdentityOf(root) == source || PolicyRootSecurity.Moving(marker))
                    throw new InvalidOperationException("A save reached the wrong folder or account at " + label);
            };

            Exception? Save(int i, string arrival, bool foreign)
            {
                var text = arrival + (foreign ? "-other-" : "-owner-") + i;
                void Write() => OperationFiles.WriteBytes(paths[i], System.Text.Encoding.UTF8.GetBytes(text));
                try
                {
                    if (foreign) WindowsIdentity.RunImpersonated(otherToken, Write);
                    else Write();
                    return null;
                }
                catch (InvalidDataException error) { return error; }
            }

            void Verify(int i, string arrival, bool foreign, Exception? error, bool hasRecord, bool pending)
            {
                var text = arrival + (foreign ? "-other-" : "-owner-") + i;
                var reason = error is null ? null : Publication.Refusal(error);
                var valid = foreign && hasRecord
                    ? reason == LockRecordProblem.OtherAccount && error!.Message.Contains("another Windows account")
                    : pending
                        ? reason == LockRecordProblem.Moving &&
                            error!.Message.Contains(marker, StringComparison.OrdinalIgnoreCase) &&
                            error.Message.Contains("Nothing was saved")
                        : error is null;
                if (foreign && reason == LockRecordProblem.Untrusted)
                    valid = (!hasRecord || i == 1) && error!.Message.Contains(Publication.RecordFile) &&
                        error.Message.Contains("Nothing was saved");
                if (valid && error is null) values[i] = text;
                check(valid && File.ReadAllText(paths[i]) == values[i], label + " " + text +
                    " saves only when allowed and otherwise names the refusal and keeps the settings unchanged.");
            }

            void Arrive(string arrival, bool hasRecord, bool pending)
            {
                for (var i = 0; i < paths.Length; i++)
                {
                    Verify(i, arrival, true, Save(i, arrival, true), hasRecord, pending);
                    Verify(i, arrival, false, Save(i, arrival, false), hasRecord, pending);
                }
            }

            Arrive("before", false, false);
            var env = new Dictionary<string, string>
            {
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000",
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = phase,
                ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_READY"] = signal,
                ["ROO_INDUSTRIES_TEST_MIGRATION_CONTINUE"] = signal + ".continue"
            };
            child = H.Job(["--child-secure-data", root], env);
            if (!RooIndustriesJobChild.Reached(reached, child.Process))
            {
                if (!child.HasExited) child.Stop("The move was still running at " + RooIndustriesJobChild.ChildDeadline / 1000 + " s without reaching " + label + ", so it was ended");
                child.Finish(10000, "The move at " + label);
                throw new InvalidOperationException("The move exited " + (reached.WaitOne(0) ? "after reaching " : "before ") + label + " (exit " + child.ExitCode + ": " + (child.Output + " " + child.Error).Trim() + ")");
            }
            var stamp = PolicyRootSecurity.ProtectedAt(root);
            check(PolicyRootSecurity.Marked(marker) == recorded && PolicyRootSecurity.Moving(marker) == moving &&
                stamp.HasValue == (phase is "protected-at" or "marked" or "tidied"),
                "The expected protection writes are visible at " + label);
            var attached = phase is "migrated" or "protected-at" or "marked" or "tidied";
            check((FileLease.IdentityOf(root) != source) == attached && paths.Select(File.ReadAllText)
                .SequenceEqual(values), "The expected folder still holds both settings at " + label);
            if (!recorded) Arrive("during", false, false);
            else
            {
                for (var i = 0; i < paths.Length; i++)
                    Verify(i, "during", true, Save(i, "during", true), true, moving);
                Publication.Step = step =>
                {
                    if (step != "waiting") return;
                    waiting.Signal();
                    if (!release.Wait(60000)) throw new TimeoutException("The waiting save stalled at " + label);
                };
                saves = Enumerable.Range(0, paths.Length).Select(i => Task.Run(() => Save(i, "during", false)))
                    .ToArray();
                if (!waiting.Wait(10000)) throw new TimeoutException("The saves did not wait at " + label);
            }
            if (crash)
            {
                if (child.Process.HasExited) throw new InvalidOperationException("The move exited before " + label);
                child.Kill();
            }
            else
            {
                proceed.Set();
                child.Finish(RooIndustriesJobChild.ChildDeadline, "The move at " + label);
                check(child.ExitCode == 0, "The move finishes at " + label);
            }
            check(paths.Select(File.ReadAllText).SequenceEqual(values),
                "Neither setting changed before the waiting saves were released at " + label);
            release.Set();
            if (!Task.WaitAll(saves, 10000)) throw new TimeoutException("The saves did not finish at " + label);
            Publication.Step = null!;
            for (var i = 0; i < saves.Length; i++)
                Verify(i, "during", false, saves[i].Result, true, moving);
            Arrive("after", !crash || recorded, crash && moving);
            if (crash)
            {
                var resumed = H.Child(["--child-resume-data", root], timeout: 60000);
                check(resumed.Exit == 0 && resumed.Output.Contains("RESUMED " + root),
                    "The next start resumes the named folder at " + label);
                if (!recorded)
                {
                    check(!PolicyRootSecurity.Marked(marker) && FileLease.IdentityOf(root) == source,
                        "Without a record the original folder stays in place for a fresh move.");
                    var retry = H.Child(["--child-secure-data", root], timeout: 60000);
                    check(retry.Exit == 0, "A fresh move succeeds after interruption before the first record.");
                }
            }
            check(!PolicyRootSecurity.Moving(marker) && Publication.Recorded(marker) == owner &&
                PolicyRootSecurity.Problem(root, DataFolder.Kind) is null && FileLease.IdentityOf(root) != source &&
                PolicyRootSecurity.ProtectedAt(root) is { } final && (stamp is null || final == stamp),
                "The named folder is protected with the original protection time after " + label);
            for (var i = 0; i < paths.Length; i++)
                check(File.ReadAllText(paths[i]) == values[i], "The last allowed save survives " + label + " " + i);
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            release.Set();
            Publication.Step = null!;
            Exception? ended = null;
            try { child?.Dispose(); } catch (Exception error) { ended = error; }
            var stopped = SpinWait.SpinUntil(() => saves.All(save => save.IsCompleted), 10000);
            OperationFiles.Writing = null;
            if (!stopped || ended is not null)
                Cleanup(failure, "move order check at " + label, () => throw new TimeoutException("A save or the move did not stop at " + label + ", so the fixture is kept: " + id, ended));
            else
                Cleanup(failure, "move order check at " + label, () => H.Forget(root), () => H.Delete(root), () => H.Sweep(id));
        }
    }

    private static void CheckPendingSaves(Action<bool, string> check, string root, Process child, string at, ref bool busy)
    {
        using var waiting = new CountdownEvent(2);
        using var resume = new ManualResetEventSlim(at != "copied");
        Task<bool>[] saves = [];
        Publication.Step = phase =>
        {
            if (phase != "waiting") return;
            waiting.Signal();
            if (!resume.Wait(60000)) throw new TimeoutException("Recovery did not release the waiting save.");
        };
        Exception? failure = null;
        try
        {
            Task<bool> Save(string path) => Task.Run(() =>
            {
                try { OperationFiles.WriteBytes(path, "unexpected"u8.ToArray()); return false; }
                catch (InvalidDataException error) when (Publication.Refusal(error) == LockRecordProblem.Moving)
                {
                    return error.Message.Contains(root, StringComparison.OrdinalIgnoreCase);
                }
            });
            saves = [Save(Path.Combine(root, "A.txt")), Save(Path.Combine(root, "sub", "C.txt"))];
            if (!waiting.Wait(4000)) throw new TimeoutException("The saves did not wait for the move at " + at);
            child.Kill(true);
            if (!child.WaitForExit(10000)) throw new TimeoutException("The interrupted move did not exit at " + at + " (" + RooIndustriesJobChild.Ended(child) + ")");
            if (at == "copied")
            {
                var result = H.Child(["--child-resume-data", root], timeout: 50000);
                var marker = PolicyRootSecurity.MarkerName(root);
                using var account = WindowsIdentity.GetCurrent();
                var promoted = !PolicyRootSecurity.Moving(marker) && Publication.Recorded(marker) == account.User;
                resume.Set();
                check(result.Exit == 0 && promoted, "Recovery promotes the moving record before the saves continue");
            }
            if (!Task.WaitAll(saves, 10000)) throw new TimeoutException("The saves did not finish at " + at);
            check(saves.All(save => save.Result), "Root and child saves name the interrupted move at " + at);
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            busy = true;
            var stopped = false;
            Cleanup(failure, "save and move check",
                () => resume.Set(),
                () => Publication.Step = null!,
                () => { if (!child.HasExited) child.Kill(true); },
                () => stopped = child.WaitForExit(10000) && SpinWait.SpinUntil(() => saves.All(save => save.IsCompleted), 10000),
                () => { if (!stopped) throw new TimeoutException("A save or the move did not stop at " + at + ", so the fixture is kept: " + Path.GetFileName(root) + " (move " + RooIndustriesJobChild.Ended(child) + ")"); });
            busy = false;
        }
    }
#endif

    private static void Exits(Action<bool, string> check)
    {
        var id = H.Name("exits");
        var root = Path.Combine(H.Local, id);
        Exception? exitFailure = null;
        try
        {
            check(!PolicyRootSecurity.Secure(root, DataFolder.Kind), "A fresh data folder is created protected");
            File.WriteAllText(Path.Combine(root, "history.json"), "undo history");
            var renamed = root + ".secure-prank";
            var result = H.Standard("rename", root, renamed);
            check(result == "RENAMED" && !Directory.Exists(root) && Directory.Exists(renamed), "A standard user can rename the protected data folder while the app is stopped (" + result + ")");
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            check(File.Exists(Path.Combine(root, "history.json")) && H.Read(Path.Combine(root, "history.json")) == "undo history", "The next start takes the renamed folder back with its undo history instead of creating an empty one");
            var other = root + ".secure-other";
            PolicyRootSecurity.Secure(other, DataFolder.Kind);
            File.WriteAllText(Path.Combine(other, "other.json"), "other data");
            var planted = Legacy(root + ".secure-planted", ("keep.txt", "planted"));
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            check(File.Exists(Path.Combine(other, "other.json")) && File.Exists(Path.Combine(planted, "keep.txt")), "A protected folder or a planted folder that only matches a leftover name is never deleted because of its name");
        }
        catch (Exception error) { exitFailure = error; throw; }
        finally
        {
            Cleanup(exitFailure, "protected folder rename check", () => H.Forget(root, root + ".secure-other", root + ".secure-prank"), () => H.Delete(root), () => H.Sweep(id));
        }

#if GOVERNOR_TEST_HOOKS
        foreach (var at in new[] { "moving", "copied", "detached", "sealed", "marked" })
        {
            var window = H.Name("window");
            var windowRoot = Path.Combine(H.Local, window);
            var busy = false;
            Exception? windowFailure = null;
            try
            {
                Legacy(windowRoot, ("A.txt", "A"), ("B.txt", "B"), (@"sub\C.txt", "C"), (@"tools\skipped.bin", "a program from before protection"));
                File.WriteAllBytes(Path.Combine(windowRoot, "big.bin"), new byte[3 << 20]);
                var signal = "Local\\RooIndustries.Move." + Guid.NewGuid().ToString("N");
                using var reached = new EventWaitHandle(false, EventResetMode.ManualReset, signal);
                var env = new Dictionary<string, string>
                {
                    ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000",
                    ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = at,
                    ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_READY"] = signal
                };
                using var child = H.Start(["--child-secure-data", windowRoot], env);
                Exception? failure = null;
                try
                {
                    if (!RooIndustriesJobChild.Reached(reached, child))
                    {
                        var running = !child.HasExited;
                        var missed = "Migration " + (!running && reached.WaitOne(0) ? "exited after reaching " : "did not reach ") + at + " (" + RooIndustriesJobChild.Ended(child) + ")";
                        throw running ? new TimeoutException(missed) : new InvalidOperationException(missed);
                    }
                    var marker = PolicyRootSecurity.MarkerName(windowRoot);
                    check(PolicyRootSecurity.Moving(marker) == (at != "marked"),
                        "The record reflects the interruption at " + at);
                    if (at == "detached")
                    {
                        var legacy = Directory.GetDirectories(H.Local, window + ".legacy-*").Single();
                        File.WriteAllText(Path.Combine(legacy, "A.txt"), "A changed in the window");
                    }
                    if (at == "copied")
                        File.WriteAllText(Path.Combine(windowRoot, "B.txt"), "B changed before the switch");
                    if (at != "marked") CheckPendingSaves(check, windowRoot, child, at, ref busy);
                }
                catch (Exception error) { failure = error; throw; }
                finally
                {
                    var saving = busy;
                    busy = true;
                    var exited = false;
                    Cleanup(failure, "migration check",
                        () => { if (!child.HasExited) child.Kill(true); },
                        () => exited = child.WaitForExit(10000),
                        () => { if (!exited) throw new TimeoutException("Migration did not exit at " + at + ", so the fixture is kept: " + window + " (" + RooIndustriesJobChild.Ended(child) + ")"); });
                    busy = saving;
                }
                var again = H.Child(["--child-resume-data", windowRoot]);
                using var account = WindowsIdentity.GetCurrent();
                check(again.Exit == 0 && PolicyRootSecurity.Problem(windowRoot, DataFolder.Kind) is null &&
                    !PolicyRootSecurity.Moving(PolicyRootSecurity.MarkerName(windowRoot)) &&
                    Publication.Recorded(PolicyRootSecurity.MarkerName(windowRoot)) == account.User,
                    "The next start finishes after a kill at " + at + ": " + again.Output);
                var expectA = at == "detached" ? "A changed in the window" : "A";
                var expectB = at == "copied" ? "B changed before the switch" : "B";
                check(H.Read(Path.Combine(windowRoot, "A.txt")) == expectA && H.Read(Path.Combine(windowRoot, "B.txt")) == expectB && H.Read(Path.Combine(windowRoot, "sub", "C.txt")) == "C" && H.Length(Path.Combine(windowRoot, "big.bin")) == 3 << 20,
                    "After a kill at " + at + " the data folder holds the newest data of every file");
                check(Directory.GetDirectories(H.Local, window + ".secure-*").Length == 0, "No unfinished protected copy is left beside the data folder after a kill at " + at);
                var kept = H.Aside(windowRoot);
                check(kept.Length == 1 && File.Exists(Path.Combine(kept[0], "tools", "skipped.bin")) && !File.Exists(Path.Combine(kept[0], "A.txt")) && !File.Exists(Path.Combine(kept[0], "B.txt")) &&
                    !File.Exists(Path.Combine(kept[0], "sub", "C.txt")) && !File.Exists(Path.Combine(kept[0], "big.bin")),
                    "After a kill at " + at + " the folder kept aside holds only what was skipped, not a second copy of the data: " + string.Join(", ", kept.SelectMany(H.Names)));
            }
            catch (Exception error) { windowFailure = error; throw; }
            finally
            {
                if (!busy) Cleanup(windowFailure, "kill and resume check at " + at, () => H.Forget(windowRoot), () => H.Delete(windowRoot), () => H.Sweep(window));
            }
        }

        var lostId = H.Name("lost-record");
        var lost = Path.Combine(H.Local, lostId);
        var lostKey = @"Software\RooIndustriesLostRecordFixture-" + Guid.NewGuid().ToString("N");
        var previousRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT");
        Exception? lostFailure = null;
        using (OwnedRegistryKey.Create(Registry.LocalMachine, lostKey))
        try
        {
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", lostKey);
            PolicyRootSecurity.Secure(lost, DataFolder.Kind);
            var lostMarker = PolicyRootSecurity.MarkerName(lost);
            using (var suspended = Registry.LocalMachine.CreateSubKey(DataFolder.SuspendKey, true))
                suspended.SetValue(lostMarker, "{\"tasks\":[],\"timer\":false,\"operations\":" + System.Text.Json.JsonSerializer.Serialize(Path.Combine(lost, "operations")) + "}");
            using (var markers = Registry.LocalMachine.OpenSubKey(lostKey, true)!) markers.DeleteValue(lostMarker);
            string? refused = null;
            try { typeof(DataFolder).GetMethod("ResumeInterrupted", [typeof(string)])!.Invoke(null, [lost]); }
            catch (System.Reflection.TargetInvocationException error) when (error.InnerException is InvalidDataException inner && RooIndustries.Storage.Publication.Refusal(inner) == RooIndustries.Storage.LockRecordProblem.Missing) { refused = inner.Message; }
            using var kept = Registry.LocalMachine.OpenSubKey(DataFolder.SuspendKey);
            check(refused is not null && kept?.GetValue(lostMarker) is string, "A move to finish on a data folder whose protection record was lost is refused as missing and kept, not finished as the current account: " + (refused is null ? "not refused" : "refused"));
        }
        catch (Exception error) { lostFailure = error; throw; }
        finally
        {
            Cleanup(lostFailure, "lost protection record check", () => H.Forget(lost), () => H.Delete(lost), () => H.Sweep(lostId),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REGISTRY_ROOT", previousRoot));
        }
#endif

        var strays = H.Name("strays");
        var strayRoot = Path.Combine(H.Local, strays);
        Exception? strayFailure = null;
        try
        {
            Legacy(strayRoot, ("A.txt", "A"), ("B.txt", "B"));
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "5000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached", ["ROO_INDUSTRIES_TEST_MIGRATION_STRAY_PAUSE_MS"] = "250" };
            using var child = H.Job(["--child-secure-data", strayRoot], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(strayRoot) && !child.HasExited && clock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline) Thread.Sleep(50);
            if (Directory.Exists(strayRoot))
            {
                if (!child.HasExited) child.Stop("The data folder protection was still running at " + RooIndustriesJobChild.ChildDeadline / 1000 + " s without moving the folder aside, so it was ended");
                child.Finish(10000, "The data folder protection");
                throw new InvalidOperationException("The data folder protection exited before it moved the folder aside (exit " + child.ExitCode + ": " + (child.Output + " " + child.Error).Trim() + ")");
            }
            using var writer = H.Job(["--child-writer", strayRoot, "9000", "6"]);
            child.Finish(RooIndustriesJobChild.ChildDeadline, "The data folder protection");
            writer.Finish(RooIndustriesJobChild.ChildDeadline, "The folder writer");
            if (writer.ExitCode != 0) throw new InvalidOperationException("The folder writer failed: " + writer.Output + writer.Error);
            var childOutput = child.Output + child.Error;
            var writerOutput = writer.Output;
            check(child.ExitCode == 0 && childOutput.Contains("SECURED"), "A writer that recreates the data folder six times while it is being protected does not stop the migration: exit " + child.ExitCode + ", " + childOutput.Trim() + " / " + writerOutput.Trim());
            check(PolicyRootSecurity.Problem(strayRoot, DataFolder.Kind) is null && H.Read(Path.Combine(strayRoot, "A.txt")) == "A" && H.Read(Path.Combine(strayRoot, "B.txt")) == "B", "The protected data folder keeps the original data after the writer interfered");
            var count = int.Parse(System.Text.RegularExpressions.Regex.Match(writerOutput, @"recreated (\d+)").Groups[1].Value);
            check(count >= 4 && Enumerable.Range(0, count).All(index => File.Exists(Path.Combine(strayRoot, "writer-" + index + ".txt"))), "Everything the writer saved while the folder was missing is folded in (" + count + " files)");
        }
        catch (Exception error) { strayFailure = error; throw; }
        finally
        {
            Cleanup(strayFailure, "stray writer check", () => H.Forget(strayRoot), () => H.Delete(strayRoot), () => H.Sweep(strays));
        }
    }

    private static void Unreadable(Action<bool, string> check)
    {
        var id = H.Name("unreadable");
        var root = Path.Combine(H.Local, id);
        var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        Exception? failure = null;
        try
        {
            Legacy(root, ("ok.txt", "plain data"), (@"settings\keep.json", "settings"), ("denied.txt", "secret"), ("offline.txt", "in the cloud"), ("sparse.dat", "sparse"), ("stream.txt", "main stream"), ("enc.txt", "encrypted"), ("ro.txt", "read only and hidden"));
            var denied = new FileInfo(Path.Combine(root, "denied.txt")); var rule = denied.GetAccessControl();
            rule.AddAccessRule(new FileSystemAccessRule(admins, FileSystemRights.ReadData, AccessControlType.Deny)); denied.SetAccessControl(rule);
            File.SetAttributes(Path.Combine(root, "offline.txt"), FileAttributes.Offline);
            H.Run("fsutil.exe", "sparse setflag \"" + Path.Combine(root, "sparse.dat") + "\"");
            File.WriteAllText(Path.Combine(root, "stream.txt") + ":extra", "hidden stream");
            var encrypted = true;
            try { File.Encrypt(Path.Combine(root, "enc.txt")); } catch (Exception error) when (error is IOException or PlatformNotSupportedException or UnauthorizedAccessException) { encrypted = false; }
            File.SetAttributes(Path.Combine(root, "ro.txt"), FileAttributes.ReadOnly | FileAttributes.Hidden);
            File.WriteAllText(@"\\?\" + Path.Combine(root, "NUL"), "device name");
            var deep = root; for (var level = 0; level < 3000; level++) deep = Path.Combine(deep, "d");
            Directory.CreateDirectory(H.Long(deep)); File.WriteAllText(H.Long(Path.Combine(deep, "deep.txt")), "deep data");

            var run = H.Child(["--child-secure-data", root]);
            check(run.Exit == 0 && run.Output.Contains("SECURED migrated=True"), "One unreadable entry does not fail the whole migration: " + run.Output);
            check(H.Read(Path.Combine(root, "ok.txt")) == "plain data" && H.Read(Path.Combine(root, "settings", "keep.json")) == "settings", "Readable entries are carried");
            check(H.Read(H.Long(Path.Combine(deep, "deep.txt"))) == "deep data", "A deeply nested folder with a very long path is carried");
            var attributes = File.GetAttributes(Path.Combine(root, "ro.txt"));
            check(H.Read(Path.Combine(root, "ro.txt")) == "read only and hidden" && attributes.HasFlag(FileAttributes.ReadOnly) && attributes.HasFlag(FileAttributes.Hidden), "Read-only and hidden flags are kept on carried files");
            var skipped = new List<string> { "denied.txt", "offline.txt", "sparse.dat", "stream.txt" };
            if (encrypted) skipped.Add("enc.txt");
            check(skipped.All(name => !Path.Exists(Path.Combine(root, name))), "Unreadable, cloud, sparse, encrypted and extra-stream entries are not carried as trusted: carried anyway = " + string.Join(", ", skipped.Where(name => Path.Exists(Path.Combine(root, name)))) + " (encrypted=" + encrypted + ")");
            var aside = H.Aside(root);
            check(aside.Length == 1 && skipped.All(name => Path.Exists(Path.Combine(aside[0], name))) && !File.Exists(Path.Combine(aside[0], "ok.txt")), "Those entries are kept aside and the carried ones are not duplicated there");
            check(PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "The protected folder still passes the deep check");
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            Cleanup(failure, "unreadable entries check", () => H.Forget(root), () => H.Delete(root), () => H.Sweep(id));
        }
    }

    private static string ScenarioTaskXml(WindowsIdentity identity) => "<?xml version=\"1.0\" encoding=\"UTF-16\"?><Task version=\"1.2\" xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\"><RegistrationInfo><Description>data folder scenario</Description></RegistrationInfo><Triggers><TimeTrigger><StartBoundary>2030-12-31T00:00:00</StartBoundary><Enabled>true</Enabled></TimeTrigger></Triggers><Principals><Principal id=\"Author\"><UserId>" + identity.User!.Value + "</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals><Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><Enabled>true</Enabled></Settings><Actions Context=\"Author\"><Exec><Command>cmd.exe</Command><Arguments>/c exit 0</Arguments></Exec></Actions></Task>";

    private static void TimerRefused(Action<bool, string> check)
    {
        var id = H.Name("refused");
        var root = Path.Combine(H.Local, id);
        var operations = Path.Combine(root, "operations");
        var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
        var prefix = "RooIndustriesDfScratch.Refused.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        var state = Path.Combine(H.Local, H.Name("refusedstate"));
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
        var debug = -1;
        Exception? refusedFailure = null;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", prefix);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        try
        {
            var session = WorkerState(PolicyRootSecurity.Normalize(timer), worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"), (@"operations\windows-timer\session.json", session));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            RooIndustriesProcessFixture.Allow(worker.Handle, 0);
            debug = RooIndustriesProcessFixture.SetDebug(false);
            Exception? legacy = null;
            try { TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { legacy = error; }
            check(legacy is System.ComponentModel.Win32Exception { NativeErrorCode: 5 } && !worker.HasExited, "A timer worker that cannot be opened is reported with its Windows error and left running: " + legacy?.Message);
            Exception? failure = null;
            try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
            RooIndustriesProcessFixture.RestoreDebug(debug);
            debug = -1;
            check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 5 }, "A data folder move that cannot end the old timer worker stops with its Windows error: " + failure?.Message);
            check(Enabled(task), "The governor task that move disabled is turned back on");
            var load = typeof(DataFolder).GetMethod("Load", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)!;
            check(load.Invoke(null, [PolicyRootSecurity.MarkerName(root)]) is null, "That move leaves no suspension record behind");
        }
        catch (Exception error) { refusedFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(refusedFailure, "check for a timer worker that cannot be opened",
                () => { if (debug >= 0) RooIndustriesProcessFixture.RestoreDebug(debug); },
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null),
                () => Ending(killed, worker),
                () => H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F"),
                () => Fixture(killed, root, () => File.Delete(xml), () => H.Forget(root), () => H.Delete(root), () => H.Delete(state), () => H.Sweep(id)));
        }
    }

    private static void TimerLateExit(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var control = Path.Combine(H.Local, H.Name("lateexit"));
        Directory.CreateDirectory(control);
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker", "--exit-on-stop", control]);
        Exception? lateFailure = null;
        try
        {
            var roots = TimerControl.RootsOf(control);
            File.WriteAllText(Path.Combine(roots.State, "session.json"), WorkerState(roots.Control, worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            Exception? failure = null;
            try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [roots]); }
            catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
            var retired = File.Exists(Path.Combine(control, "retired.json")) && !File.Exists(Path.Combine(control, "stop.json"));
            check(failure is null && worker.HasExited && retired, "A timer worker that ends before it releases is retired like one already gone: " + failure?.Message);
        }
        catch (Exception error) { lateFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(lateFailure, "check for a timer worker that ends before it releases", () => Ending(killed, worker), () => Fixture(killed, control, () => H.Delete(control)));
        }
        var refusedControl = Path.Combine(H.Local, H.Name("releasefail"));
        Directory.CreateDirectory(refusedControl);
        var refusedRoots = TimerControl.RootsOf(refusedControl);
        var refusedState = Path.Combine(refusedRoots.State, "session.json");
        using var refusing = H.Start(["--timer-worker-fake", "--timer-worker", "--exit-on-stop", refusedControl, refusedState]);
        Exception? releaseFailure = null;
        try
        {
            File.WriteAllText(refusedState, WorkerState(refusedRoots.Control, refusing.Id, refusing.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            Exception? failure = null;
            try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [refusedRoots]); }
            catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
            check(failure is IOException && !File.Exists(Path.Combine(refusedControl, "retired.json")), "A timer worker that records a failed release is not retired: " + failure?.Message);
        }
        catch (Exception error) { releaseFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(releaseFailure, "check for a timer worker that records a failed release", () => Ending(killed, refusing), () => Fixture(killed, refusedControl, () => H.Delete(refusedControl)));
        }
        var opened = typeof(TimerControl).GetProperty("StateReadForTest", flags);
        foreach (var fails in new[] { true, false })
        {
            var goneControl = Path.Combine(H.Local, H.Name("goneatopen"));
            Directory.CreateDirectory(goneControl);
            var goneRoots = TimerControl.RootsOf(goneControl);
            var goneState = Path.Combine(goneRoots.State, "session.json");
            using var ending = H.Start(["--timer-worker-fake", "--timer-worker"]);
            Exception? goneFailure = null;
            try
            {
                File.WriteAllText(goneState, WorkerState(goneRoots.Control, ending.Id, ending.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
                opened?.SetValue(null, (Action<int>)(id =>
                {
                    if (id != ending.Id) return;
                    if (fails)
                    {
                        var state = JsonSerializer.Deserialize<TimerWorkerState>(File.ReadAllText(goneState), OperationFiles.Json)!;
                        File.WriteAllText(goneState, JsonSerializer.Serialize(state with { ReleaseStatus = unchecked((int)0xC0000245), Error = "release refused by the fake worker" }, OperationFiles.Json));
                    }
                    ending.Kill();
                    if (!ending.WaitForExit(10000)) throw new TimeoutException("The fake timer worker did not exit 10 s after it was ended (" + RooIndustriesJobChild.Ended(ending) + ")");
                }));
                Exception? failure = null;
                try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [goneRoots]); }
                catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
                finally { opened?.SetValue(null, null); }
                var retired = File.Exists(Path.Combine(goneControl, "retired.json"));
                if (fails) check(opened is not null && failure is IOException && !retired && File.Exists(goneState), "A timer worker that records a failed release and ends before it is opened keeps its state: " + failure?.Message);
                else check(opened is not null && failure is null && retired, "A timer worker that ends before it is opened with no failed release is retired: " + failure?.Message);
            }
            catch (Exception error) { goneFailure = error; throw; }
            finally
            {
                var killed = new List<Exception>();
                Cleanup(goneFailure, "check for a timer worker that ends before it is opened", () => Ending(killed, ending), () => Fixture(killed, goneControl, () => H.Delete(goneControl)));
            }
        }
        var timeout = typeof(TimerControl).Assembly.GetType("RooIndustries.Optimization.ProcessOutput.ProcessStop")?.GetProperty("TimeoutForTest", flags);
        var exitOperations = Path.Combine(H.Local, H.Name("timeoutexit"));
        var exitTimer = Path.Combine(exitOperations, OperationsFolder.TimerFolder);
        Directory.CreateDirectory(exitTimer);
        using var exiting = H.Start(["--timer-worker-fake", "--timer-worker"]);
        Exception? exitingFailure = null;
        try
        {
            File.WriteAllText(Path.Combine(exitTimer, "session.json"), WorkerState(PolicyRootSecurity.Normalize(exitTimer), exiting.Id, exiting.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            timeout?.SetValue(null, exiting.Id);
            Exception? failure = null;
            var ended = false;
            try { ended = TimerControl.EndLegacyWorker(exitOperations, null); } catch (Exception error) { failure = error; }
            finally { timeout?.SetValue(null, 0); }
            check(failure is null && ended && exiting.HasExited, "A legacy timer worker that exits after its stop wait times out still counts as ended: " + failure?.Message);
        }
        catch (Exception error) { exitingFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(exitingFailure, "check for a legacy timer worker that exits after its stop wait", () => Ending(killed, exiting), () => Fixture(killed, exitOperations, () => H.Delete(exitOperations)));
        }
        var hook = typeof(TimerControl).GetProperty("CommandLineFailureForTest", flags);
        foreach (var order in new[] { "live", "ended", "closing" })
        {
            var live = order == "live";
            var operations = Path.Combine(H.Local, H.Name("cmdline"));
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.CreateDirectory(timer);
            using var legacy = H.Start(["--timer-worker-fake", "--timer-worker"]);
            Exception? commandLineFailure = null;
            try
            {
                var session = WorkerState(PolicyRootSecurity.Normalize(timer), legacy.Id, legacy.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
                File.WriteAllText(Path.Combine(timer, "session.json"), session);
                hook?.SetValue(null, (Func<int>)(() => { if (order == "closing") { RooIndustriesProcessFixture.KeepClosing(legacy.Id, 2000); return 5; } if (!live) { legacy.Kill(); if (!legacy.WaitForExit(10000)) throw new TimeoutException("The fake timer worker did not exit 10 s after it was ended (" + RooIndustriesJobChild.Ended(legacy) + ")"); } return 299; }));
                Exception? failure = null;
                var ended = false;
                try { ended = TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { failure = error; }
                finally { hook?.SetValue(null, null); }
                if (live) check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 299 } && !legacy.HasExited, "A timer worker whose command line cannot be read keeps that Windows error and keeps running: " + failure?.Message);
                else check(failure is null && !ended && legacy.WaitForExit(0), "A timer worker that is " + order + " while its command line is read counts as gone: " + failure?.Message);
            }
            catch (Exception error) { commandLineFailure = error; throw; }
            finally
            {
                var killed = new List<Exception>();
                Cleanup(commandLineFailure, "check for a timer worker whose command line cannot be read", () => Ending(killed, legacy), () => Fixture(killed, operations, () => H.Delete(operations)));
            }
        }
    }

    private static void StopIdentity(Action<bool, string> check)
    {
        var stop = typeof(TimerControl).Assembly.GetType("RooIndustries.Optimization.ProcessOutput.ProcessStop");
        var failure = stop?.GetProperty("IdentityFailureForTest", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static);
        var copy = Path.Combine(H.Local, H.Name("identity") + Path.GetExtension(Environment.ProcessPath));
        File.Copy(Environment.ProcessPath!, copy);
        using var live = H.Start(["--timer-worker-fake"]);
        var created = live.StartTime.ToUniversalTime().ToFileTimeUtc();
        string Open(string image)
        {
            if (stop is null) return "no shared stop";
            object?[] arguments = [live.Id, created, 1L, image, null, 0];
            var result = stop.GetMethod("Open")!.Invoke(null, arguments);
            (arguments[4] as IDisposable)?.Dispose();
            return result + " " + arguments[5];
        }
        Exception? identityFailure = null;
        try
        {
            var different = Open(copy);
            check(different == "Different 0" && !live.HasExited, "A live process whose image is a different file is reported as a different process: " + different);
            failure?.SetValue(null, 13);
            string failed;
            try { failed = Open(@"\\?\" + Environment.ProcessPath); }
            finally { failure?.SetValue(null, 0); }
            check(failure is not null && failed == "Error 13" && !live.HasExited, "A file identity read that fails with Windows error 13 stays that error: " + failed);
            var same = Open(@"\\?\" + Environment.ProcessPath);
            check(same == "Running 0", "The same file under another spelling is the same process: " + same);
        }
        catch (Exception error) { identityFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(identityFailure, "process identity check", () => Ending(killed, live), () => Fixture(killed, copy, () => File.Delete(copy)));
        }
    }

    private static void TimerUnverified(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        static string Receipt(string folder, int processId, string start)
        {
            var node = System.Text.Json.Nodes.JsonNode.Parse(WorkerState(folder, processId, start == "zero" ? 0 : -1, Environment.ProcessPath!))!.AsObject();
            if (start == "omitted") foreach (var name in node.Select(pair => pair.Key).Where(key => key.Equals("CreationTime", StringComparison.OrdinalIgnoreCase)).ToArray()) node.Remove(name);
            return node.ToJsonString();
        }
        foreach (var start in new[] { "negative", "zero", "omitted" })
        {
            var control = Path.Combine(H.Local, H.Name("unverified"));
            Directory.CreateDirectory(control);
            var roots = TimerControl.RootsOf(control);
            var stateFile = Path.Combine(roots.State, "session.json");
            using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
            Exception? workerFailure = null;
            try
            {
                File.WriteAllText(stateFile, Receipt(roots.Control, worker.Id, start));
                Exception? failure = null;
                try { typeof(TimerControl).GetMethod("Stop", flags, [typeof(TimerControl.Roots)])!.Invoke(null, [roots]); }
                catch (System.Reflection.TargetInvocationException error) { failure = error.InnerException; }
                var retired = File.Exists(Path.Combine(control, "retired.json"));
                check(failure is not null && !retired && File.Exists(stateFile) && !worker.HasExited, "A timer worker recorded with a " + start + " start time is not treated as stopped: " + failure?.Message);
            }
            catch (Exception error) { workerFailure = error; throw; }
            finally
            {
                var killed = new List<Exception>();
                Cleanup(workerFailure, "check for a timer worker recorded with a " + start + " start time", () => Ending(killed, worker), () => Fixture(killed, control, () => H.Delete(control)));
            }
            var operations = Path.Combine(H.Local, H.Name("unverifiedlegacy"));
            var timer = Path.Combine(operations, OperationsFolder.TimerFolder);
            Directory.CreateDirectory(timer);
            using var legacy = H.Start(["--timer-worker-fake", "--timer-worker"]);
            Exception? legacyFailure = null;
            try
            {
                File.WriteAllText(Path.Combine(timer, "session.json"), Receipt(PolicyRootSecurity.Normalize(timer), legacy.Id, start));
                Exception? failure = null;
                var ended = false;
                try { ended = TimerControl.EndLegacyWorker(operations, null); } catch (Exception error) { failure = error; }
                check(failure is not null && !ended && !legacy.HasExited, "A legacy timer worker recorded with a " + start + " start time stops the move and keeps running: " + failure?.Message);
            }
            catch (Exception error) { legacyFailure = error; throw; }
            finally
            {
                var killed = new List<Exception>();
                Cleanup(legacyFailure, "check for a legacy timer worker recorded with a " + start + " start time", () => Ending(killed, legacy), () => Fixture(killed, operations, () => H.Delete(operations)));
            }
        }
    }

    private static void TimerUnwind(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var id = H.Name("unwind");
        var root = Path.Combine(H.Local, id);
        var timer = Path.Combine(root, "operations", OperationsFolder.TimerFolder);
        var prefix = "RooIndustriesDfScratch.Unwind.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        var state = Path.Combine(H.Local, H.Name("unwindstate"));
        var started = typeof(TimerControl).GetProperty("WorkerStartedForTest", flags);
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
        int? debug = null;
        Exception? unwindFailure = null;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", prefix);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "1");
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        try
        {
            var session = WorkerState(PolicyRootSecurity.Normalize(timer), worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!);
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"), (@"operations\windows-timer\session.json", session));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            RooIndustriesProcessFixture.Allow(worker.Handle, 0x101000);
            debug = RooIndustriesProcessFixture.SetDebug(false);
            started?.SetValue(null, (Func<Microsoft.Win32.SafeHandles.SafeProcessHandle, int, int>)((_, _) => throw new InvalidOperationException("The timer restart was attempted.")));
            Exception? failure = null;
            try { PolicyRootSecurity.Secure(root, DataFolder.Kind); } catch (Exception error) { failure = error; }
            finally { RooIndustriesProcessFixture.RestoreDebug(debug.Value); debug = null; started?.SetValue(null, null); }
            check(failure is System.ComponentModel.Win32Exception { NativeErrorCode: 5 } && !worker.HasExited, "A data folder move whose timer worker cannot be ended stops with that error: " + failure?.Message);
            check(Enabled(task), "The governor task that move disabled is turned back on");
            var record = typeof(DataFolder).GetMethod("Load", flags)!.Invoke(null, [PolicyRootSecurity.MarkerName(root)]);
            check(record?.GetType().GetProperty("Timer")?.GetValue(record) is true, "That move keeps a record to start the timer again, because the worker it ended stops later");
        }
        catch (Exception error) { unwindFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(unwindFailure, "timer restart unwind check",
                () => { if (debug is { } attributes) RooIndustriesProcessFixture.RestoreDebug(attributes); },
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null),
                () => Ending(killed, worker),
                () => H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F"),
                () => Fixture(killed, root, () => File.Delete(xml), () => H.Forget(root), () => H.Delete(root), () => H.Delete(state), () => H.Sweep(id)));
        }
    }

    private static void TimerResume(Action<bool, string> check)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static;
        var id = H.Name("resume");
        var root = Path.Combine(H.Local, id);
        var operations = PolicyRootSecurity.Normalize(Path.Combine(root, "operations"));
        var state = Path.Combine(H.Local, H.Name("resumestate"));
        var marker = PolicyRootSecurity.MarkerName(root);
        var started = typeof(TimerControl).GetProperty("WorkerStartedForTest", flags);
        var local = typeof(BrandCompatibility).GetField("_local", flags)!;
        var known = local.GetValue(null);
        var starts = 0;
        object? Record() => typeof(DataFolder).GetMethod("Load", flags)!.Invoke(null, [marker]);
        void Interrupt()
        {
            using var key = Registry.LocalMachine.CreateSubKey(DataFolder.SuspendKey, true);
            key.SetValue(marker, JsonSerializer.Serialize(new { tasks = Array.Empty<string>(), timer = true, operations }));
        }
        using var worker = H.Start(["--timer-worker-fake", "--timer-worker"]);
        Exception? resumeFailure = null;
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", state);
        Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", "0");
        try
        {
            Legacy(root, ("A.txt", "A"));
            PolicyRootSecurity.Secure(root, DataFolder.Kind);
            started?.SetValue(null, (Func<Microsoft.Win32.SafeHandles.SafeProcessHandle, int, int>)((_, _) => { starts++; throw new InvalidOperationException("The timer start was attempted."); }));
            Directory.CreateDirectory(state);
            File.WriteAllText(Path.Combine(state, "session.json"), WorkerState(Path.Combine(operations, OperationsFolder.TimerFolder), worker.Id, worker.StartTime.ToUniversalTime().ToFileTimeUtc(), Environment.ProcessPath!));
            Interrupt();
            DataFolder.ResumeInterrupted(root);
            check(Record() is null && starts == 0 && !worker.HasExited, "A record left by an interrupted setup is cleared when the timer already runs");
            worker.Kill(); if (!worker.WaitForExit(10000)) throw new TimeoutException("The fake timer worker did not exit within 10 s (" + RooIndustriesJobChild.Ended(worker) + ")");
            Interrupt();
            TimerControl.HostsWorker = false;
            DataFolder.ResumeInterrupted(root);
            check(Record() is not null && starts == 0, "The app's own process keeps the record and does not start the timer");
            TimerControl.HostsWorker = true;
            DataFolder.ResumeInterrupted(root);
            check(Record() is not null && starts == 1, "The helper starts the timer and keeps the record when that fails");
            var counted = started?.GetValue(null);
            started?.SetValue(null, (Func<Microsoft.Win32.SafeHandles.SafeProcessHandle, int, int>)((_, id) => { RooIndustriesProcessFixture.KeepClosing(id, 7000); throw new InvalidOperationException("The timer start was attempted."); }));
            Exception? closing = null;
            try { TimerControl.StartAfterMove(operations); } catch (Exception error) { closing = error; }
            started?.SetValue(null, counted);
            check(closing is InvalidOperationException { Message: "The timer start was attempted." }, "A timer start that fails while its worker is already closing keeps its own reason: " + closing?.Message);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", Path.Combine(operations, OperationsFolder.TimerFolder));
            var store = new WindowsControlStore();
            var timer = new ControlAddress("timer", "system", "half-millisecond");
            File.Delete(Path.Combine(state, "session.json"));
            check(store.Read(timer).LostLease, "A timer that is waiting to start again still counts as owned, so undoing it writes the change");
            local.SetValue(null, root);
            store.Write(store.Read(timer), ControlValues.From(false));
            check(Record() is null && starts == 1 && !store.Read(timer).LostLease, "Turning off a waiting timer works the first time and does not start it");
            DataFolder.ResumeInterrupted(root);
            check(Record() is null && starts == 1, "Turning the timer off clears the record, so the next start leaves the timer off");
        }
        catch (Exception error) { resumeFailure = error; throw; }
        finally
        {
            var killed = new List<Exception>();
            Cleanup(resumeFailure, "timer resume check",
                () => local.SetValue(null, known),
                () => TimerControl.HostsWorker = true,
                () => started?.SetValue(null, null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_SPLIT_TOKEN", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_CONTROL", null),
                () => Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_TIMER_STATE", null),
                () => Ending(killed, worker),
                () => Fixture(killed, root, () => H.Forget(root), () => H.Delete(root), () => H.Delete(state), () => H.Sweep(id)));
        }
    }

    private static void SuspendResume(Action<bool, string> check)
    {
        var id = H.Name("suspend");
        var root = Path.Combine(H.Local, id);
        var prefix = "RooIndustriesDfScratch.Quiesce.";
        using var identity = WindowsIdentity.GetCurrent();
        var rules = new ProcessPolicyStore(Path.Combine(root, "process-rules"));
        var suffix = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(identity.User!.Value + "|" + rules.Root.ToUpperInvariant())))[..20];
        var task = prefix + suffix;
        var xml = Path.Combine(Path.GetTempPath(), task + ".xml");
        Process? child = null;
        Exception? failure = null;
        using (var existing = Registry.LocalMachine.OpenSubKey(DataFolder.SuspendKey)) check(existing is null, "The paused move starts with no SuspendedForMove key");
        try
        {
            Legacy(root, ("A.txt", "A"), (@"process-rules\rules\rule.json", "{}"));
            File.WriteAllText(xml, ScenarioTaskXml(identity), System.Text.Encoding.Unicode);
            check(H.Run("schtasks.exe", "/Create /TN \"" + task + "\" /XML \"" + xml + "\" /F").Exit == 0 && Enabled(task), "The scenario's own governor-style task exists and is enabled");
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix, ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "30000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached" };
            child = H.Start(["--child-secure-data", root], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(root) && !child.HasExited && clock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline) Thread.Sleep(100);
            if (Directory.Exists(root))
            {
                var running = !child.HasExited;
                var missed = "The migration " + (running ? "did not move the data folder aside within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s" : "exited before it moved the data folder aside") + " (" + RooIndustriesJobChild.Ended(child) + ")";
                throw running ? new TimeoutException(missed) : new InvalidOperationException(missed);
            }
            check(!Enabled(task), "The migration disables the task while it moves the folder");
            child.Kill(true); if (!child.WaitForExit(10000)) throw new TimeoutException("The killed migration did not exit within 10 s (" + RooIndustriesJobChild.Ended(child) + ")");
            check(!Enabled(task), "A killed migration leaves the task disabled until the next start");
            check(LastRunYear(task) < 2000, "The task has not run yet");
            var again = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(again.Exit == 0 && PolicyRootSecurity.Problem(root, DataFolder.Kind) is null, "The next start finishes the migration: " + again.Output);
            check(Enabled(task), "The next start enables the task that the killed migration had disabled");
            check(LastRunYear(task) >= 2026, "The next start also starts that task again instead of waiting for its next trigger (last run year " + LastRunYear(task) + ")");
            using (var suspended = Registry.LocalMachine.OpenSubKey(DataFolder.SuspendKey))
                check(suspended is null, "Finishing the paused move leaves no SuspendedForMove key behind");
            var second = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(second.Exit == 0 && Enabled(task), "Starting again does not change the task");
            H.Run("schtasks.exe", "/Change /TN \"" + task + "\" /DISABLE");
            var third = H.Child(["--child-secure-data", root, "--resume"], new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_GOVERNOR_TASK_PREFIX"] = prefix });
            check(third.Exit == 0 && !Enabled(task), "A task the user disabled on their own is not enabled by a later start");
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            string? state = null;
            var running = true;
            try
            {
                state = child is { HasExited: false } ? RooIndustriesJobChild.Ended(child) : null;
                running = child is { HasExited: false };
            }
            catch (Exception error) { state = "it could not be ended: " + error.Message; }
            child?.Dispose();
            if (running)
                Cleanup(failure, "suspend and resume check",
                    () => H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F"),
                    () => throw new TimeoutException("The migration child did not stop, so the fixture is kept: " + id + " (" + state + ")"));
            else
                Cleanup(failure, "suspend and resume check",
                    () => H.Run("schtasks.exe", "/Delete /TN \"" + task + "\" /F"),
                    () => File.Delete(xml), () => H.Forget(root), () => H.Delete(root), () => H.Sweep(id));
        }
    }

    private static int LastRunYear(string task)
    {
        var (_, output) = H.Run("powershell.exe", "-NoProfile -NonInteractive -Command \"(Get-ScheduledTaskInfo -TaskName '" + task + "').LastRunTime.Year\"");
        return int.TryParse(output.Trim(), out var year) ? year : -1;
    }

    private static bool Enabled(string task)
    {
        var (exit, output) = H.Run("schtasks.exe", "/Query /TN \"" + task + "\" /XML");
        return exit == 0 && !System.Text.RegularExpressions.Regex.IsMatch(output, "(?s)<Settings>.*?<Enabled>false</Enabled>.*?</Settings>");
    }

    private static void RootResolution(Action<bool, string> check)
    {
        var id = H.Name("resolve");
        var selection = Path.Combine(H.Local, id);
        var legacy = Path.Combine(selection, BrandCompatibility.LegacyDataFolder);
        var current = Path.Combine(selection, "RooIndustriesOptimizationSuite");
        Exception? failure = null;
        try
        {
            Legacy(legacy, ("A.txt", "A"), ("settings.json", "{}"));
            var env = new Dictionary<string, string> { ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_MS"] = "8000", ["ROO_INDUSTRIES_TEST_MIGRATION_PAUSE_AT"] = "detached" };
            using var first = H.Start(["--child-secure-data", legacy], env);
            var clock = Stopwatch.StartNew();
            while (Directory.Exists(legacy) && !first.HasExited && clock.ElapsedMilliseconds < RooIndustriesJobChild.ChildDeadline) Thread.Sleep(50);
            check(!Directory.Exists(legacy) && !first.HasExited, "The first launch is in the middle of moving the legacy data folder" + (!Directory.Exists(legacy) && !first.HasExited ? "" : " (" + RooIndustriesJobChild.Ended(first) + ")"));
            var resolved = H.Child(["--child-resolve", selection]);
            check(resolved.Output == "ROOT " + legacy, "A second launch during the migration still resolves the legacy data folder: " + resolved.Output);
            var second = H.Child(["--child-secure-data", resolved.Output["ROOT ".Length..]]);
            if (!first.WaitForExit(RooIndustriesJobChild.ChildDeadline)) throw new TimeoutException("The first launch did not finish within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s (" + RooIndustriesJobChild.Ended(first) + ")");
            check(second.Exit == 0 && second.Output.Contains("SECURED migrated=False") && !Directory.Exists(current), "A second launch waits for the first and does not create a second data folder: " + second.Output);
            var plantedSelection = Path.Combine(H.Local, id + "-planted");
            var plantedLegacy = Path.Combine(plantedSelection, BrandCompatibility.LegacyDataFolder);
            Directory.CreateDirectory(plantedSelection);
            var plant = H.Standard("plant", plantedSelection, BrandCompatibility.LegacyDataFolder + @".legacy-planted\x.txt|planted", BrandCompatibility.LegacyDataFolder + @".secure-planted\.migrating|{""id"":""x"",""source"":""" + plantedLegacy.Replace("\\", "\\\\") + @""",""started"":""2026-01-01T00:00:00Z""}");
            check(plant == "PLANTED", "A standard user plants folders named like migration leftovers: " + plant);
            check(BrandCompatibility.DataRoot(plantedSelection) == Path.Combine(plantedSelection, "RooIndustriesOptimizationSuite"), "Folders a standard user planted with leftover names do not move the data folder to the legacy name");
            H.Delete(plantedSelection);
            check(H.Read(Path.Combine(legacy, "A.txt")) == "A" && PolicyRootSecurity.Problem(legacy, DataFolder.Kind) is null, "The data folder keeps its data");
            check(PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(legacy)) && !PolicyRootSecurity.Marked(PolicyRootSecurity.MarkerName(current)), "Only one data folder is marked");
        }
        catch (Exception error) { failure = error; throw; }
        finally
        {
            Cleanup(failure, "data folder resolution check", () => H.Forget(legacy, current), () => H.Delete(selection), () => H.Sweep(id));
        }
    }
}
