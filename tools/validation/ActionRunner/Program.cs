using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.Optimizer;
using System.Text.Json;

if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("The action runner fixture requires Windows PowerShell.");
if (args is ["host-owner", var action, var output])
{
    await new OptimizerService(new BackendLocator(), Path.GetDirectoryName(output)).HoldRestorePointQueryAsync(action, output);
    return;
}
var root = Path.Combine(Path.GetTempPath(), "roo-industries-action-runner-" + Guid.NewGuid().ToString("N"));
var previousBackend = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT");
var previousFixture = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_FIXTURE_ROOT");
var previousRecovery = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY");
var previousSabotage = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_PROCESS_POINTER");
var previousNvidiaSabotage = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_NVIDIA_POINTER");
var previousNoChange = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_PROCESS_NO_CHANGE");
var previousNvidiaMode = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE");
var checks = 0;
void Check(bool condition, string message, params object?[] read)
{
    if (!condition)
    {
        var counts = Directory.EnumerateFiles(root, "*-count.txt").Select(path => Path.GetFileName(path) + "=" + File.ReadAllText(path).Trim());
        throw new InvalidOperationException(message + " | read: " + string.Join(" | ", read.Select(value => value ?? "null").Append(string.Join(", ", counts))));
    }
    checks++;
    Console.WriteLine("PASS " + message);
}
async Task WaitFor(string path, Task<LiveDataResult<string>> script)
{
    for (var clock = System.Diagnostics.Stopwatch.StartNew(); ; await Task.Delay(25))
    {
        var ended = script.IsCompleted;
        if (File.Exists(path)) return;
        if (ended) throw new InvalidOperationException(Path.GetFileName(path) + " was not written before its script ended: " + (script.IsCompletedSuccessfully ? script.Result.Error : script.Exception?.GetBaseException().Message));
        if (clock.ElapsedMilliseconds > RooIndustriesJobChild.ChildDeadline) throw new TimeoutException(Path.GetFileName(path) + " was not written within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s");
    }
}
int Counter(string name)
{
    var path = Path.Combine(root, name);
    return File.Exists(path) ? int.Parse(File.ReadAllText(path)) : 0;
}
try
{
    Directory.CreateDirectory(Path.Combine(root, "backend/samples"));
    var scripts = Path.Combine(root, "backend/scripts");
    var recoveryDirectory = Path.Combine(root, "recovery");
    Directory.CreateDirectory(scripts);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", root);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_FIXTURE_ROOT", root);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    await File.WriteAllTextAsync(Path.Combine(scripts, "Apply-ProcessProfile.ps1"), FixtureScripts.ProcessApply);
    await File.WriteAllTextAsync(Path.Combine(scripts, "Restore-ProcessProfileBackup.ps1"), FixtureScripts.ProcessRestore);
    await File.WriteAllTextAsync(Path.Combine(scripts, "Invoke-NvidiaNipExecutor.ps1"), FixtureScripts.Nvidia);
    var service = new LiveDataService(new BackendLocator(), recoveryDirectory);
    var reopened = new LiveDataService(new BackendLocator(), recoveryDirectory);
    var profile = Path.Combine(Directory.CreateDirectory(Path.Combine(root, "backend", "profiles")).FullName, "protected-processes.json");
    var orphan = OperationFiles.TemporaryPath(profile);
    File.WriteAllText(orphan, """{"protectedProcesses":[]}""");
    File.SetLastWriteTimeUtc(orphan, DateTime.UtcNow.AddMinutes(-1));
    Check(await OptimizerService.OwnerExitAsync(root, "restore-point-preview") && File.Exists(profile) && !File.Exists(orphan),
        "restore-point-preview publishes recovered input and finishes its write after the owner exits");
    Check(await OptimizerService.OwnerExitAsync(root, "restore-point-list"), "restore-point-list exits with the owner during enumeration");
    Check(await new OptimizerService(new BackendLocator(), recoveryDirectory).ReadOrphanAsync(root),
        "policy-summary ignores a torn first save and reports locked or damaged published settings");
    foreach (var key in new[] { "catalog", "recovery", "status" })
        foreach (var raise in new[] { "on return", "after registration", "during start", "before start", "before preload" })
        {
            var priority = await new OptimizerService(new BackendLocator(), recoveryDirectory).PreloadOrderAsync(key, raise);
            Check(priority == System.Diagnostics.ProcessPriorityClass.Normal, $"{key} helper runs at normal priority when raised {raise}", priority);
        }

    var generic = Path.Combine(scripts, "fixture.ps1");
    const int failedExit = 7;
    await File.WriteAllTextAsync(generic, $$"""Write-Output ('{"status":"success","languageMode":"' + $ExecutionContext.SessionState.LanguageMode + '"}'); exit {{failedExit}}""");
    var failed = await service.RunBackendScriptResultAsync("fixture.ps1");
    Check(failed.Value?.Contains("success") == true && failed.Error?.Contains($"(code {failedExit})") == true && service.LastError == failed.Error,
        "A failed command preserves its JSON output and exact nonzero exit error", failed, service.LastError);
    var failedText = await service.RunBackendScriptTextAsync("fixture.ps1");
    Check(failedText is null,
        "Text-only callers cannot receive failed output as successful data", failedText, service.LastError);
    await File.WriteAllTextAsync(generic, "Write-Output '{\"status\":\"success\"}'; exit 0");
    var success = await service.RunBackendScriptResultAsync("fixture.ps1");
    Check(success.Value?.Contains("success") == true && success.Error is null && service.LastError is null,
        "A successful command clears the prior operation error", success, service.LastError);

    var firstApply = service.ApplyProcessProfileResultAsync();
    await WaitFor(Path.Combine(root, "process-apply-started"), firstApply);
    var rejectedApply = await reopened.ApplyProcessProfileResultAsync();
    Check(rejectedApply.Value is null && rejectedApply.Error?.Contains("already in progress", StringComparison.OrdinalIgnoreCase) == true && Counter("process-apply-count.txt") == 1,
        "A second process apply loses the cross-instance lease without starting its script", rejectedApply);
    File.WriteAllText(Path.Combine(root, "process-apply-release"), "release");
    var firstApplyResult = await firstApply;
    var firstProcess = service.ProcessProfileRecovery;
    Check(firstProcess is not null && firstProcess.Valid() && firstApplyResult.RecoveryPath == firstProcess.Path
            && reopened.ProcessProfileRecovery == firstProcess
            && firstProcess.Path == Path.Combine(recoveryDirectory, "process-profile-backups", firstProcess.Generation!, "backup.json")
            && !File.Exists(Path.Combine(recoveryDirectory, "process-profile-apply.json")),
        "Process apply persists its verified recovery before releasing the operation lease", firstApplyResult, firstProcess, reopened.ProcessProfileRecovery);

    var laterApply = await reopened.ApplyProcessProfileResultAsync();
    Check(laterApply.Value is null && laterApply.Error == "Undo the last change first"
            && Counter("process-apply-count.txt") == 1 && service.ProcessProfileRecovery == firstProcess,
        "A later process apply waits until the pending recovery is restored and keeps its pointer", laterApply, service.ProcessProfileRecovery);

    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_PROCESS_RESTORE", "1");
    var restore = reopened.RestoreProcessProfileResultAsync(firstProcess!);
    await WaitFor(Path.Combine(root, "process-restore-started"), restore);
    var applyDuringRestore = await service.ApplyProcessProfileResultAsync();
    Check(applyDuringRestore.Value is null
            && applyDuringRestore.Error?.Contains("already in progress", StringComparison.OrdinalIgnoreCase) == true
            && Counter("process-apply-count.txt") == 1,
        "Process apply cannot start while another instance is restoring", applyDuringRestore);
    File.WriteAllText(Path.Combine(root, "process-restore-release"), "release");
    var restoreResult = await restore;
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_PROCESS_RESTORE", null);
    Check(restoreResult.Error is null && restoreResult.RecoveryPath is null && service.ProcessProfileRecovery is null,
        "Confirmed process restore clears its exact pointer before releasing the lease", restoreResult, service.ProcessProfileRecovery);

    var processGeneration = Path.Combine(recoveryDirectory, "process-profile-operation-generation.json");
    var generationBeforeNoChange = File.Exists(processGeneration) ? File.ReadAllText(processGeneration) : null;
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_PROCESS_NO_CHANGE", "1");
    var noChange = await service.ApplyProcessProfileResultAsync();
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_PROCESS_NO_CHANGE", null);
    var noChangeRecovery = new LiveDataService(new BackendLocator(), recoveryDirectory).ProcessProfileRecovery;
    Check(noChange.Error is null && noChange.RecoveryPath is null && Counter("process-apply-count.txt") == 2
            && noChangeRecovery is null
            && !service.ProcessProfileRestorePending
            && (File.Exists(processGeneration) ? File.ReadAllText(processGeneration) : null) == generationBeforeNoChange,
        "A confirmed no-change process apply leaves no recovery and restores the prior operation generation", noChange, noChangeRecovery, service.ProcessProfileRestorePending);

    var secondApplyResult = await service.ApplyProcessProfileResultAsync();
    var secondProcess = new LiveDataService(new BackendLocator(), recoveryDirectory).ProcessProfileRecovery;
    Check(secondProcess is not null && secondProcess.Valid() && secondProcess != firstProcess
            && secondApplyResult.RecoveryPath == secondProcess.Path,
        "A new service instance observes the process pointer from the later completed operation", secondApplyResult, secondProcess);
    var staleRestore = await service.RestoreProcessProfileResultAsync(firstProcess!);
    Check(staleRestore.Value is null && staleRestore.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("process-restore-count.txt") == 1 && reopened.ProcessProfileRecovery == secondProcess,
        "An older process recovery cannot run or clear a newer pointer", staleRestore, reopened.ProcessProfileRecovery);

    var lockFailureDirectory = Path.Combine(root, "lock-open-failure");
    Directory.CreateDirectory(Path.Combine(lockFailureDirectory, "process-profile-operation.lock"));
    Directory.CreateDirectory(Path.Combine(lockFailureDirectory, "nvidia-profile-operation.lock"));
    var lockFailureService = new LiveDataService(new BackendLocator(), lockFailureDirectory);
    var processCountBeforeLockFailure = Counter("process-apply-count.txt");
    var nvidiaCountBeforeLockFailure = Counter("nvidia-apply-count.txt");
    var processLockFailure = await lockFailureService.ApplyProcessProfileResultAsync();
    var nvidiaLockFailure = await lockFailureService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Check(processLockFailure.Error?.Contains("lock could not be opened", StringComparison.OrdinalIgnoreCase) == true
            && nvidiaLockFailure.Error?.Contains("lock could not be opened", StringComparison.OrdinalIgnoreCase) == true
            && Counter("process-apply-count.txt") == processCountBeforeLockFailure
            && Counter("nvidia-apply-count.txt") == nvidiaCountBeforeLockFailure,
        "Lock path failures are reported distinctly from contention and dispatch no helper", processLockFailure, nvidiaLockFailure);

    var generationFailureDirectory = Path.Combine(root, "generation-write-failure");
    string[] readOnlyGenerations =
    [
        Path.Combine(generationFailureDirectory, "process-profile-operation-generation.json"),
        Path.Combine(generationFailureDirectory, "nvidia-profile-operation-generation.json"),
    ];
    foreach (var path in readOnlyGenerations)
    {
        OperationFiles.Write(path, new RecoveryOperationGeneration("prior-generation"));
        File.SetAttributes(path, FileAttributes.ReadOnly);
    }
    var generationFailureService = new LiveDataService(new BackendLocator(), generationFailureDirectory);
    processCountBeforeLockFailure = Counter("process-apply-count.txt");
    nvidiaCountBeforeLockFailure = Counter("nvidia-apply-count.txt");
    var processGenerationFailure = await generationFailureService.ApplyProcessProfileResultAsync();
    var nvidiaGenerationFailure = await generationFailureService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    foreach (var path in readOnlyGenerations) File.SetAttributes(path, FileAttributes.Normal);
    Check(processGenerationFailure.Error?.Contains("backup record couldn't be prepared", StringComparison.OrdinalIgnoreCase) == true
            && nvidiaGenerationFailure.Error?.Contains("backup record couldn't be prepared", StringComparison.OrdinalIgnoreCase) == true
            && Counter("process-apply-count.txt") == processCountBeforeLockFailure
            && Counter("nvidia-apply-count.txt") == nvidiaCountBeforeLockFailure,
        "Generation persistence failures reject both actions before helper dispatch", processGenerationFailure, nvidiaGenerationFailure);

    var failedRecoveryDirectory = Path.Combine(root, "recovery-write-failure");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", failedRecoveryDirectory);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_PROCESS_POINTER", "1");
    var failedPersistenceService = new LiveDataService(new BackendLocator(), failedRecoveryDirectory);
    var failedPersistence = await failedPersistenceService.ApplyProcessProfileResultAsync();
    var failedProcessHandle = ProcessProfileRecovery.FromApply(failedPersistence.Value, failedPersistence.RecoveryGeneration);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_PROCESS_POINTER", null);
    var failedPersistenceRecovery = new LiveDataService(new BackendLocator(), failedRecoveryDirectory).ProcessProfileRecovery;
    Check(failedPersistence.Value is not null && failedPersistence.Error?.Contains("couldn't record it for Undo", StringComparison.OrdinalIgnoreCase) == true
            && failedPersistence.RecoveryPath is not null && failedProcessHandle?.Path == failedPersistence.RecoveryPath
            && failedPersistenceRecovery == failedProcessHandle,
        "Process persistence failure preserves the operation JSON, error, and verified in-window recovery path", failedPersistence, failedProcessHandle, failedPersistenceRecovery);
    Directory.Delete(Path.Combine(failedRecoveryDirectory, "process-profile-recovery.json"));
    var applyCountBeforeFailedPointer = Counter("process-apply-count.txt");
    var blockedByFailedPointer = await new LiveDataService(new BackendLocator(), failedRecoveryDirectory)
        .ApplyProcessProfileResultAsync();
    var processRestoreCount = Counter("process-restore-count.txt");
    var restoredFailedHandle = await failedPersistenceService.RestoreProcessProfileResultAsync(failedProcessHandle!);
    var restoredFailedRecovery = new LiveDataService(new BackendLocator(), failedRecoveryDirectory).ProcessProfileRecovery;
    Check(blockedByFailedPointer.Error == "Undo the last change first"
            && Counter("process-apply-count.txt") == applyCountBeforeFailedPointer
            && restoredFailedHandle.Error is null && Counter("process-restore-count.txt") == processRestoreCount + 1
            && restoredFailedRecovery is null
            && !File.Exists(Path.Combine(failedRecoveryDirectory, "process-profile-apply.json")),
        "A process recovery whose pointer could not be saved blocks a later apply and restores through its handle", blockedByFailedPointer, restoredFailedHandle, restoredFailedRecovery);
    var unreadDirectory = Path.Combine(root, "recovery-unreadable-new-instance");
    var unreadGeneration = Guid.NewGuid().ToString("N");
    var unreadBackup = Path.Combine(unreadDirectory, "process-profile-backups", unreadGeneration, "backup.json");
    Directory.CreateDirectory(Path.GetDirectoryName(unreadBackup)!);
    await File.WriteAllTextAsync(unreadBackup, "{\"actionId\":\"performance.applyProfile\","
        + "\"backupId\":\"unread-process\",\"profileId\":\"fixture-profile\","
        + "\"dryRun\":false,\"snapshots\":[{\"processId\":902}]}");
    OperationFiles.Write(Path.Combine(unreadDirectory, "process-profile-operation-generation.json"),
        new RecoveryOperationGeneration(unreadGeneration));
    OperationFiles.Write(Path.Combine(unreadDirectory, "process-profile-apply.json"),
        new ProcessProfileApplyJournal(unreadBackup, unreadGeneration));
    Directory.CreateDirectory(Path.Combine(unreadDirectory, "process-profile-recovery.json"));
    var unreadService = new LiveDataService(new BackendLocator(), unreadDirectory);
    var applyCountBeforeUnread = Counter("process-apply-count.txt");
    var unreadRecovery = unreadService.ProcessProfileRecovery;
    var unreadApply = await unreadService.ApplyProcessProfileResultAsync();
    Check(unreadRecovery is null && unreadApply.Value is null
            && unreadApply.Error?.StartsWith("Couldn't check the last backup", StringComparison.Ordinal)
                == true
            && Counter("process-apply-count.txt") == applyCountBeforeUnread,
        "A new app instance offers no recovery from an unreadable reference and refuses apply before its script", unreadRecovery, unreadApply);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    var firstNvidiaApply = service.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    await WaitFor(Path.Combine(root, "nvidia-apply-started"), firstNvidiaApply);
    var rejectedNvidiaApply = await reopened.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Check(rejectedNvidiaApply.Value is null && rejectedNvidiaApply.Error?.Contains("already in progress", StringComparison.OrdinalIgnoreCase) == true && Counter("nvidia-apply-count.txt") == 1,
        "A second NVIDIA apply loses the cross-instance lease without starting its script", rejectedNvidiaApply);
    File.WriteAllText(Path.Combine(root, "nvidia-apply-release"), "release");
    await firstNvidiaApply;
    var firstNvidia = await reopened.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(firstNvidia is not null && firstNvidia.RollbackManifestPath.StartsWith(recoveryDirectory, StringComparison.OrdinalIgnoreCase)
            && firstNvidia.ExportPath.StartsWith(recoveryDirectory, StringComparison.OrdinalIgnoreCase),
        "Injected recovery storage contains the NVIDIA artifacts and pointer from the completed apply", firstNvidia);

    await reopened.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var secondNvidia = await service.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(secondNvidia is not null && secondNvidia != firstNvidia,
        "A later NVIDIA apply replaces the pointer with its exact artifacts", firstNvidia, secondNvidia);
    var staleNvidiaRestore = await service.RestoreNvidiaProfileResultAsync(firstNvidia!, true);
    var staleNvidiaPointer = await reopened.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(staleNvidiaRestore.Value is null && staleNvidiaRestore.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true && Counter("nvidia-restore-count.txt") == 0
            && staleNvidiaPointer == secondNvidia,
        "An older NVIDIA recovery cannot run or clear a newer pointer", staleNvidiaRestore, staleNvidiaPointer);

    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_NVIDIA_RESTORE", "1");
    var nvidiaRestore = reopened.RestoreNvidiaProfileResultAsync(secondNvidia!, true);
    await WaitFor(Path.Combine(root, "nvidia-restore-started"), nvidiaRestore);
    var nvidiaApplyDuringRestore = await service.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Check(nvidiaApplyDuringRestore.Value is null && nvidiaApplyDuringRestore.Error?.Contains("already in progress", StringComparison.OrdinalIgnoreCase) == true && Counter("nvidia-apply-count.txt") == 2,
        "NVIDIA apply cannot start while another instance is restoring", nvidiaApplyDuringRestore);
    File.WriteAllText(Path.Combine(root, "nvidia-restore-release"), "release");
    var nvidiaRestoreResult = await nvidiaRestore;
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_NVIDIA_RESTORE", null);
    var restoredNvidia = await service.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(nvidiaRestoreResult.Error is null && nvidiaRestoreResult.RecoveryPath is null && restoredNvidia is null,
        "Confirmed NVIDIA restore clears its exact pointer before releasing the lease", nvidiaRestoreResult, restoredNvidia);
    await service.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var thirdNvidia = await new LiveDataService(new BackendLocator(), recoveryDirectory).ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(thirdNvidia is not null && thirdNvidia != secondNvidia,
        "A new service instance observes the NVIDIA pointer from the later completed operation", secondNvidia, thirdNvidia);

    var failedNvidiaDirectory = Path.Combine(root, "nvidia-recovery-write-failure");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", failedNvidiaDirectory);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_NVIDIA_POINTER", "1");
    var failedNvidiaService = new LiveDataService(new BackendLocator(), failedNvidiaDirectory);
    var failedNvidiaPersistence = await failedNvidiaService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var failedNvidiaHandle = await new LiveDataService(new BackendLocator(), failedNvidiaDirectory).ReadNvidiaProfileRecoveryAsync("base-profile");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_NVIDIA_POINTER", null);
    Check(failedNvidiaPersistence.Value is not null && failedNvidiaPersistence.Error?.Contains("couldn't record it for Undo", StringComparison.OrdinalIgnoreCase) == true
            && failedNvidiaPersistence.RecoveryPath == failedNvidiaHandle?.RollbackManifestPath,
        "NVIDIA pointer persistence failure preserves the exact validated artifact across page service instances", failedNvidiaPersistence, failedNvidiaHandle);
    Directory.Delete(Path.Combine(failedNvidiaDirectory, "nvidia-profile-recovery.json"));
    var newerFailedNvidiaService = new LiveDataService(new BackendLocator(), failedNvidiaDirectory);
    await newerFailedNvidiaService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var newerFailedNvidia = await newerFailedNvidiaService.ReadNvidiaProfileRecoveryAsync("base-profile");
    var nvidiaRestoreCount = Counter("nvidia-restore-count.txt");
    var rejectedFailedNvidia = await failedNvidiaService.RestoreNvidiaProfileResultAsync(failedNvidiaHandle!, true);
    Check(newerFailedNvidia is not null && newerFailedNvidia != failedNvidiaHandle
            && rejectedFailedNvidia.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("nvidia-restore-count.txt") == nvidiaRestoreCount,
        "A newer NVIDIA operation invalidates an in-memory handle created after pointer persistence failed", newerFailedNvidia, failedNvidiaHandle, rejectedFailedNvidia);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    var noImportDirectory = Path.Combine(root, "nvidia-no-import");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", noImportDirectory);
    var noImportService = new LiveDataService(new BackendLocator(), noImportDirectory);
    await noImportService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var beforeNoImport = await noImportService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", "NoImport");
    await noImportService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", null);
    var afterNoImport = await noImportService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(beforeNoImport is not null && afterNoImport == beforeNoImport,
        "Identity-bound explicit no-import evidence preserves the prior NVIDIA generation and recovery", beforeNoImport, afterNoImport);

    var missingProofDirectory = Path.Combine(root, "nvidia-missing-no-import-proof");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", missingProofDirectory);
    var missingProofService = new LiveDataService(new BackendLocator(), missingProofDirectory);
    await missingProofService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", "MissingProof");
    await missingProofService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", null);
    var missingProofRecovery = await missingProofService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(missingProofRecovery is null,
        "Missing no-import evidence leaves the newer NVIDIA generation unknown instead of reviving the prior pointer", missingProofRecovery);

    var contradictoryProofDirectory = Path.Combine(root, "nvidia-contradictory-no-import-proof");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", contradictoryProofDirectory);
    var contradictoryProofService = new LiveDataService(new BackendLocator(), contradictoryProofDirectory);
    await contradictoryProofService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", "ContradictoryProof");
    await contradictoryProofService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", null);
    var contradictoryProofRecovery = await contradictoryProofService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(contradictoryProofRecovery is null,
        "Contradictory manifest evidence leaves the newer NVIDIA generation unknown instead of reviving the prior pointer", contradictoryProofRecovery);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    var independentDirectory = Path.Combine(root, "independent-generation");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", independentDirectory);
    var independentService = new LiveDataService(new BackendLocator(), independentDirectory);
    await independentService.ApplyProcessProfileResultAsync();
    var cachedProcess = independentService.ProcessProfileRecovery!;
    var externalProcessBackup = Path.Combine(root, "external-process-backup.json");
    await File.WriteAllTextAsync(externalProcessBackup, "{\"actionId\":\"performance.applyProfile\",\"backupId\":\"external-process\",\"profileId\":\"fixture-profile\",\"dryRun\":false,\"snapshots\":[{\"processId\":901}]}");
    var externalProcess = new ProcessProfileRecovery(externalProcessBackup, "external-process", "external-process-generation");
    OperationFiles.Write(Path.Combine(independentDirectory, "process-profile-operation-generation.json"), new RecoveryOperationGeneration(externalProcess.Generation!));
    OperationFiles.Write(Path.Combine(independentDirectory, "process-profile-recovery.json"), externalProcess);
    var independentProcessReader = new LiveDataService(new BackendLocator(), independentDirectory);
    var independentRestoreCount = Counter("process-restore-count.txt");
    var independentStaleProcess = await independentService.RestoreProcessProfileResultAsync(cachedProcess);
    Check(independentService.ProcessProfileRecovery == externalProcess && independentProcessReader.ProcessProfileRecovery == externalProcess
            && independentStaleProcess.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("process-restore-count.txt") == independentRestoreCount,
        "A newer durable process generation outranks stale in-process caches across service instances", independentService.ProcessProfileRecovery, independentProcessReader.ProcessProfileRecovery, independentStaleProcess);

    await independentService.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var cachedNvidia = (await independentService.ReadNvidiaProfileRecoveryAsync("base-profile"))!;
    var externalNvidiaRoot = Path.Combine(root, "external-nvidia");
    Directory.CreateDirectory(externalNvidiaRoot);
    var externalNvidiaExport = Path.Combine(externalNvidiaRoot, "before.nip");
    var externalNvidiaManifest = Path.Combine(externalNvidiaRoot, "rollback.json");
    await File.WriteAllTextAsync(externalNvidiaExport, "external NVIDIA export");
    await File.WriteAllTextAsync(externalNvidiaManifest, "{\"actionId\":\"drivers.nvidiaNip.rollbackManifest\",\"restoreActionId\":\"drivers.nvidiaNip.restoreProfile\",\"profileId\":\"base-profile\",\"rollbackSupported\":true,\"exportCompleted\":true,\"importAttempted\":true,\"exportPath\":" + JsonSerializer.Serialize(externalNvidiaExport) + "}");
    var externalNvidia = new NvidiaProfileRecovery("base-profile", externalNvidiaManifest, externalNvidiaExport, "external-nvidia-generation");
    OperationFiles.Write(Path.Combine(independentDirectory, "nvidia-profile-operation-generation.json"), new RecoveryOperationGeneration(externalNvidia.Generation!));
    OperationFiles.Write(Path.Combine(independentDirectory, "nvidia-profile-recovery.json"), externalNvidia);
    var independentNvidiaReader = new LiveDataService(new BackendLocator(), independentDirectory);
    var independentNvidiaRestoreCount = Counter("nvidia-restore-count.txt");
    var independentStaleNvidia = await independentService.RestoreNvidiaProfileResultAsync(cachedNvidia, true);
    var independentNvidia = await independentService.ReadNvidiaProfileRecoveryAsync("base-profile");
    var independentReaderNvidia = await independentNvidiaReader.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(independentNvidia == externalNvidia
            && independentReaderNvidia == externalNvidia
            && independentStaleNvidia.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("nvidia-restore-count.txt") == independentNvidiaRestoreCount,
        "A newer durable NVIDIA generation outranks stale in-process caches across service instances", independentNvidia, independentReaderNvidia, independentStaleNvidia);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    var formerId = "legacy-fixture";
    var formerDigest = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(formerId)));
    Directory.CreateDirectory(Path.Combine(root, "backend/catalogs"));
    await File.WriteAllTextAsync(Path.Combine(root, "backend/catalogs/nvidia-profile-inspector-nip-catalog.json"),
        "{\"profiles\":[{\"profileId\":\"base-profile\",\"formerProfileIdSha256\":[\"" + formerDigest + "\"]}]}");
    async Task<NvidiaProfileRecovery> SaveNvidia(string directory, string profileId)
    {
        var folder = Path.Combine(directory, "nvidia-profile-recovery", profileId);
        Directory.CreateDirectory(folder);
        var export = Path.Combine(folder, "before.nip");
        var manifest = Path.Combine(folder, "rollback.json");
        await File.WriteAllTextAsync(export, "saved NVIDIA export");
        await File.WriteAllTextAsync(manifest, JsonSerializer.Serialize(new
        {
            actionId = "drivers.nvidiaNip.rollbackManifest", restoreActionId = "drivers.nvidiaNip.restoreProfile", profileId,
            rollbackSupported = true, exportCompleted = true, importAttempted = true, exportPath = export,
        }));
        var saved = new NvidiaProfileRecovery(profileId, manifest, export, profileId + "-generation");
        OperationFiles.Write(Path.Combine(directory, "nvidia-profile-operation-generation.json"), new RecoveryOperationGeneration(saved.Generation!));
        OperationFiles.Write(Path.Combine(directory, "nvidia-profile-recovery.json"), saved);
        return saved;
    }

    var formerDirectory = Path.Combine(root, "nvidia-former-id");
    var formerSaved = await SaveNvidia(formerDirectory, formerId);
    var formerService = new LiveDataService(new BackendLocator(), formerDirectory);
    var formerPending = await formerService.ReadNvidiaProfileRecoveryAsync("base-profile");
    var formerRestoreCount = Counter("nvidia-restore-count.txt");
    var formerRestore = formerPending is null ? null : await formerService.RestoreNvidiaProfileResultAsync(formerPending, true);
    var formerAfterRestore = await formerService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(formerPending == formerSaved && formerRestore is { Error: null } && Counter("nvidia-restore-count.txt") == formerRestoreCount + 1
            && formerAfterRestore is null
            && File.Exists(formerSaved.RollbackManifestPath) && File.Exists(formerSaved.ExportPath),
        "A recovery saved under the profile's former ID is pending for the current profile and restores through it, keeping its files", formerPending, formerSaved, formerRestore, formerAfterRestore);

    var unknownDirectory = Path.Combine(root, "nvidia-unknown-id");
    var unknownSaved = await SaveNvidia(unknownDirectory, "unknown-fixture");
    var unknownService = new LiveDataService(new BackendLocator(), unknownDirectory);
    var unknownRestoreCount = Counter("nvidia-restore-count.txt");
    var unknownRestore = await unknownService.RestoreNvidiaProfileResultAsync(unknownSaved, true);
    var unknownPending = await unknownService.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(unknownPending is null
            && unknownRestore.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("nvidia-restore-count.txt") == unknownRestoreCount,
        "A recovery saved under an ID the profile never had is not offered and cannot restore", unknownPending, unknownRestore);

    var racedDirectory = Path.Combine(root, "nvidia-former-id-race");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", racedDirectory);
    await SaveNvidia(racedDirectory, formerId);
    var racedPage = new LiveDataService(new BackendLocator(), racedDirectory);
    var racedSelected = await racedPage.ReadNvidiaProfileRecoveryAsync("base-profile");
    var racedOther = new LiveDataService(new BackendLocator(), racedDirectory);
    await racedOther.ApplyNvidiaProfileResultAsync("base-profile", true, true, true);
    var racedNewer = await racedOther.ReadNvidiaProfileRecoveryAsync("base-profile");
    var racedRestoreCount = Counter("nvidia-restore-count.txt");
    var racedRestore = await racedPage.RestoreNvidiaProfileResultAsync(racedSelected!, true);
    var racedAfter = await racedPage.ReadNvidiaProfileRecoveryAsync("base-profile");
    Check(racedSelected?.ProfileId == formerId && racedNewer?.ProfileId == "base-profile"
            && racedRestore.Error?.Contains("no longer current", StringComparison.OrdinalIgnoreCase) == true
            && Counter("nvidia-restore-count.txt") == racedRestoreCount
            && racedAfter == racedNewer,
        "A former-ID selection cannot restore or clear a newer apply saved under the current ID", racedSelected, racedNewer, racedRestore, racedAfter);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", recoveryDirectory);

    Console.WriteLine($"Passed {checks} native action runner checks.");
}
finally
{
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", previousBackend);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_FIXTURE_ROOT", previousFixture);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY", previousRecovery);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_PROCESS_POINTER", previousSabotage);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SABOTAGE_NVIDIA_POINTER", previousNvidiaSabotage);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_PROCESS_NO_CHANGE", previousNoChange);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_NVIDIA_MODE", previousNvidiaMode);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_PROCESS_RESTORE", null);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_ACTION_SLOW_NVIDIA_RESTORE", null);
    for (var attempt = 0; Directory.Exists(root); attempt++)
    {
        try { Directory.Delete(root, true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException && attempt < 80) { Thread.Sleep(250); }
    }
}

static class FixtureScripts
{
public const string ProcessApply = """
param([switch]$ConfirmApply, [string]$Preset, [string]$RecoveryJournal, [string]$RecoveryGeneration)
$root = $env:ROO_INDUSTRIES_ACTION_FIXTURE_ROOT
$countPath = Join-Path $root 'process-apply-count.txt'
$count = if (Test-Path -LiteralPath $countPath) { [int](Get-Content -LiteralPath $countPath -Raw) + 1 } else { 1 }
Set-Content -LiteralPath $countPath -Value $count -Encoding ascii
$journalLock = [IO.FileStream]::new($RecoveryJournal + '.lock', 'OpenOrCreate', 'ReadWrite', 'None', 4096, 'DeleteOnClose')
if (-not $ConfirmApply -or -not (Test-Path -LiteralPath $RecoveryJournal -PathType Leaf)) {
    throw 'The app already closed this apply. Nothing was changed.'
}
$journal = Get-Content -LiteralPath $RecoveryJournal -Raw | ConvertFrom-Json
if ([string]$journal.generation -cne $RecoveryGeneration) {
    throw 'This process apply is no longer current. Nothing was changed.'
}
if ($count -eq 1) {
    Set-Content -LiteralPath (Join-Path $root 'process-apply-started') -Value started -Encoding ascii
    $release = Join-Path $root 'process-apply-release'
    for ($index = 0; $index -lt 400 -and -not (Test-Path -LiteralPath $release); $index++) { Start-Sleep -Milliseconds 25 }
    if (-not (Test-Path -LiteralPath $release)) { throw 'Timed out waiting for process apply release.' }
}
if ($env:ROO_INDUSTRIES_ACTION_PROCESS_NO_CHANGE -eq '1') {
    @{ actionId='performance.applyProfile'; dryRun=$false; status='success'; errors=@(); backup=$null; result=@{ status='success'; summary='no changes'; changedItems=@() } } | ConvertTo-Json -Depth 8 -Compress
    exit 0
}
$backupId = 'process-backup-' + $count
$backupPath = [string]$journal.path
New-Item -ItemType Directory -Path (Split-Path $backupPath -Parent) -Force | Out-Null
@{ actionId='performance.applyProfile'; backupId=$backupId; profileId='fixture-profile'; dryRun=$false; snapshots=@(@{ processId=100+$count }) } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $backupPath -Encoding utf8
if ($env:ROO_INDUSTRIES_ACTION_SABOTAGE_PROCESS_POINTER -eq '1') {
    $pointer = Join-Path $env:ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY 'process-profile-recovery.json'
    New-Item -ItemType Directory -Path $pointer -Force | Out-Null
}
@{
    actionId='performance.applyProfile'; dryRun=$false; status='success'; errors=@()
    backup=@{ backupId=$backupId; location=$backupPath; rollbackSupported=$true }
    result=@{ status='success'; summary='fixture applied'; changedItems=@(@{ processId=100+$count }) }
} | ConvertTo-Json -Depth 10 -Compress
""";

public const string ProcessRestore = """
param([string]$BackupPath, [switch]$ConfirmApply)
$root = $env:ROO_INDUSTRIES_ACTION_FIXTURE_ROOT
$countPath = Join-Path $root 'process-restore-count.txt'
$count = if (Test-Path -LiteralPath $countPath) { [int](Get-Content -LiteralPath $countPath -Raw) + 1 } else { 1 }
Set-Content -LiteralPath $countPath -Value $count -Encoding ascii
if ($env:ROO_INDUSTRIES_ACTION_SLOW_PROCESS_RESTORE -eq '1') {
    Set-Content -LiteralPath (Join-Path $root 'process-restore-started') -Value started -Encoding ascii
    $release = Join-Path $root 'process-restore-release'
    for ($index = 0; $index -lt 400 -and -not (Test-Path -LiteralPath $release); $index++) { Start-Sleep -Milliseconds 25 }
    if (-not (Test-Path -LiteralPath $release)) { throw 'Timed out waiting for process restore release.' }
}
$backup = Get-Content -LiteralPath $BackupPath -Raw | ConvertFrom-Json
@{
    actionId='performance.rollbackProfile'; dryRun=$false; status='success'; errors=@()
    backup=@{ backupId=$backup.backupId; location=$BackupPath; rollbackSupported=$true }
    result=@{ status='success'; summary='fixture restored'; changedItems=@(@{ processId=101 }) }
} | ConvertTo-Json -Depth 10 -Compress
""";

public const string Nvidia = """
param(
    [string]$Operation, [string]$ProfileId, [string]$ExecutorMode, [string]$ExportPath,
    [string]$RollbackManifestPath, [switch]$ConfirmApply, [switch]$UserApproved,
    [switch]$AllowRealNvpiExecution, [switch]$BenchmarkEvidenceAttached
)
$root = $env:ROO_INDUSTRIES_ACTION_FIXTURE_ROOT
if ($Operation -eq 'Apply') {
    $countPath = Join-Path $root 'nvidia-apply-count.txt'
    $count = if (Test-Path -LiteralPath $countPath) { [int](Get-Content -LiteralPath $countPath -Raw) + 1 } else { 1 }
    Set-Content -LiteralPath $countPath -Value $count -Encoding ascii
    if ($count -eq 1) {
        Set-Content -LiteralPath (Join-Path $root 'nvidia-apply-started') -Value started -Encoding ascii
        $release = Join-Path $root 'nvidia-apply-release'
        for ($index = 0; $index -lt 400 -and -not (Test-Path -LiteralPath $release); $index++) { Start-Sleep -Milliseconds 25 }
        if (-not (Test-Path -LiteralPath $release)) { throw 'Timed out waiting for NVIDIA apply release.' }
    }
    if ($env:ROO_INDUSTRIES_ACTION_NVIDIA_MODE -eq 'NoImport') {
        @{
            actionId='drivers.nvidiaNip.executor'; operation='Apply'; profileId=$ProfileId; dryRun=$true; status='blocked'
            rollbackManifestPath=$null; gates=@(@{ gateId='fixture-block'; blocking=$true }); errors=@()
            summary=@{ blockingGateCount=1; exportAttempted=$false; exportCompleted=$false; importAttempted=$false; importCompleted=$false }
        } | ConvertTo-Json -Depth 10 -Compress
        exit 0
    }
    if ($env:ROO_INDUSTRIES_ACTION_NVIDIA_MODE -eq 'MissingProof') {
        @{
            actionId='drivers.nvidiaNip.executor'; operation='Apply'; profileId=$ProfileId; dryRun=$true; status='blocked'
            rollbackManifestPath=$null; gates=@(@{ gateId='fixture-block'; blocking=$true }); errors=@()
            summary=@{ blockingGateCount=1; exportAttempted=$false; exportCompleted=$false; importCompleted=$false }
        } | ConvertTo-Json -Depth 10 -Compress
        exit 0
    }
    if ($env:ROO_INDUSTRIES_ACTION_NVIDIA_MODE -eq 'ContradictoryProof') {
        New-Item -ItemType Directory -Path (Split-Path $RollbackManifestPath -Parent) -Force | Out-Null
        @{ actionId='drivers.nvidiaNip.rollbackManifest'; restoreActionId='drivers.nvidiaNip.restoreProfile'; profileId='wrong-profile'; rollbackSupported=$true; exportCompleted=$true; importAttempted=$true; importCompleted=$false; exportPath=$ExportPath } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $RollbackManifestPath -Encoding utf8
        @{
            actionId='drivers.nvidiaNip.executor'; operation='Apply'; profileId=$ProfileId; dryRun=$false; status='failed'
            rollbackManifestPath=$RollbackManifestPath; gates=@(); errors=@()
            summary=@{ blockingGateCount=0; exportAttempted=$true; exportCompleted=$true; importAttempted=$false; importCompleted=$false }
        } | ConvertTo-Json -Depth 10 -Compress
        exit 0
    }
    New-Item -ItemType Directory -Path (Split-Path $ExportPath -Parent) -Force | Out-Null
    Set-Content -LiteralPath $ExportPath -Value ('fixture NVIDIA export ' + $count) -Encoding utf8
    @{
        actionId='drivers.nvidiaNip.rollbackManifest'; restoreActionId='drivers.nvidiaNip.restoreProfile'
        profileId=$ProfileId; rollbackSupported=$true; exportCompleted=$true; importAttempted=$true
        importCompleted=$true; exportPath=$ExportPath
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $RollbackManifestPath -Encoding utf8
    if ($env:ROO_INDUSTRIES_ACTION_SABOTAGE_NVIDIA_POINTER -eq '1') {
        $pointer = Join-Path $env:ROO_INDUSTRIES_ACTION_RECOVERY_DIRECTORY 'nvidia-profile-recovery.json'
        New-Item -ItemType Directory -Path $pointer -Force | Out-Null
    }
    @{
        actionId='drivers.nvidiaNip.executor'; operation='Apply'; profileId=$ProfileId; dryRun=$false; status='success'
        rollbackManifestPath=$RollbackManifestPath; rollbackManifest=@{ exportPath=$ExportPath }
        gates=@(); errors=@(); summary=@{ blockingGateCount=0; exportAttempted=$true; exportCompleted=$true; importAttempted=$true; importCompleted=$true }
    } | ConvertTo-Json -Depth 10 -Compress
    exit 0
}
$countPath = Join-Path $root 'nvidia-restore-count.txt'
$count = if (Test-Path -LiteralPath $countPath) { [int](Get-Content -LiteralPath $countPath -Raw) + 1 } else { 1 }
Set-Content -LiteralPath $countPath -Value $count -Encoding ascii
if ($env:ROO_INDUSTRIES_ACTION_SLOW_NVIDIA_RESTORE -eq '1') {
    Set-Content -LiteralPath (Join-Path $root 'nvidia-restore-started') -Value started -Encoding ascii
    $release = Join-Path $root 'nvidia-restore-release'
    for ($index = 0; $index -lt 400 -and -not (Test-Path -LiteralPath $release); $index++) { Start-Sleep -Milliseconds 25 }
    if (-not (Test-Path -LiteralPath $release)) { throw 'Timed out waiting for NVIDIA restore release.' }
}
@{
    actionId='drivers.nvidiaNip.executor'; operation='Restore'; profileId=$ProfileId; dryRun=$false; status='success'
    rollbackManifestPath=$RollbackManifestPath; gates=@(); errors=@()
    summary=@{ blockingGateCount=0; exportAttempted=$false; importAttempted=$true; importCompleted=$true }
} | ConvertTo-Json -Depth 10 -Compress
""";
}
