using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

internal static class ProfilePointerChecks
{
    private const string Finishing = "The apply is still finishing. Restore will be offered once it's done.";

    private sealed record Folder(LiveDataService Service, string Settings, string Pointer, string Apply, string Generation, string Backup);

    public static async Task Run(Action<bool, string> check, string fixture)
    {
        var failures = new List<string>();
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

        await Case("A profile restore point saved only under its temporary name keeps Restore pending and refuses a new Apply", async () =>
        {
            var folder = Fresh();
            Strand(folder.Pointer, new ProcessProfileRecovery(folder.Backup, folder.Generation), 600);
            var pending = folder.Service.ProcessProfileRestorePending && !folder.Service.ProcessProfileApplyFinishing;
            var refused = await folder.Service.ApplyProcessProfileResultAsync();
            return (pending && refused.Error == "Restore the last change first" && !File.Exists(folder.Apply), pending + " " + refused.Error);
        });

        await Case("A profile apply saved only under its temporary name shows as still finishing and refuses a new Apply", async () =>
        {
            var folder = Fresh();
            Strand(folder.Apply, new ProcessProfileApplyJournal(folder.Backup, folder.Generation), 600);
            var finishing = folder.Service.ProcessProfileRestorePending && folder.Service.ProcessProfileApplyFinishing;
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

        check(failures.Count == 0, "Every profile record left under a temporary name keeps Restore" + string.Concat(failures.Select(item => "\n    " + item)));
    }

    private static void Strand(string record, object value, int seconds)
    {
        OperationFiles.Write(record, value);
        var temporary = OperationFiles.TemporaryPath(record);
        File.Move(record, temporary);
        File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
    }
}
