using Microsoft.Win32;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

internal static class ProfilePointerChecks
{
    private const string Finishing = "The apply is still finishing. Restore will be offered once it's done.";

    private sealed record Folder(LiveDataService Service, string Settings, string Pointer, string Apply, string Generation, string Backup);

    public static async Task Run(List<string> failures, string fixture, string repo, OptimizerService operations)
    {
        var index = 0;
        Folder Fresh()
        {
            var settings = Path.Combine(fixture, "profile-settings-" + ++index);
            var generation = Guid.NewGuid().ToString("N");
            var backup = Path.Combine(settings, "process-profile-backups", generation, "backup.json");
            return new(new LiveDataService(new BackendLocator(), settings), settings, Path.Combine(settings, "process-profile-recovery.json"),
                Path.Combine(settings, "process-profile-apply.json"), generation, backup);
        }
        async Task Case(string message, Func<Task<(bool Passed, string Got)>> body)
        {
            (bool Passed, string Got) outcome;
            try { outcome = await body(); }
            catch (Exception error) { outcome = (false, error.GetType().Name + ": " + error.Message); }
            Console.WriteLine((outcome.Passed ? "PASS " : "FAIL ") + message + (outcome.Passed ? "" : " | got: " + outcome.Got));
            if (!outcome.Passed) failures.Add(message);
        }
        static void Backup(Folder folder)
        {
            var snapshots = new[] { new { processId = 1 } };
            OperationFiles.Write(folder.Backup, new
            {
                actionId = "performance.applyProfile", backupId = folder.Generation, profileId = "fixture", dryRun = false, snapshots,
            });
        }

        static bool StillFinishing<T>(string path)
        {
            try { OperationFiles.Read<T>(path); }
            catch (OperationStillFinishingException error) { return error.Message == OperationFiles.Finishing; }
            return false;
        }

        await Case("A profile restore point saved only under its temporary name keeps Restore pending and refuses a new Apply", async () =>
        {
            var folder = Fresh();
            Strand(folder.Pointer, new ProcessProfileRecovery(folder.Backup, folder.Generation), 600);
            var pending = StillFinishing<ProcessProfileRecovery>(folder.Pointer) &&
                folder.Service.ProcessProfileRestorePending && !folder.Service.ProcessProfileApplyFinishing;
            var refused = await folder.Service.ApplyProcessProfileResultAsync();
            return (pending && refused.Error == "Restore the last change first" && !File.Exists(folder.Apply), pending + " " + refused.Error);
        });

        await Case("A profile apply saved only under its temporary name shows as still finishing and refuses a new Apply", async () =>
        {
            var folder = Fresh();
            Strand(folder.Apply, new ProcessProfileApplyJournal(folder.Backup, folder.Generation), 600);
            var finishing = StillFinishing<ProcessProfileApplyJournal>(folder.Apply) &&
                folder.Service.ProcessProfileRestorePending && folder.Service.ProcessProfileApplyFinishing;
            var waited = await folder.Service.ApplyProcessProfileResultAsync();
            return (finishing && waited.Error == OperationFiles.Finishing, finishing + " " + waited.Error);
        });

        await Case("An apply whose record is left under its temporary name says it is still finishing", async () =>
        {
            var folder = Fresh();
            var script = Path.Combine(fixture, "backend", "scripts", "Apply-ProcessProfile.ps1");
            File.WriteAllText(script, "param([switch]$ConfirmApply,[string]$Preset,[string]$RecoveryJournal,"
                + "[string]$RecoveryGeneration)\n"
                + ". (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')\n"
                + "Move-Item -LiteralPath $RecoveryJournal -Destination (New-RooIndustriesTemporaryPath $RecoveryJournal)\n"
                + "'{\"schemaVersion\":1,\"status\":\"completed\",\"data\":null}'\n");
            try
            {
                var applied = await folder.Service.ApplyProcessProfileResultAsync();
                return (applied.Error?.Contains(Finishing, StringComparison.Ordinal) == true, applied.Error ?? "no error");
            }
            finally { File.Delete(script); }
        });

        await Case("A locked apply keeps Restore pending, blocks Apply and recovers the original backup when released", async () =>
        {
            var folder = Fresh();
            Backup(folder);
            var temporary = Strand(folder.Apply, new ProcessProfileApplyJournal(folder.Backup, folder.Generation), -30);
            var message = OperationFiles.Finishing + " (process-profile-apply.json)";
            using (File.Open(temporary, FileMode.Open, FileAccess.Read, FileShare.None))
            {
                try { OperationFiles.Read<ProcessProfileApplyJournal>(folder.Apply); return (false, "read a locked journal"); }
                catch (OperationStillFinishingException error) when (error.Message == message) { }
                var pending = folder.Service.ProcessProfileRecovery is null && folder.Service.ProcessProfileRestorePending
                    && folder.Service.ProcessProfileApplyFinishing;
                var refused = await folder.Service.ApplyProcessProfileResultAsync();
                if (!pending || refused.Error != message || File.Exists(folder.Apply) ||
                    File.Exists(Path.Combine(folder.Settings, "process-profile-operation-generation.json")))
                    return (false, pending + " " + refused.Error);
            }
            var recovery = folder.Service.ProcessProfileRecovery;
            return (recovery?.Path == folder.Backup && File.Exists(folder.Pointer), recovery?.Path ?? "none");
        });

        await Case("A locked launch profile keeps the list pending and blocks both checks for a second save", async () =>
        {
            var generation = DataGeneration.Current;
            var storage = await operations.EnsureStorageAsync();
            if (DataGeneration.Current != generation) throw new InvalidOperationException("Preparing the app's own folder counted as a Windows change");
            var id = Guid.NewGuid().ToString("N");
            var root = Path.Combine(storage, "launch-profile-" + id);
            var plan = new ProtectedSessionPreview
            {
                SchemaVersion = 1, OperationId = id, Owner = OperationOwner.Current(),
                Launcher = new(4, "1", Path.Combine(fixture, "launcher.exe")), LauncherHash = new string('A', 64),
                GamePath = Path.Combine(fixture, "game.exe"), GameHash = new string('B', 64), GameLength = 1,
                GameModifiedAtUtc = DateTime.UtcNow, TopologyHash = new string('C', 64), OriginalAffinity = new(0, "0x1"),
                Controls = new() { ["cpuPriority"] = System.Text.Json.JsonSerializer.SerializeToElement("High") },
                OriginalLaunchSettings = new() { ImageKeyExisted = false, OptionsKeyExisted = false, Values = new() },
                LauncherChanges = null, AcceptLauncherScope = true,
            };
            var saved = Path.Combine(root, "reviewed-preview.json");
            OperationFiles.Write(saved, plan);
            var temporary = Strand(Path.Combine(root, "profile.json"), new LaunchProfile(1, id, plan.Owner, true, OperationFiles.HashFile(saved)), -30);
            var next = plan with { OperationId = Guid.NewGuid().ToString("N") };
            var preview = Path.Combine(fixture, "game-review.json");
            OperationFiles.Write(preview, next);
            var review = new GameSessionReview(next, preview, OperationFiles.HashFile(preview), Path.Combine(fixture, "session"));
            var script = Path.Combine(fixture, "backend", "scripts", "Invoke-ProtectedGameSession.ps1");
            File.WriteAllText(script, "'{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"taskName\":\"fixture\",\"registered\":true}}'");
            var listed = false;
            var blocked = false;
            var refused = false;
            try
            {
                using var held = File.Open(temporary, FileMode.Open, FileAccess.Read, FileShare.None);
                try { await operations.ReadLaunchProfilesAsync(); } catch (OperationStillFinishingException) { listed = true; }
                try { operations.RequireNoLaunchProfile(next); } catch (OperationStillFinishingException) { blocked = true; }
                try { await operations.SaveLaunchProfileAsync(review); } catch (OperationStillFinishingException) { refused = true; }
            }
            finally { File.Delete(script); }
            var profiles = await operations.ReadLaunchProfilesAsync();
            return (listed && blocked && refused && profiles.Length == 1 && profiles[0].Profile.ProfileId == id && profiles[0].Profile.Enabled,
                $"list pending {listed}, start blocked {blocked}, save refused {refused}, profiles {profiles.Length}");
        });

        await Case("An interrupted apply whose record was left under its temporary name still offers Restore", () =>
        {
            var folder = Fresh();
            Backup(folder);
            Strand(folder.Apply, new ProcessProfileApplyJournal(folder.Backup, folder.Generation), -30);
            var recovered = folder.Service.ProcessProfileRecovery;
            var offered = recovered?.Path == folder.Backup && File.Exists(folder.Pointer) && !folder.Service.ProcessProfileApplyFinishing;
            return Task.FromResult((offered, recovered?.Path ?? "none"));
        });

        foreach (var (seconds, state) in new[] { (-30, "left"), (600, "still being saved") })
            await Case("A restore point whose backup is " + state + " under its temporary name keeps Restore", () =>
            {
                var folder = Fresh();
                OperationFiles.Write(Path.Combine(folder.Settings, "process-profile-operation-generation.json"), new RecoveryOperationGeneration(folder.Generation));
                Backup(folder);
                OperationFiles.Write(folder.Pointer, new ProcessProfileRecovery(folder.Backup, folder.Generation, folder.Generation));
                var temporary = OperationFiles.TemporaryPath(folder.Backup);
                File.Move(folder.Backup, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
                var kept = folder.Service.ProcessProfileRecovery;
                return Task.FromResult((kept?.Path == folder.Backup && File.Exists(folder.Pointer), kept?.Path ?? "none"));
            });

        await Case("A backup an earlier version left under its temporary name asks before Restore, then the real rollback reads it", async () =>
        {
            var folder = Fresh();
            var rollback = Path.Combine(fixture, "backend", "scripts", "Restore-ProcessProfileBackup.ps1");
            File.Copy(Path.Combine(repo, "backend", "scripts", "Restore-ProcessProfileBackup.ps1"), rollback, true);
            Directory.CreateDirectory(Path.GetDirectoryName(folder.Backup)!);
            File.Copy(Path.Combine(repo, "backend", "samples", "process-profile-backup.sample.json"), folder.Backup);
            File.SetCreationTimeUtc(folder.Backup, DateTime.UtcNow.AddMinutes(-10));
            const string sample = "sample-process-profile-backup-20260628-100000";
            OperationFiles.Write(Path.Combine(folder.Settings, "process-profile-operation-generation.json"), new RecoveryOperationGeneration(folder.Generation));
            OperationFiles.Write(folder.Pointer, new ProcessProfileRecovery(folder.Backup, sample, folder.Generation));
            var marker = PolicyRootSecurity.MarkerName(folder.Settings);
            var asked = 0;
            try
            {
                PolicyRootSecurity.Secure(folder.Settings, DataFolder.Kind);
                var temporary = OperationFiles.TemporaryPath(folder.Backup);
                File.Move(folder.Backup, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
                EarlierVersionConsent.Ask = _ => Task.FromResult(++asked > 1);
                var recovery = folder.Service.ProcessProfileRecovery!;
                var declined = await folder.Service.RestoreProcessProfileResultAsync(recovery);
                var untouched = File.Exists(temporary) && !File.Exists(folder.Backup);
                var confirmed = await folder.Service.RestoreProcessProfileResultAsync(recovery);
                var ran = confirmed.Value?.Contains("performance.rollbackProfile", StringComparison.Ordinal) == true && !File.Exists(temporary);
                return (asked == 2 && declined.Error == EarlierVersion.Refusal && untouched && ran,
                    "asked " + asked + " | declined: " + declined.Error + " | confirmed: " + confirmed.Error + " " + confirmed.Value?.Length);
            }
            finally
            {
                EarlierVersionConsent.Ask = null;
                File.Delete(rollback);
                using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
                markers?.DeleteValue(marker, false);
                markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
            }
        });
    }

    private static string Strand(string record, object value, int seconds)
    {
        OperationFiles.Write(record, value);
        var temporary = OperationFiles.TemporaryPath(record);
        File.Move(record, temporary);
        File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
        return temporary;
    }
}
