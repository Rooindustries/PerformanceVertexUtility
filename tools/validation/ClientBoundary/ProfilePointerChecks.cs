using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

internal static class ProfilePointerChecks
{
    private const string Finishing = "The apply is still finishing. Restore will be offered once it's done.";

    public static async Task Run(Action<bool, string> check, string fixture)
    {
        var settings = Path.Combine(fixture, "profile-settings");
        var service = new LiveDataService(new BackendLocator(), settings);
        var pointer = Path.Combine(settings, "process-profile-recovery.json");
        var apply = Path.Combine(settings, "process-profile-apply.json");
        var generation = Guid.NewGuid().ToString("N");
        var backup = Path.Combine(settings, "process-profile-backups", generation, "backup.json");
        string Strand(string record, object value, int seconds)
        {
            OperationFiles.Write(record, value);
            var temporary = OperationFiles.TemporaryPath(record);
            File.Move(record, temporary);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
            return temporary;
        }

        var stranded = Strand(pointer, new ProcessProfileRecovery(backup, Guid.NewGuid().ToString("N")), 600);
        var pending = service.ProcessProfileRestorePending && !service.ProcessProfileApplyFinishing;
        var refused = await service.ApplyProcessProfileResultAsync();
        check(pending && refused.Error == "Restore the last change first" && !File.Exists(apply),
            "A profile restore point saved only under its temporary name keeps Restore pending and refuses a new Apply"
            + " | got: " + pending + " " + refused.Error);
        File.Delete(stranded);

        stranded = Strand(apply, new ProcessProfileApplyJournal(backup, generation), 600);
        var finishing = service.ProcessProfileRestorePending && service.ProcessProfileApplyFinishing;
        var waited = await service.ApplyProcessProfileResultAsync();
        check(finishing && waited.Error == OperationFiles.Finishing,
            "A profile apply saved only under its temporary name shows as still finishing and refuses a new Apply"
            + " | got: " + finishing + " " + waited.Error);
        File.Delete(stranded);

        var script = Path.Combine(fixture, "backend", "scripts", "Apply-ProcessProfile.ps1");
        File.WriteAllText(script, "param([switch]$ConfirmApply,[string]$Preset,[string]$RecoveryJournal,"
            + "[string]$RecoveryGeneration)\n"
            + ". (Join-Path $PSScriptRoot 'BrandCompatibility.Common.ps1')\n"
            + "Move-Item -LiteralPath $RecoveryJournal -Destination (New-RooIndustriesTemporaryPath $RecoveryJournal)\n"
            + "'{\"schemaVersion\":1,\"status\":\"completed\",\"data\":null}'\n");
        var applied = await service.ApplyProcessProfileResultAsync();
        check(applied.Error?.Contains(Finishing, StringComparison.Ordinal) == true,
            "An apply whose record is left under its temporary name says it is still finishing"
            + " | got: " + applied.Error);
        foreach (var leftover in OperationFiles.Temporaries(apply).ToArray()) File.Delete(leftover);
        File.Delete(Path.Combine(settings, "process-profile-operation-generation.json"));

        var snapshots = new[] { new { processId = 1 } };
        var profile = new
        {
            actionId = "performance.applyProfile", backupId = generation, profileId = "fixture", dryRun = false, snapshots,
        };
        OperationFiles.Write(backup, profile);
        Strand(apply, new ProcessProfileApplyJournal(backup, generation), -30);
        var recovered = service.ProcessProfileRecovery;
        check(recovered?.Path == backup && File.Exists(pointer) && !service.ProcessProfileApplyFinishing,
            "An interrupted apply whose record was left under its temporary name still offers Restore"
            + " | got: " + recovered?.Path);
    }
}
