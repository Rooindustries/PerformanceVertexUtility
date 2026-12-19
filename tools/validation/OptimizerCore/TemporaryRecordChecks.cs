using System.Diagnostics;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class TemporaryRecordChecks
{
    public static void Run(Action<bool, string> check)
    {
        var label = "roo-industries-temporary-records-" + Guid.NewGuid().ToString("N");
        var parent = Path.Combine(Path.GetTempPath(), label);
        var store = new ProcessPolicyStore(Path.Combine(parent, "process-rules"));
        using var probeJob = H.Job(["--probe-ready"]);
        var probe = probeJob.Process;
        Exception? probeFailure = null;
        try
        {
            H.Ready(probeJob);
            var engine = new ProcessControlEngine(_ => false);
            (string Preview, string Hash, string Journal) Review(string folder, string priority)
            {
                var directory = Path.Combine(parent, "operations", folder);
                var preview = Path.Combine(directory, "preview.json");
                var desired = new Dictionary<string, JsonElement>
                {
                    ["cpuPriority"] = JsonSerializer.SerializeToElement(priority),
                };
                OperationFiles.Write(preview, engine.Preview(probe.Id, desired));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            }
            string Strand(string journal, int seconds)
            {
                var temporary = OperationFiles.TemporaryPath(journal);
                File.Move(journal, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
                return temporary;
            }

#if GOVERNOR_TEST_HOOKS
            var raced = Path.Combine(parent, "raced", "journal.json");
            bool Raced(int listing, Func<bool> look)
            {
                OperationFiles.Write(raced, new { status = "applied" });
                var published = Strand(raced, -30);
                var seen = 0;
                OperationFiles.Listing = full =>
                {
                    if (!string.Equals(full, raced, StringComparison.OrdinalIgnoreCase) || ++seen != listing) return;
                    File.Move(published, raced);
                };
                Exception? recordFailure = null;
                try
                {
                    return look();
                }
                catch (FileNotFoundException) { return false; }
                catch (Exception error)
                {
                    recordFailure = error;
                    throw;
                }
                finally
                {
                    try
                    {
                        OperationFiles.Listing = null;
                        File.Delete(raced);
                    }
                    catch (Exception error) when (recordFailure is not null)
                    {
                        throw new AggregateException("The temporary record checks failed and their cleanup was not complete.", recordFailure, error);
                    }
                }
            }
            check(Raced(1, () => OperationFiles.WriteStarted<JsonElement>(raced)),
                "A record another reader publishes while the shared check looks for it is still found");
            check(Raced(1, () => OperationFiles.Read<JsonElement>(raced).ValueKind == JsonValueKind.Object),
                "A record another reader publishes while the shared reader looks for it is still read");
            check(Raced(2, () => OperationFiles.Read<JsonElement>(raced).ValueKind == JsonValueKind.Object),
                "A record another reader publishes while the shared reader tries to recover it is still read");
#endif

            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var inherited = Review("adopt-" + Guid.NewGuid().ToString("N"), "BelowNormal");
            engine.Adopt(inherited.Preview, inherited.Hash, inherited.Journal);
            Strand(inherited.Journal, -30);
            var refused = false;
            try { engine.Adopt(inherited.Preview, inherited.Hash, inherited.Journal); }
            catch (InvalidDataException) { refused = true; }
            check(refused, "Adopt refuses a control whose record was left under a temporary name, not record it again");

            probe.PriorityClass = ProcessPriorityClass.Normal;
            var once = Review("process-" + Guid.NewGuid().ToString("N"), "BelowNormal");
            engine.Apply(once.Preview, once.Hash, once.Journal);
            var temporary = Strand(once.Journal, 600);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Disposable claimed rule", Enabled = true, MatchMode = "path", ExecutableHash = null,
                ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
                Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("AboveNormal") },
            };
            string? Refusal()
            {
                try { store.Save(rule); }
                catch (InvalidOperationException error) { return error.Message; }
                store.Delete(rule.RuleId);
                return null;
            }
            var unsure = Refusal();
            check(unsure?.Contains(OperationFiles.Finishing, StringComparison.Ordinal) == true,
                "A rule over a control whose Apply once record is still being written is refused: the app can't tell yet"
                + " | got: " + unsure);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
            var held = Refusal();
            check(held?.StartsWith("Undo the Apply once change", StringComparison.Ordinal) == true,
                "A rule over a control whose Apply once record was left under a temporary name waits for that Undo"
                + " | got: " + held);

            var game = Path.Combine("game-session-" + Guid.NewGuid().ToString("N"), "session", "games");
            var session = Review(Path.Combine(game, probe.Id + "-0", "cpuPriority"), "AboveNormal");
            engine.Apply(session.Preview, session.Hash, session.Journal);
            Strand(session.Journal, -30);
            var undone = engine.RestoreApplyOnce(once.Journal, parent, null);
            probe.Refresh();
            var after = probe.PriorityClass.ToString();
            check(undone.Status == "restored" && undone.Changes.Single().Status == "restored" && after == "Normal",
                "Undo of an Apply once change first puts back a game session change under a temporary name | got: "
                + undone.Status + " " + undone.Changes.Single().Status + " " + after);

#if GOVERNOR_TEST_HOOKS
            var sessions = Path.Combine(parent, "backend", "state", "game-tune-sessions");
            var first = Directory.CreateDirectory(Path.Combine(sessions, "first")).FullName;
            var second = Directory.CreateDirectory(Path.Combine(sessions, "second")).FullName;
            var removed = false;
            OperationFiles.Listing = path =>
            {
                if (removed || Path.GetFileName(path) != "session.json") return;
                Directory.Delete(Path.GetDirectoryName(path) == first ? second : first);
                removed = true;
            };
            try
            {
                store.Save(rule, parent);
                check(removed, "A session removed after listing its directory does not prevent saving a rule");
                store.Delete(rule.RuleId);
            }
            finally { OperationFiles.Listing = null; }
#endif
            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var settings = Path.Combine(parent, "settings");
            var backup = Path.Combine(settings, "process-profile-backup.json");
            var pointer = Path.Combine(settings, "process-profile-recovery.json");
            var id = Guid.NewGuid().ToString("N");
            var snapshot = new
            {
                processId = probe.Id, executablePath = Environment.ProcessPath, originalPriorityClass = "Normal",
                capturedAtUtc = DateTime.UtcNow.ToString("o"),
                processStartTimeUtc = probe.StartTime.ToUniversalTime().ToString("o"),
            };
            var profile = new
            {
                actionId = "performance.applyProfile", backupId = id, dryRun = false, snapshots = new[] { snapshot },
            };
            OperationFiles.Write(backup, profile);
            OperationFiles.Write(pointer, new { path = backup, id });
            foreach (var record in new[] { pointer, backup })
            {
                Strand(record, -30);
                var limited = Refusal();
                check(limited?.StartsWith("Undo the Background priorities change", StringComparison.Ordinal) == true,
                    "A rule over a control Background priorities changed is refused with " + Path.GetFileName(record)
                    + " left under a temporary name | got: " + limited);
            }
        }
        catch (Exception error)
        {
            probeFailure = error;
            throw;
        }
        finally
        {
            try
            {
                if (!probe.HasExited) probe.Kill();
                var exited = probe.WaitForExit(10000);
                Exception? runFailure = null;
                try
                {
                    if (Directory.Exists(parent)) Directory.Delete(parent, true);
                    using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
                    var marker = PolicyRootSecurity.MarkerName(store.Root);
                    markers?.DeleteValue(marker, false);
                    markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
                }
                catch (Exception error)
                {
                    runFailure = error;
                    throw;
                }
                finally
                {
                    try
                    {
                        if (!exited) probeJob.Stop("The probe did not exit 10 s after it was ended");
                    }
                    catch (Exception error) when (runFailure is not null)
                    {
                        throw new AggregateException("The temporary record checks failed and their cleanup was not complete.", runFailure, error);
                    }
                }
            }
            catch (Exception error) when (probeFailure is not null)
            {
                throw new AggregateException("The temporary record checks failed and their cleanup was not complete.", probeFailure, error);
            }
        }

        check(!Directory.Exists(parent), "Temporary record validation removes its process, rules and records");
    }
}
