using System.Text.Json;
using System.Diagnostics;
using System.Reflection;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;

// What the saved launch settings' sign-in start runs when these checks stand in for the app.
if (args is [OptimizerService.SavedSettingsArgument]) return;
if (args is ["--recovery-slot", var recoveryAction, var recoveryOutput, var recoveryRepo, var slotDirectory]) { await RecoverySlotChecks.Run(recoveryAction, recoveryOutput, recoveryRepo, slotDirectory); return; }
if (args is ["--recovery-cut", var cutOutput, var cutRepo, var cutDirectory, var cutPids]) { await RecoverySlotChecks.Cut(cutOutput, cutRepo, cutDirectory, cutPids); return; }
if (args is ["--settings-corruption", var settingsOutput]) { RecoverySlotChecks.Settings(settingsOutput); return; }
if (args is ["--review2-services", var reviewOutput, var recoveryDirectory]) { await Review2Checks.Run(reviewOutput, recoveryDirectory); return; }
if (args is ["--review2-restore-pending", var pendingOutput, var pendingDirectory]) { await Review2Checks.Run(pendingOutput, pendingDirectory, settings: false); return; }
if (args is [var hostDll, var hostAction, "-"] && Path.GetFileName(hostDll) == "Optimizer.Host.dll") { FakeHost.Run(hostAction); return; }
if (Path.GetFileName(System.Reflection.Assembly.GetEntryAssembly()?.Location) == "Optimizer.Host.dll") { await HostFixture.Run(args); return; }
if (args is [_, "--game-session-display"]) { GameSessionChecks.Display(); return; }
if (args is [var presetRepo, "--launch-presets"]) { LaunchPresetChecks.Run(presetRepo); return; }
if (args is [var presetSessionRepo, "--launch-preset-session"]) { await LaunchProfileChecks.Presets(presetSessionRepo); return; }
if (args is [var gameRepo, "--game-sessions"]) { await GameSessionChecks.Run(gameRepo); return; }
if (args is [var profileRepo, "--launch-profiles" or "--session-recovery"]) { await LaunchProfileChecks.Run(profileRepo, args[1] == "--session-recovery"); return; }
if (args is [var cleanupRepo, "--cleanup-failure"]) { await LaunchProfileChecks.CleanupFailure(cleanupRepo); return; }
if (args is [var completionRepo, "--recovery-completion"]) { await LaunchProfileChecks.Run(completionRepo, true, completion: true); return; }
if (args is [var faultRepo, "--launch-profile-cleanup-fault"]) { await LaunchProfileChecks.Run(faultRepo, false, true); return; }
if (args is [var setupRepo, "--launch-profile-setup-fault"]) { await LaunchProfileChecks.Run(setupRepo, false, harnessFault: "setup"); return; }
if (args is [var readinessRepo, "--launch-profile-readiness-fault"]) { await LaunchProfileChecks.Run(readinessRepo, false, harnessFault: "readiness"); return; }
if (args is [var sameNameRepo, "--launch-profile-same-name"]) { await LaunchProfileChecks.Run(sameNameRepo, false, sameName: true); return; }
if (args is [_, "--background-priority"]) { PriorityChecks.Run(); return; }
if (args is [var boundsRepo, "--bounds", .. var boundsFilter]) { await BoundChecks.Run(boundsRepo, boundsFilter.FirstOrDefault()); return; }
if (args is [_, "--child-environment", var childScenario, var childMode]) { await ChildEnvironmentChecks.Run(childScenario, childMode); return; }

var repo = Path.GetFullPath(args[0]);
var fixture = Path.GetFullPath(args[1]);
var markedFixture = new[] { RooIndustries.Optimizer.RuntimeEnvironment.UserTemp, Path.GetTempPath() }
    .Select(temp => Path.TrimEndingDirectorySeparator(Path.GetFullPath(temp)) + Path.DirectorySeparatorChar)
    .Where(temp => fixture.StartsWith(temp, StringComparison.OrdinalIgnoreCase) && fixture.Length > temp.Length)
    .Select(temp => temp + fixture[temp.Length..].Split(Path.DirectorySeparatorChar)[0])
    .Any(folder => Path.GetFileName(folder).StartsWith("roo-industries-", StringComparison.OrdinalIgnoreCase) && File.Exists(Path.Combine(folder, "roo-industries-fixture.marker")));
for (var directory = new DirectoryInfo(fixture); markedFixture && directory is not null; directory = directory.Parent)
    if (directory.Exists && directory.Attributes.HasFlag(FileAttributes.ReparsePoint)) markedFixture = false;
if (!markedFixture)
    throw new InvalidOperationException("The work folder must stay inside a marked test fixture folder in the user's temp folder, without links: " + fixture);
if (!RooIndustries.Optimizer.PolicyRootSecurity.MarkerKey.Contains("Fixture-", StringComparison.Ordinal))
    throw new InvalidOperationException("Run these checks through Test-ClientCleanupBoundary.ps1, which gives them their own data folder and marker key.");
var previousRoot = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT");
string? recoveryRoot = null;
string? savedRollback = null;
string? fixtureOperations = null;
string? gateRoot = null;
string? releaseRuns = null;
const string StandardMarkers = @"SOFTWARE\RooIndustries\OptimizationSuite\GovernorRoots";
var createdMarkerKeys = new List<string>();
var scratchRoot = @"SOFTWARE\RooIndustriesMarkerCleanup-" + Guid.NewGuid().ToString("N");
var scratchMarkers = scratchRoot + @"\OptimizationSuite\GovernorRoots";
var scratchKeys = new List<string>();
LiveDataService? service = null;
void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
    Console.WriteLine("PASS " + message);
}
string[] OwnMarkers() => [.. new[] { "", "|protected-at", "|identity" }
    .Select(suffix => RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(releaseRuns!) + suffix)];
void CreateMarkerKeys(string path, List<string> created)
{
    var parts = path.Split('\\');
    for (var depth = 1; depth <= parts.Length; depth++)
    {
        var level = string.Join('\\', parts[..depth]);
        using (var existing = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(level))
            if (existing is not null) continue;
        Microsoft.Win32.Registry.LocalMachine.CreateSubKey(level).Dispose();
        created.Add(level);
    }
}
void RemoveMarkers(string path, List<string> created, IEnumerable<string> values)
{
    using (var markers = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(path, true))
        foreach (var value in values) markers?.DeleteValue(value, false);
    for (var index = created.Count - 1; index >= 0; index--)
    {
        using (var key = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(created[index]))
            if (key is not null && (key.SubKeyCount > 0 || key.ValueCount > 0)) return;
        Microsoft.Win32.Registry.LocalMachine.DeleteSubKey(created[index], false);
        created.RemoveAt(index);
    }
}
try
{
    CreateMarkerKeys(scratchMarkers, scratchKeys);
    using (var own = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(scratchMarkers, true)!)
        own.SetValue("fixture", "own marker");
    using (var other = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(scratchMarkers, true)!)
        other.SetValue("other", "another marker");
    RemoveMarkers(scratchMarkers, scratchKeys, ["fixture"]);
    using (var kept = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(scratchMarkers))
        Check(kept?.GetValue("other") as string == "another marker" && kept.GetValue("fixture") is null,
            "Test cleanup removes its own marker and keeps one another writer added");
    RemoveMarkers(scratchMarkers, scratchKeys, ["other"]);
    using (var gone = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(scratchRoot))
        Check(gone is null, "Test cleanup removes the keys it created once they are empty");
    var scripts = Path.Combine(fixture, "backend", "scripts");
    Directory.CreateDirectory(scripts);
    Directory.CreateDirectory(Path.Combine(fixture, "backend", "samples"));
    Directory.CreateDirectory(Path.Combine(fixture, "backend", "profiles"));
    File.Copy(Path.Combine(repo, "backend", "profiles", "protected-processes.json"), Path.Combine(fixture, "backend", "profiles", "protected-processes.json"));
    foreach (var name in new[] { "Invoke-UninstallCleanupApplyPackage.ps1", "Restore-UninstallCleanupExecution.ps1", "UninstallCleanup.Common.ps1", "BrandCompatibility.Common.ps1", "UninstallOutcome.Common.ps1", "BulkUninstall.Common.ps1", "OperationState.Common.ps1", "AppxInventory.Common.ps1", "ProcessProfile.Common.ps1", "GovernorOwnership.Common.ps1", "Restore-StutterOptimization.ps1", "StutterOptimization.Common.ps1" })
        File.Copy(Path.Combine(repo, "backend", "scripts", name), Path.Combine(scripts, name));
    File.WriteAllText(Path.Combine(scripts, "Invoke-CleanupExclusions.ps1"), "param([string]$Action,[string[]]$FileTarget)\n'{\"schemaVersion\":1,\"status\":\"completed\",\"data\":{\"allowed\":true}}'\n");
    File.WriteAllText(Path.Combine(scripts, "Preview-OfficialUninstall.ps1"), "param([string]$AppId)\nGet-Content -LiteralPath (Join-Path $PSScriptRoot 'official.json') -Raw -Encoding UTF8\n");
    File.WriteAllText(Path.Combine(scripts, "New-CleanupDeletionManifest.ps1"), "param([string]$AppId)\nGet-Content -LiteralPath (Join-Path $PSScriptRoot 'cleanup.json') -Raw -Encoding UTF8\n");
    var original = Path.Combine(fixture, "reviewed.txt");
    var later = Path.Combine(fixture, "unreviewed.txt");
    var otherApp = Path.Combine(fixture, "other-app.txt");
    File.WriteAllText(original, "reviewed original");
    File.WriteAllText(later, "unreviewed original");
    File.WriteAllText(otherApp, "other app original");
    const string appId = "fixture:client-boundary";
    const string otherAppId = "fixture:client-boundary-other";
    object Route(string app) => new { actionId = "apps.previewOfficialUninstall", commands = new[] { new { appId = app, blocked = false, @protected = false, reviewRequired = true, executable = (string?)null } }, errors = Array.Empty<object>() };
    File.WriteAllText(Path.Combine(scripts, "official.json"), JsonSerializer.Serialize(Route(appId)));
    object Manifest(string target, string app = appId) => new { manifestId = "client-review", appId = app, items = new[] { new { itemId = "reviewed", type = "file", target, @protected = false } }, errors = Array.Empty<object>() };
    File.WriteAllText(Path.Combine(scripts, "cleanup.json"), JsonSerializer.Serialize(Manifest(original)));
    gateRoot = Directory.CreateDirectory(Path.Combine(fixture, "gate-root")).FullName;
    if (OperatingSystem.IsWindows() && RooIndustries.Optimizer.PolicyRootSecurity.Elevated())
        RooIndustries.Optimizer.PolicyRootSecurity.Secure(gateRoot, RooIndustries.Optimizer.DataFolder.Kind);
    File.WriteAllText(Path.Combine(gateRoot, "temp"), "a file where the temporary folder belongs");
    var gateMessage = DataFolderGate.Attempt(() => gateRoot, out var gateEnabled);
    Check(gateMessage is not null && !gateEnabled && gateMessage.Contains("temp", StringComparison.OrdinalIgnoreCase), "A file error while opening the data folder becomes a message for the user instead of an unhandled exception: " + gateMessage);
    var gateProblem = DataFolderGate.Attempt(() => throw new IOException("The disk is full."), out _);
    Check(gateProblem == "The disk is full.", "Every other failure of the data folder check is reported with its own message");
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", fixture);
    var fixtureData = Directory.CreateDirectory(Path.Combine(fixture, "data")).FullName;
    fixtureOperations = Directory.CreateDirectory(Path.Combine(fixtureData, "operations")).FullName;
    service = new LiveDataService(new BackendLocator(), Path.Combine(fixtureData, "settings"), fixtureOperations);
    Check(await service.GetOfficialUninstallPreviewAsync(appId) is not null, "Client reads the reviewed removal route");
    Check(await service.GetCleanupManifestAsync(appId) is not null, "Client reads the reviewed cleanup list");
    // Change the discovery response after review; execution must still use the approved snapshot.
    File.WriteAllText(Path.Combine(scripts, "cleanup.json"), JsonSerializer.Serialize(Manifest(later)));
    // Hold Apply after it takes its snapshot, then switch to and review another app before it continues.
    var cleanupOperations = ((Lazy<OptimizerService>)typeof(LiveDataService).GetField("_operations", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(service)!).Value;
    if (args is [_, _, "--release-app"])
    {
        releaseRuns = Path.Combine(await cleanupOperations.EnsureStorageAsync(), "cleanup-runs");
        RooIndustries.Optimizer.PolicyRootSecurity.Secure(releaseRuns, RooIndustries.Optimizer.DataFolder.Kind);
        CreateMarkerKeys(StandardMarkers, createdMarkerKeys);
        var name = RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(releaseRuns);
        using var lease = RooIndustries.Optimizer.PolicyRootLease.Acquire(releaseRuns, RooIndustries.Optimizer.DataFolder.Kind, deep: false);
        using var standard = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(StandardMarkers, true)!;
        standard.SetValue(name + "|protected-at", DateTime.UtcNow.AddMinutes(-1).ToFileTimeUtc(), Microsoft.Win32.RegistryValueKind.QWord);
        standard.SetValue(name + "|identity", lease.Identity, Microsoft.Win32.RegistryValueKind.String);
        standard.SetValue(name, System.Security.Principal.WindowsIdentity.GetCurrent().User!.Value, Microsoft.Win32.RegistryValueKind.String);
    }
    var storageGate = (SemaphoreSlim)typeof(OptimizerService).GetField("_storageGate", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(cleanupOperations)!;
    Task<LiveDataResult<string>> applying;
    await storageGate.WaitAsync();
    try
    {
        applying = service.RequestUninstallCleanupApplyResultAsync(appId, true, true, true);
        Check(!applying.IsCompleted, "Apply waits to open its data folder after taking the reviewed snapshot");
        service.DiscardCleanupReview();
        File.WriteAllText(Path.Combine(scripts, "official.json"), JsonSerializer.Serialize(Route(otherAppId)));
        File.WriteAllText(Path.Combine(scripts, "cleanup.json"), JsonSerializer.Serialize(Manifest(otherApp, otherAppId)));
        Check(await service.GetOfficialUninstallPreviewAsync(otherAppId) is not null && await service.GetCleanupManifestAsync(otherAppId) is not null, "Another app is selected and reviewed while Apply prepares");
    }
    finally { storageGate.Release(); }
    var applyResult = await applying;
    savedRollback = applyResult.RecoveryPath;
    var json = applyResult.Value;
    Check(!string.IsNullOrWhiteSpace(json), "Switching apps while Apply prepares still runs the approved cleanup" + (string.IsNullOrWhiteSpace(json) ? ": " + applyResult.Error : ""));
    using var applied = JsonDocument.Parse(json!);
    var status = applied.RootElement.GetProperty("status").GetString();
    if (status != "success") Console.WriteLine(json);
    Check(status == "success", "Client app identity, hashes and approvals satisfy the executor");
    Check(!File.Exists(original) && File.Exists(later) && File.ReadAllText(otherApp) == "other app original", "Apply removes only the reviewed app's target after discovery and the selected app change");
    var rollback = applied.RootElement.GetProperty("rollback").GetProperty("rollbackManifestPath").GetString()!;
    recoveryRoot = Path.GetDirectoryName(rollback);
    Check(applyResult.RecoveryPath == rollback && File.Exists(rollback), "Client retains the durable recovery location");
    if (args is [_, _, "--release-app"])
    {
        using (var standard = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(StandardMarkers, true)!)
            foreach (var suffix in new[] { "", "|protected-at", "|identity" }) standard.DeleteValue(RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(releaseRuns!) + suffix, false);
        var unprotected = await service.RequestUninstallCleanupApplyResultAsync(otherAppId, true, true, true);
        using var unprotectedReply = JsonDocument.Parse(unprotected.Value ?? "{}");
        var refusal = unprotectedReply.RootElement.TryGetProperty("gates", out var unprotectedGates) && unprotectedGates.EnumerateArray().Any(gate => gate.GetProperty("gateId").GetString() == "recovery-storage-trusted" && gate.GetProperty("blocking").GetBoolean());
        Check(refusal && File.ReadAllText(otherApp) == "other app original", "The app built without test hooks saves no backup where only a test fixture key protected the folder, and removes nothing" + (refusal ? "" : ": " + (unprotected.Value ?? unprotected.Error)));
        var restoreRoot = Directory.CreateDirectory(Path.Combine(fixture, "fixture-restore")).FullName;
        var restoreBackup = Path.Combine(restoreRoot, "backup.txt");
        File.WriteAllText(restoreBackup, "fixture backup");
        foreach (var (name, manifestPath, run, gateId) in new (string, string, Func<string, CancellationToken, Task<LiveDataResult<string>>>, string)[]
        {
            ("cleanup restore", Path.Combine(recoveryRoot!, "fixture-rollback.json"), service.RestoreUninstallCleanupResultAsync, "written-after-protection"),
            ("shader cache restore", Path.Combine(restoreRoot, "fixture-rollback.json"), service.RestoreShaderCacheCleanupResultAsync, "disposable-fixture-flag"),
        })
        {
            var target = Path.Combine(restoreRoot, name.Replace(' ', '-') + ".txt");
            File.WriteAllText(manifestPath, JsonSerializer.Serialize(new { optimizationId = "shader-cache-cleanup", fixtureRoot = restoreRoot, realSystemRollback = false, fileBackups = new[] { new { itemId = "fixture", type = "file", source = target, backupPath = restoreBackup, copied = true } } }));
            var refused = await run(manifestPath, default);
            using var reply = JsonDocument.Parse(refused.Value ?? "{}");
            var held = !File.Exists(target) && reply.RootElement.TryGetProperty("status", out var replyStatus) && replyStatus.GetString() == "blocked"
                && reply.RootElement.TryGetProperty("gates", out var replyGates) && replyGates.EnumerateArray().Any(gate => gate.GetProperty("gateId").GetString() == gateId && gate.GetProperty("blocking").GetBoolean());
            Check(held, "The app built without test hooks leaves a test fixture rollback blocked through " + name + (held ? "" : ": " + (refused.Value ?? refused.Error)));
        }
        return;
    }
    var restored = await service.RestoreUninstallCleanupTextAsync(rollback);
    using var restore = JsonDocument.Parse(restored!);
    Check(restore.RootElement.GetProperty("status").GetString() == "success" && File.ReadAllText(original) == "reviewed original", "Client restores the original bytes through the real restore command");
    Check(await service.RequestUninstallCleanupApplyTextAsync(appId, true, true, true) is null && File.Exists(original), "The earlier app's approval cannot run once another app is reviewed");
    service.DiscardCleanupReview();
    Check(await service.RequestUninstallCleanupApplyTextAsync(appId, true, true, true) is null && File.Exists(later), "Discarded approval cannot be reused to remove newly discovered files");

    var applyScript = Path.Combine(scripts, "Invoke-UninstallCleanupApplyPackage.ps1");
    File.WriteAllText(applyScript, "param([int]$TimeoutSeconds = 30)\n'{\"timeoutSeconds\":' + $TimeoutSeconds + '}'\n");
    var vendorRemover = Path.Combine(fixture, "Vendor Uninstall.exe");
    File.WriteAllText(vendorRemover, "fixture");
    var vendorRoute = new { actionId = "apps.previewOfficialUninstall", commands = new[] { new { appId, blocked = false, @protected = false, reviewRequired = true, executable = (string?)vendorRemover } }, errors = Array.Empty<object>() };
    File.WriteAllText(Path.Combine(scripts, "official.json"), JsonSerializer.Serialize(vendorRoute));
    File.WriteAllText(Path.Combine(scripts, "cleanup.json"), JsonSerializer.Serialize(Manifest(later)));
    Check(await service.GetOfficialUninstallPreviewAsync(appId) is not null && await service.GetCleanupManifestAsync(appId) is not null, "Client reads a reviewed route that runs the app's own remover");
    var vendorRun = await service.RequestUninstallCleanupApplyResultAsync(appId, true, true, false);
    Check(vendorRun.Value?.Contains("\"timeoutSeconds\":600", StringComparison.Ordinal) == true, "An interactive Leftover-tab remover gets a 600 second observation window: " + vendorRun.Value + vendorRun.Error);
    File.Copy(Path.Combine(repo, "backend", "scripts", "Invoke-UninstallCleanupApplyPackage.ps1"), applyScript, true);
    service.DiscardCleanupReview();

    var operationsRoot = Path.Combine(fixture, "operations");
    Directory.CreateDirectory(operationsRoot);
    var operations = new OptimizerService(new BackendLocator(), operationsRoot);
    var cpuJournal = Path.Combine(operationsRoot, "cpu.json");
    var cpuPointer = Path.Combine(operationsRoot, "cpu-active.txt");
    using var currentProcess = Process.GetCurrentProcess();
    var savedCpu = new CpuSetJournal { Status = "applied", Preview = new CpuSetPlan { Identity = new CpuProcessIdentity
    {
        ProcessId = currentProcess.Id,
        CreationTimeFileTimeUtc = currentProcess.StartTime.ToUniversalTime().ToFileTimeUtc().ToString(),
    } } };
    void SaveCpu()
    {
        File.WriteAllText(cpuJournal, JsonSerializer.Serialize(savedCpu));
        File.WriteAllText(cpuPointer, cpuJournal);
    }
    SaveCpu();
    Check(!await operations.ReleaseEndedCpuSessionAsync(cpuJournal) && File.Exists(cpuPointer), "A live process keeps its CPU recovery ticket");
    savedCpu.Preview.Identity.CreationTimeFileTimeUtc = "1";
    SaveCpu();
    Check(await operations.ReleaseEndedCpuSessionAsync(cpuJournal) && !File.Exists(cpuPointer) && File.Exists(cpuJournal), "A different creation identity releases only the old ticket and retains its history");
    savedCpu.Preview.Identity.CreationTimeFileTimeUtc = "";
    SaveCpu();
    var incompleteRejected = false;
    try { await operations.ReleaseEndedCpuSessionAsync(cpuJournal); }
    catch (InvalidDataException) { incompleteRejected = true; }
    Check(incompleteRejected && File.Exists(cpuPointer), "Incomplete process identity cannot discard recovery");
    var sleeperStart = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe")) { UseShellExecute = false, CreateNoWindow = true };
    foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 30" }) sleeperStart.ArgumentList.Add(argument);
    using var sleeper = Process.Start(sleeperStart)!;
    try
    {
        savedCpu.Preview.Identity.ProcessId = sleeper.Id;
        savedCpu.Preview.Identity.CreationTimeFileTimeUtc = sleeper.StartTime.ToUniversalTime().ToFileTimeUtc().ToString();
        SaveCpu();
        sleeper.Kill();
        await sleeper.WaitForExitAsync();
        Check(await operations.ReleaseEndedCpuSessionAsync(cpuJournal) && !File.Exists(cpuPointer), "Verified process shutdown releases its CPU recovery ticket");
    }
    finally { if (!sleeper.HasExited) { sleeper.Kill(); await sleeper.WaitForExitAsync(); } }
    var injected = Path.Combine(RooIndustries.Optimizer.RuntimeEnvironment.ChildEnvironment()["USERPROFILE"], "roo-industries-injected-" + Guid.NewGuid().ToString("N"));
    var rejectedId = "x\u2019; New-Item -ItemType File -Path $HOME -Name " + Path.GetFileName(injected) + "; \u2019";
    var removalRoot = Path.Combine(fixture, "O\u2019Neil caf\u00e9 removal");
    var leftoverFolder = Directory.CreateDirectory(Path.Combine(removalRoot, "O\u2019Neil caf\u00e9 app")).FullName;
    File.WriteAllText(Path.Combine(leftoverFolder, "settings.ini"), "fixture");
    var removedApp = "registry:O\u2019Neil caf\u00e9 leftover fixture " + Guid.NewGuid().ToString("N");
    var removalJournal = Path.Combine(removalRoot, "removal journal.json");
    var owner = RooIndustries.Optimizer.OperationOwner.Current();
    var snapshot = new { appId = removedApp, displayName = "O\u2019Neil caf\u00e9 leftover fixture", sourceType = "registry", risk = "low", @protected = false, installLocation = leftoverFolder };
    File.WriteAllText(removalJournal, JsonSerializer.Serialize(new
    {
        schemaVersion = 1, kind = "bulk-uninstall-journal",
        plan = new
        {
            owner = new { machine = owner.Machine, userSid = owner.UserSid }, queueId = Guid.NewGuid().ToString("N"),
            entries = new[] { new { appId = removedApp, snapshot.displayName, @protected = false, reviewRequired = false, appSnapshot = snapshot,
                identity = new { kind = "registry", hive = "CurrentUser", view = "Registry64", keyPath = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\RooIndustriesRemovedFixture" + Guid.NewGuid().ToString("N"), userSid = owner.UserSid } } },
        },
        entries = new[] { new { appId = removedApp, state = "removed", registrationAbsent = true } },
    }));
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", repo);
    var removal = new OptimizerService(new BackendLocator(), fixtureOperations!);
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", fixture);
    try
    {
        var scan = await removal.ScanRemovedAppAsync(removalJournal, removedApp);
        var scanned = (scan.Data?.Items ?? []).Where(item => item.Type is "file" or "folder" && string.Equals(item.Target, leftoverFolder, StringComparison.OrdinalIgnoreCase)).Select(item => item.ItemId!).ToArray();
        Check(scan.Status == "preview" && scanned.Length == 1, "The real leftover scan finds the removed app's folder under a typographic apostrophe: " + string.Join(" | ", (scan.Data?.Items ?? []).Select(item => item.ItemId + " " + item.Target)) + string.Join(" | ", scan.Errors.Select(error => error.Message)));
        var review = await removal.PreviewRemovedFilesAsync(removalJournal, removedApp, scanned);
        Check(review.Plan.AppId == removedApp && review.Plan.Items.Count == 1 && string.Equals(review.Plan.Items[0].Target, leftoverFolder, StringComparison.OrdinalIgnoreCase) && File.Exists(review.Path),
            "The real leftover script accepts the scanned item ID for an app ID and journal under a typographic apostrophe and previews that folder");
        string? refusal = null;
        try { await removal.PreviewRemovedFilesAsync(removalJournal, removedApp, [.. scanned, rejectedId]); }
        catch (InvalidOperationException error) { refusal = error.Message; }
        Check(refusal == "A selected leftover is unavailable, protected or not a file/folder." && !File.Exists(injected) && File.Exists(Path.Combine(leftoverFolder, "settings.ini")),
            "The real leftover script refuses a crafted item ID with its own message and runs nothing: " + refusal);
    }
    finally
    {
        File.Delete(injected);
        (typeof(OptimizerService).GetField("_storageLease", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(removal) as IDisposable)?.Dispose();
    }
    var stranded = new List<string>();
    await CpuPanelChecks.Run(stranded, repo, fixture);
    await ProfilePointerChecks.Run(stranded, fixture, repo);
    Check(stranded.Count == 0, "Every record left under a temporary name keeps Restore" + string.Concat(stranded.Select(item => "\n    " + item)));
}
finally
{
    if (service is not null)
    {
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var lazy = typeof(LiveDataService).GetField("_operations", flags)?.GetValue(service);
        if (lazy?.GetType().GetProperty("IsValueCreated")?.GetValue(lazy) is true)
        {
            var created = lazy.GetType().GetProperty("Value")!.GetValue(lazy)!;
            (created.GetType().GetField("_storageLease", flags)?.GetValue(created) as IDisposable)?.Dispose();
        }
    }
    Environment.SetEnvironmentVariable("ROO_INDUSTRIES_BACKEND_ROOT", previousRoot);
    if (releaseRuns is not null) RemoveMarkers(StandardMarkers, createdMarkerKeys, OwnMarkers());
    RemoveMarkers(scratchMarkers, scratchKeys, ["fixture", "other"]);
    recoveryRoot ??= savedRollback is { } savedPath ? Path.GetDirectoryName(savedPath) : null;
    if (recoveryRoot is not null && Directory.Exists(recoveryRoot)) Directory.Delete(recoveryRoot, true);
    if (Directory.Exists(fixture)) Directory.Delete(fixture, true);
    foreach (var protectedRoot in new[] { fixtureOperations, gateRoot, releaseRuns })
    {
        if (protectedRoot is null) continue;
        using var markers = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(RooIndustries.Optimizer.PolicyRootSecurity.MarkerKey, true);
        markers?.DeleteValue(RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(protectedRoot), false);
        markers?.DeleteValue(RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(protectedRoot) + RooIndustries.Optimizer.PolicyRootSecurity.ProtectedAtSuffix, false); markers?.DeleteValue(RooIndustries.Optimizer.PolicyRootSecurity.MarkerName(protectedRoot) + "|identity", false);
    }
}
