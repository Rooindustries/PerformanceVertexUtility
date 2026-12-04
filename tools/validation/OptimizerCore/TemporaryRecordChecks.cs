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
        try
        {
            probeJob.ReadLine(60000, "The ready probe");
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
                try { return look(); }
                catch (FileNotFoundException) { return false; }
                finally
                {
                    OperationFiles.Listing = null;
                    File.Delete(raced);
                }
            }
            check(Raced(1, () => OperationFiles.WriteStarted<JsonElement>(raced)),
                "A record another reader publishes while the shared check looks for it is still found");
            check(Raced(1, () => OperationFiles.Read<JsonElement>(raced).ValueKind == JsonValueKind.Object),
                "A record another reader publishes while the shared reader looks for it is still read");
            check(Raced(2, () => OperationFiles.Read<JsonElement>(raced).ValueKind == JsonValueKind.Object),
                "A record another reader publishes while the shared reader tries to recover it is still read");
#endif

            var unpublished = Path.Combine(parent, "unpublished", "journal.json");
            OperationFiles.Write(unpublished, new { status = "applied" });
            var stranded = Strand(unpublished, -30);
            check(OperationFiles.Read<JsonElement>(unpublished).GetProperty("status").GetString() == "applied" && !File.Exists(unpublished) && File.Exists(stranded),
                "A reader reads a record left under a temporary name where it lies and never publishes it");
            var typed = Path.Combine(parent, "typed", "journal.json");
            OperationFiles.Write(typed, new { status = "applied" });
            var typedOlder = Strand(typed, -30);
            OperationFiles.Write(typed, new { other = true });
            Strand(typed, -20);
            string? kept;
            using (OperationFiles.Lock(typed)) kept = OperationFiles.Read<Dictionary<string, string>>(typed)["status"];
            check(kept == "applied" && !File.Exists(typed) && File.Exists(typedOlder),
                "Taking the lock publishes nothing, and a typed read under it reads the newest record of its own type");
            var fresh = Path.Combine(parent, "fresh", "journal.json");
            OperationFiles.Write(fresh, new { status = "applied" });
            Strand(fresh, -30);
            OperationFiles.Write(fresh, new { status = "running" });
            Strand(fresh, 600);
            var finishing = false;
            using (OperationFiles.Lock(fresh))
            {
                try { OperationFiles.Read<JsonElement>(fresh); }
                catch (FileNotFoundException error) { finishing = error.Message == OperationFiles.Finishing; }
            }
            check(finishing && !File.Exists(fresh), "While a newer write may still be finishing, the lock publishes no older one and a read says it is still finishing");
            using (var other = OperationFiles.Lock(Path.Combine(parent, "other.json")))
            {
                var foreign = false;
                try { OperationFiles.Recover(typed, TimeSpan.Zero, _ => true, other); }
                catch (InvalidOperationException) { foreign = true; }
                check(foreign && !File.Exists(typed), "Only the lock for a record may publish it");
            }
            OperationFiles.Write(store.SettingsPath, new GovernorSettings(1, true));
            var pausedTemporary = OperationFiles.TemporaryPath(store.SettingsPath);
            File.Move(store.SettingsPath, pausedTemporary);
            File.SetLastWriteTimeUtc(pausedTemporary, DateTime.UtcNow.AddSeconds(-30));
            var pausedSeen = store.Paused() && !File.Exists(store.SettingsPath);
            File.Delete(pausedTemporary);
            check(pausedSeen, "A pause saved only under its temporary name still pauses the rule worker");
            var released = Path.Combine(parent, "released", "claim.json");
            OperationFiles.Write(released, new { queue = "old" });
            Strand(released, 0);
            OperationFiles.Write(released, new { queue = "current" });
            using (var releaseLease = OperationFiles.Lock(released)) OperationFiles.Delete(released, releaseLease);
            foreach (var left in OperationFiles.Temporaries(released).ToArray()) File.SetLastWriteTimeUtc(left, DateTime.UtcNow.AddSeconds(-30));
            check(!OperationFiles.WriteStarted<JsonElement>(released), "A release under the record's own lock leaves nothing a later reader accepts, a fresh leftover included");
            var wide = Path.Combine(parent, "wide.json");
            File.WriteAllText(wide, "{\"status\":\"applied\"}", System.Text.Encoding.Unicode);
            check(OperationFiles.Read<Dictionary<string, string>>(wide)["status"] == "applied", "A record saved as UTF-16 with its byte-order mark reads back");

            var listed = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Disposable listed rule", Enabled = false, MatchMode = "path", ExecutableHash = null,
                ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
                Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("BelowNormal") },
            };
            store.Save(listed);
            Strand(Path.Combine(store.RulesDirectory, listed.RuleId + ".json"), -30);
            check(store.ReadRules().Any(saved => saved.Rule.RuleId == listed.RuleId), "The saved rule list includes a rule left only under its temporary name");
            var renamed = listed with { RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current() with { Machine = "EARLIER-PC" } };
            var renamedPath = Path.Combine(store.RulesDirectory, renamed.RuleId + ".json");
            OperationFiles.Write(renamedPath, renamed);
            Strand(renamedPath, -30);
            var adopted = ProcessPolicyAdoption.Adopt(store.Root);
            check(adopted.Contains(Path.GetFileName(renamedPath)) && OperationFiles.Read<SavedProcessRule>(renamedPath).Owner == OperationOwner.Current(),
                "After the PC is renamed, a rule left only under its temporary name is kept for this Windows user");
            store.Delete(listed.RuleId);
            store.Delete(renamed.RuleId);
            var exclusions = Path.Combine(parent, "exclusions", "cleanup-exclusions.json");
            Directory.CreateDirectory(Path.GetDirectoryName(exclusions)!);
            var exclusionsTemporary = OperationFiles.TemporaryPath(exclusions);
            File.WriteAllText(exclusionsTemporary, "{}");
            File.SetLastWriteTimeUtc(exclusionsTemporary, DateTime.UtcNow.AddSeconds(600));
            string? exclusionsRead;
            try { exclusionsRead = new CleanupExclusionStore(exclusions).Read().Revision ?? "none saved"; }
            catch (FileNotFoundException error) { exclusionsRead = error.Message; }
            check(exclusionsRead == OperationFiles.Finishing, "Cleanup exclusions still being written are reported as still finishing, not read as none saved | got: " + exclusionsRead);
            var gpuSession = Path.Combine(parent, "gpu-session");
            using (var handles = new LaunchGpuHandles(gpuSession, null!, new RunningProcess(1, "1", Environment.ProcessPath!)))
            {
                var handoff = Path.Combine(gpuSession, "gpu-handles", "1-1.transfer.json");
                OperationFiles.Write(handoff, new { });
                Strand(handoff, -30);
                string? incomplete = null;
                try { handles.Receive(); }
                catch (InvalidDataException error) { incomplete = error.Message; }
                check(incomplete == "Incomplete GPU handle handoff.", "Retained GPU handoffs include one left only under its temporary name | got: " + incomplete);
            }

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
            check(!OperationFiles.Temporaries(session.Journal).Any() && !OperationFiles.Temporaries(once.Journal).Any(),
                "Once Undo has written its records under their own locks, no older copy is left under a temporary name");
            var repo = Path.Combine(parent, "repo");
            var governed = Path.Combine(repo, "backend", "state", "process-governor-sessions", "carried", "session.json");
            OperationFiles.Write(governed, new
            {
                restorable = true, status = "running",
                activeRestraints = new[] { new { snapshot = new
                {
                    processId = probe.Id, processName = probe.ProcessName + ".exe", executablePath = Environment.ProcessPath,
                    processStartTimeUtc = probe.StartTime.ToUniversalTime().ToString("o"), originalPriorityClass = "Normal", proposedPriorityClass = "BelowNormal",
                    controlChanges = new[] { new { control = "priorityClass", proposedValue = "BelowNormal" } },
                } } },
            });
            Strand(governed, -30);
            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            string? governedRefusal = null;
            try { GovernorClaims.RequireUnclaimed(rule, Path.Combine(parent, "governed-data"), repo); }
            catch (InvalidOperationException error) { governedRefusal = error.Message; }
            probe.PriorityClass = ProcessPriorityClass.Normal;
            check(governedRefusal?.Contains("Background limits", StringComparison.Ordinal) == true,
                "A rule over a control a Background limits session saved only under a temporary name holds is refused | got: " + governedRefusal);

            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var settings = Path.Combine(parent, "settings");
            var backup = Path.Combine(settings, "process-profile-backup.json");
            var pointer = Path.Combine(settings, "process-profile-recovery.json");
            var id = Guid.NewGuid().ToString("N");
            var snapshot = new
            {
                processId = probe.Id, executablePath = Environment.ProcessPath, originalPriorityClass = "Normal",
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
        finally
        {
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
            using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            var marker = PolicyRootSecurity.MarkerName(store.Root);
            markers?.DeleteValue(marker, false);
            markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
        }
        check(!Directory.Exists(parent), "Temporary record validation removes its process, rules and records");
    }
}
