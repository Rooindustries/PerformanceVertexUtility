using System.Text.Json;
using System.Text.RegularExpressions;
using System.Diagnostics;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

try
{
#if GOVERNOR_TEST_HOOKS
    if (args is ["--timer-worker" or "--timer-autostart", var timerPath] && TestStorage.DataTree is not null) TestStorage.UnlinkedTree(timerPath);
#endif
    if (args is ["--timer-worker", var timerLaunch]) { TimerControl.RunWorker(timerLaunch); return; }
    if (args is ["--timer-autostart", var timerRoot]) { TimerControl.RunAutostart(timerRoot); return; }
    RuntimeEnvironment.RequireClean();
    RuntimeEnvironment.Establish();
    if (args.Length < 2) throw new ArgumentException("Provide an action and request JSON path.");
    var action = args[0];
    var fromInput = args[1] == "-";
    if (!fromInput && RuntimeEnvironment.Release && action is not ("policy-run" or "protected-session-run" or "protected-session-watch"))
        throw new InvalidDataException("Requests must be passed on standard input.");
    using var requestLease = !fromInput && action is "protected-session-run" or "protected-session-watch" ? OperationsFolder.LeaseContaining(args[1]) : null;
    byte[] requestBytes;
    try { requestBytes = fromInput ? ReadInput() : OperationFiles.ReadAllBytes(args[1]); }
    catch (IOException error) when (action == "policy-run" && !fromInput &&
        error is FileNotFoundException or DirectoryNotFoundException)
    {
        throw Publication.Refused(LockRecordProblem.Missing,
            "The governor request file is missing. Open the app as an administrator to restore it.", error);
    }
    var request = OperationFiles.Deserialize<HostRequest>(requestBytes);
    if (!fromInput && (action is "rule-save" or "rule-delete" or "policy-pause" or "policy-secure" or "policy-adopt" or "policy-stop" or "operations-secure" or "data-secure" || action == "policy-run" && request.DurationSeconds is not null))
        throw new InvalidDataException("Governor and recovery-folder requests must be passed on standard input.");
    if (args.Length > 2 && !string.Equals(Path.GetFullPath(request.RepoRoot), Path.GetFullPath(args[2]), StringComparison.OrdinalIgnoreCase))
        throw new InvalidDataException("Request repository differs from the selected application backend.");
    if (request.SchemaVersion != 1) throw new InvalidDataException("Unsupported optimizer request version.");
    OperationFiles.ReadOnlyHost = fromInput && request.OwnedRead && request.Confirm != true && ProcessJob.IsReadOnly(action);
#if GOVERNOR_TEST_HOOKS
    if (TestStorage.DataTree is not null)
    {
        foreach (var root in new[] { request.PolicyRoot, request.OperationsRoot, request.SessionRoot }) if (root is not null) TestStorage.UnlinkedTree(root);
        string?[] paths = [fromInput ? null : args[1], request.RepoRoot, request.FixturePath, request.CustomSettingsPath, request.ControlsPath, request.OutputPath,
            request.PreviewPath, request.JournalPath, request.QueueJournalPath, request.SelectedFilePath, request.GamePath, .. request.FileTargets ?? []];
        foreach (var path in paths) if (path is not null) TestStorage.Unlinked(path);
        TestStorage.AllowAppFile(Path.Combine(RuntimeEnvironment.AppRoot(request.RepoRoot), "backend", "profiles", "protected-processes.json"));
    }
    if (request.FixturePath is not null) CustomTweaks.UseCustomSettingsFixture(request.FixturePath);
#endif
    if (request.Progress == true && action is "data-secure" or "operations-secure" or "policy-secure")
    {
        var progressOptions = new JsonSerializerOptions(OperationFiles.Json) { WriteIndented = false };
        PolicyRootSecurity.Progress += progress =>
        {
            lock (Console.Out) { Console.Out.WriteLine("ROO_INDUSTRIES_PARTIAL " + JsonSerializer.Serialize(new { schemaVersion = 1, status = "partial", data = progress }, progressOptions)); Console.Out.Flush(); }
        };
    }
    var catalog = OperationFiles.Read<JsonElement>(Path.Combine(RuntimeEnvironment.AppRoot(request.RepoRoot), "backend", "profiles", "protected-processes.json"));
    var names = catalog.GetProperty("protectedProcesses").EnumerateArray().SelectMany(item => item.GetProperty("names").EnumerateArray())
        .Select(name => new Regex("^" + Regex.Escape(name.GetString()!).Replace("\\*", ".*").Replace("\\?", ".") + "$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(100))).ToArray();
    bool Excluded(RunningProcess process) => names.Any(pattern => pattern.IsMatch(Path.GetFileName(process.ExecutablePath)));
    void RequireEarlierReceipts()
    {
        if (request.FixturePath is not null) return;
        var downloads = Path.Combine(OperationsFolder.DefaultRoot, "download-blockers");
        foreach (var receipt in new[] { Path.Combine(OperationsFolder.DefaultRoot, "ultimate-plan.json") }.Concat(Directory.Exists(downloads) ? Directory.EnumerateFiles(downloads, "*.json") : []))
            PolicyRootSecurity.RequireConfirmedEarlierVersion(receipt, request.AcceptEarlierVersion == true);
    }
    var engine = new ProcessControlEngine(Excluded, ProcessControlEngine.UserWait);
    object data;
    switch (action)
    {
        case "timer-refresh-status":
            data = new { message = TimerStartupControl.InstalledRefreshStatus() }; break;
        case "timer-refresh-installed":
            RequireConfirmation(request);
            data = new { message = TimerStartupControl.RefreshInstalled() }; break;
        case "timer-remove-installed":
            RequireConfirmation(request);
            data = new { messages = TimerStartupControl.RemoveInstalled() }; break;
        case "tweak-catalog":
            var tweakCatalog = ReadTweakCatalog(RuntimeEnvironment.AppRoot(request.RepoRoot));
            data = new { catalog = tweakCatalog, hash = tweakCatalog.Digest };
            break;
        case "restore-point-list": data = RestorePoints.List(); break;
        case "restore-point-preview":
            data = RestorePoints.Preview(request.AllowFreshRestorePoint == true, RestoreStore(request)); WriteNewTweakPreview(Require(request.OutputPath, "output path"), data); break;
        case "restore-point-create":
            RequireConfirmation(request);
            data = RestorePoints.Create(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"), Require(request.JournalPath, "journal path"), RestoreStore(request)); break;
        case "tweak-fixture-create":
            RequireConfirmation(request);
            data = FileTweakStore.Create(Require(request.FixturePath, "fixture path")).Context;
            break;
        case "tweak-custom-import":
            RequireConfirmation(request);
            var imported = CustomTweaks.Import(ReadTweakCatalog(RuntimeEnvironment.AppRoot(request.RepoRoot), custom: false), Require(request.CustomSettingsPath, "constructor file"));
            data = new { catalog = imported, hash = imported.Digest }; break;
        case "tweak-ownership-preview":
            var ownershipPath = Require(request.SelectedFilePath, "selected file or folder");
            var ownershipCatalog = CustomTweaks.AddOwnership(ReadTweakCatalog(RuntimeEnvironment.AppRoot(request.RepoRoot), custom: false), ownershipPath);
            var ownershipTarget = "selected:" + FileLease.NormalizePath(ownershipPath);
            var ownershipSetting = ownershipCatalog.Settings.Single(setting => setting.Options.Any(option => (option.Controls ?? []).Any(control => control.Address.Kind == "file-ownership" && control.Address.Target == ownershipTarget)));
            var ownershipRead = FileAccessControl.Read(new("file-ownership", ownershipTarget, "permissions"));
            data = new TweakEngine(ownershipCatalog, new RegistryTweakStore()).Preview("file-permissions-" + ownershipRead.Id[..16].ToLowerInvariant(), [new(ownershipSetting.Id, ownershipSetting.Options[0].Id)]);
            WriteNewTweakPreview(Require(request.OutputPath, "output path"), data); break;
        case "tweak-recovery":
            data = new RegistryTweakStore().Recovery();
            break;
        case "tweak-recover":
            RequireConfirmation(request);
            RequireEarlierReceipts();
            data = new { recovered = new RegistryTweakStore().Recover(Require(request.ReviewHash, "recovery review hash")) };
            break;
        case "tweak-status":
            var partialOptions = new JsonSerializerOptions(OperationFiles.Json) { WriteIndented = false };
            data = Tweaks(request).Detect(request.PartialStatus == true ? inspection =>
            {
                Console.Out.WriteLine("ROO_INDUSTRIES_PARTIAL " + JsonSerializer.Serialize(new { schemaVersion = 1, status = "partial", data = inspection }, partialOptions));
                Console.Out.Flush();
            } : null, request.SettingIds?.ToHashSet(StringComparer.Ordinal));
            break;
        case "tweak-preview":
            if (request.Selections is not null && request.PresetId is not null) throw new InvalidDataException("Provide selections or a preset, not both.");
            var previewEngine = Tweaks(request);
            var previewPlan = request.PresetId is null ? previewEngine.Preview(Require(request.ProfileId, "profile ID"), request.Selections ?? throw new InvalidDataException("Explicit selections are required; an empty array restores a profile."))
                : previewEngine.PreviewPreset(Require(request.ProfileId, "profile ID"), request.PresetId);
            if (request.OutputPath is { } previewOutput) { WriteNewTweakPreview(previewOutput, previewPlan); data = previewPlan; }
            else data = new { plan = previewPlan, previewPlan.Scripted };
            break;
        case "tweak-apply":
        case "tweak-restore":
            RequireConfirmation(request);
            var tweakPreview = Require(request.PreviewPath, "preview path");
            var tweakHash = Require(request.ReviewHash, "review hash");
            if (action == "tweak-restore" && !OperationFiles.Read<TweakPlan>(tweakPreview, tweakHash).Restore)
                throw new InvalidDataException("Restore requires a reviewed empty selection for the profile.");
            if (action == "tweak-restore") RequireEarlierReceipts();
            var tweakApplied = Tweaks(request).Apply(tweakPreview, tweakHash, request.AcceptDataLoss == true);
            if (action == "tweak-restore" && request.FixturePath is null) CustomTweaks.PruneOwnership(tweakApplied.State);
            data = tweakApplied;
            break;
        case "protected-session-preview":
            if (request.Controls is not null && request.ControlsPath is not null) throw new InvalidDataException("Provide inline controls or a controls file, not both.");
            var sessionControls = request.Controls ?? OperationFiles.Read<Dictionary<string, JsonElement>>(Require(request.ControlsPath, "controls file"));
            var sessionLauncher = request.ProcessId ?? throw new InvalidDataException("Launcher process ID is required.");
            var governor = new ProcessPolicyStore(request.PolicyRoot ?? ProcessPolicyStore.RootFor(request.OutputPath));
            var sessionGame = ProtectedSessions.GameFile(Require(request.GamePath, "game executable"));
            governor.RequireUnownedLaunch(sessionGame, sessionControls.Keys);
            try { using var launcherProcess = new ProcessTarget(sessionLauncher); governor.RequireUnowned(launcherProcess.Identity(), sessionControls.Keys); }
            catch (Exception error) when (error is ProcessEndedException || error is RooIndustries.Optimization.CpuSets.NativeFailure { Api: "OpenProcess", NativeErrorCode: 87 })
            {
                throw new InvalidOperationException(ProtectedSessions.LauncherClosed);
            }
            data = new ProtectedSessions(Excluded).Preview(sessionLauncher, sessionGame, sessionControls, request.AcceptLauncherScope == true);
            OperationFiles.Write(Require(request.OutputPath, "output path"), (ProtectedSessionPreview)data);
            break;
        case "protected-session-check":
            data = new ProtectedSessions(Excluded).Check(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"));
            break;
        case "protected-session-run":
            RequireConfirmation(request);
            using (OperationsFolder.LeaseContaining(Require(request.SessionRoot, "session directory")))
            using (var cancellation = new CancellationTokenSource())
            {
                Console.CancelKeyPress += (_, eventArgs) => { eventArgs.Cancel = true; cancellation.Cancel(); };
                data = new ProtectedSessions(Excluded).Run(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"),
                    Require(request.SessionRoot, "session directory"), (root, operationId) => StartProtectedWatch(RuntimeEnvironment.AppRoot(request.RepoRoot), root, operationId), cancellation.Token,
                    request.DurationSeconds is { } seconds ? TimeSpan.FromSeconds(seconds) : null);
            }
            break;
        case "protected-session-status":
            data = new ProtectedSessions(Excluded).Status(Require(request.SessionRoot, "session directory"));
            break;
        case "protected-session-cancel":
            RequireConfirmation(request);
            data = new { cancelled = new ProtectedSessions(Excluded).CancelStart(Require(request.SessionRoot, "session directory")) };
            break;
        case "protected-session-stop":
        case "protected-session-affinity":
            RequireConfirmation(request);
            new ProtectedSessions(Excluded).Command(Require(request.SessionRoot, "session directory"), action == "protected-session-stop" ? "stop" : "affinity", request.Affinity);
            data = new { requested = true };
            break;
        case "protected-session-recover":
            RequireConfirmation(request);
            PolicyRootSecurity.RequireConfirmedEarlierVersion(Path.Combine(Require(request.SessionRoot, "session directory"), "session.json"), request.AcceptEarlierVersion == true);
            data = new ProtectedSessions(Excluded).Recover(Require(request.SessionRoot, "session directory"), Require(request.OperationId, "session identity"));
            break;
        case "protected-session-watch":
            RequireConfirmation(request);
            using (OperationsFolder.LeaseContaining(Require(request.SessionRoot, "session directory")))
                new ProtectedSessions(Excluded).Watch(Require(request.SessionRoot, "session directory"), Require(request.OperationId, "session identity"));
            data = new { recovered = true };
            break;
        case "process-status":
            using (var process = new ProcessTarget(request.ProcessId ?? throw new InvalidDataException("Process ID is required."))) data = process.Snapshot();
            break;
        case "process-preview":
            data = engine.Preview(request.ProcessId ?? throw new InvalidDataException("Process ID is required."), request.Controls ?? [], request.CpuSelection);
            OperationFiles.Write(Require(request.OutputPath, "output path"), (ProcessControlPreview)data);
            break;
        case "process-apply":
            RequireConfirmation(request);
            var reviewed = OperationFiles.Read<ProcessControlPreview>(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"));
            using (ProcessPolicyStore.Gate())
            {
                new ProcessPolicyStore(request.PolicyRoot ?? ProcessPolicyStore.DefaultRoot).RequireUnowned(reviewed.Identity, reviewed.Desired.Keys);
                data = engine.Apply(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"), Require(request.JournalPath, "journal path"));
            }
            break;
        case "process-restore":
            RequireConfirmation(request);
            PolicyRootSecurity.RequireConfirmedEarlierVersion(Require(request.JournalPath, "journal path"), request.AcceptEarlierVersion == true);
            var recorded = ProcessControlEngine.ReadJournal(Require(request.JournalPath, "journal path"));
            var restorePolicy = new ProcessPolicyStore(request.PolicyRoot ?? ProcessPolicyStore.DefaultRoot);
            restorePolicy.RequireUnownedRestore(recorded.Preview.Identity, recorded.Changes.Select(change => change.Name));
            data = engine.RestoreApplyOnce(Require(request.JournalPath, "journal path"), Path.GetDirectoryName(restorePolicy.Root)!, RuntimeEnvironment.AppRoot(request.RepoRoot));
            break;
        case "rules-list":
            data = new ProcessPolicyStore(Require(request.PolicyRoot, "policy root")).ReadRules().Select(pair => pair.Rule).ToArray();
            break;
        case "rule-save":
            RequireConfirmation(request);
            var store = new ProcessPolicyStore(Require(request.PolicyRoot, "policy root"));
            var rule = request.Rule ?? throw new InvalidDataException("A rule is required.");
            store.Save(rule, RuntimeEnvironment.AppRoot(Require(request.RepoRoot, "repository root")));
            data = store.ReadRules().Single(pair => pair.Rule.RuleId == rule.RuleId).Rule;
            break;
        case "rule-delete":
            RequireConfirmation(request);
            new ProcessPolicyStore(Require(request.PolicyRoot, "policy root")).Delete(Require(request.RuleId, "rule ID"));
            data = new { deletedRuleId = request.RuleId };
            break;
        case "policy-run":
            RequireConfirmation(request);
            var policyRoot = Path.GetFullPath(Require(request.PolicyRoot, "policy root"));
            try
            {
                using var cancellation = new CancellationTokenSource();
                Console.CancelKeyPress += (_, eventArgs) => { eventArgs.Cancel = true; cancellation.Cancel(); };
#if GOVERNOR_TEST_HOOKS
                var boundary = Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_POLICY_REFUSAL_BOUNDARY");
                if (!string.IsNullOrEmpty(boundary))
                {
                    using var ready = System.Threading.EventWaitHandle.OpenExisting(boundary + ".ready");
                    using var release = System.Threading.EventWaitHandle.OpenExisting(boundary + ".release");
                    ready.Set();
                    if (!release.WaitOne(TimeSpan.FromSeconds(30)))
                        throw new TimeoutException("The refused-start boundary did not release within 30 seconds.");
                }
#endif
                PolicyRootSecurity.RequireRecord(policyRoot);
                var resident = request.DurationSeconds is null;
                if (resident && !string.Equals(Path.GetDirectoryName(Path.GetFullPath(args[1])), policyRoot, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("The governor request must be stored in its protected rules folder.");
                if (resident)
                {
                    if (PolicyRootSecurity.Elevated()) PolicyRootSecurity.Secure(policyRoot);
                    ProcessPolicyAdoption.Adopt(policyRoot);
                }
                data = new ProcessPolicyHost(new(policyRoot), Excluded).Run(cancellation.Token,
                    request.DurationSeconds is { } seconds ? TimeSpan.FromSeconds(seconds) : null,
                    () => { if (resident && !OperationFiles.ReadAllBytes(args[1]).AsSpan().SequenceEqual(requestBytes)) throw new InvalidDataException("The governor request changed before its rules folder was locked."); });
            }
            catch (InvalidDataException error) when (Publication.Refusal(error) is { } problem)
            {
                if (problem is not (LockRecordProblem.OtherAccount or LockRecordProblem.Moving)
                    && PolicyRootSecurity.InUserLocalAppData(policyRoot))
                    GovernorLog.Write(policyRoot, new GovernorLockRefused(problem, GovernorFailure.Of(error)), unlessLast: true);
                throw;
            }
            break;
        case "policy-stop":
            RequireConfirmation(request);
            var root = new ProcessPolicyStore(Require(request.PolicyRoot, "policy root"));
            data = new { stopRequested = root.RequestStop() };
            break;
        case "policy-status":
            data = new ProcessPolicyStore(Require(request.PolicyRoot, "policy root")).Status();
            break;
        case "policy-summary":
            data = new ProcessPolicyStore(Require(request.PolicyRoot, "policy root")).Summary();
            break;
#if GOVERNOR_TEST_HOOKS
        case "governor-log-read":
            var governorLog = Path.Combine(Require(request.PolicyRoot, "policy root"), "logs", "governor.log");
            var (governorWhole, governorPair) = GovernorLog.ReadPair(governorLog, GovernorLog.ReadLimit);
            var governorReads = governorPair.Select(log => GovernorLog.Records(new StreamReader(new MemoryStream(log.Tail)).ReadToEnd())).ToArray();
            data = new { whole = governorWhole, note = governorPair[1].Note + governorPair[0].Note, records = governorReads.SelectMany(read => read.Records.Split('\n', StringSplitOptions.RemoveEmptyEntries)).Select(line => line.TrimEnd('\r')).ToArray(), leftOut = governorReads.Sum(read => read.LeftOut),
                exceptions = Enum.GetNames<GovernorException>(), reasons = Enum.GetNames<GovernorReason>() };
            break;
        case "governor-log-write":
            GovernorLog.Write(Require(request.PolicyRoot, "policy root"), new GovernorAdoption(7, false));
            data = new { };
            break;
#endif
        case "policy-secure":
            RequireConfirmation(request);
            var securedRoot = Require(request.PolicyRoot, "policy root");
            DataFolder.EnsureFor(securedRoot);
            data = new { migrated = PolicyRootSecurity.Secure(securedRoot), report = PolicyRootSecurity.LastReport };
            ProcessPolicyAdoption.Adopt(securedRoot);
            break;
        case "policy-adopt":
            RequireConfirmation(request);
            data = new { adopted = ProcessPolicyAdoption.Adopt(Require(request.PolicyRoot, "policy root")) };
            break;
        case "operations-secure":
            RequireConfirmation(request);
            var operationsRoot = Require(request.OperationsRoot, "recovery folder");
            data = new { migrated = OperationsFolder.Secure(operationsRoot), root = OperationsFolder.Ensure(operationsRoot), report = PolicyRootSecurity.LastReport };
            break;
        case "data-secure":
            RequireConfirmation(request);
            data = new { root = DataFolder.Ensure(), report = PolicyRootSecurity.LastReport };
            break;
        case "policy-pause":
            RequireConfirmation(request);
            new ProcessPolicyStore(Require(request.PolicyRoot, "policy root")).SetPaused(request.Paused ?? throw new InvalidDataException("Choose whether the governor is paused."), RuntimeEnvironment.AppRoot(Require(request.RepoRoot, "repository root")));
            data = new { paused = request.Paused };
            break;
        case "cleanup-authority": data = Authority(request, out _); break;
        case "cleanup-exclusions-status":
            data = new CleanupExclusionStore(CleanupExclusionStore.DefaultPath).Read();
            break;
        case "cleanup-exclusions-save":
            RequireConfirmation(request);
            data = new CleanupExclusionStore(CleanupExclusionStore.DefaultPath).Save(
                request.Exclusions ?? throw new InvalidDataException("An explicit exclusion list is required."), request.ExpectedRevision);
            break;
        case "tree-delete":
            RequireConfirmation(request);
            if (request.FileTargets is not { Length: > 0 } deleteTargets) throw new InvalidDataException("Explicit file targets are required.");
            foreach (var path in deleteTargets) FileLease.DeleteTree(path);
            data = new { deleted = true };
            break;
        case "tree-entries":
            if (request.FileTargets is not [var listed]) throw new InvalidDataException("Exactly one target is required.");
            data = new { entries = FileLease.Entries(listed) };
            break;
        case "matching-delete":
            RequireConfirmation(request);
            if (request.FileTargets is not [var matched] || request.Entries is not { } expected) throw new InvalidDataException("Exactly one target and its backed-up entries are required.");
            data = new { kept = FileLease.DeleteMatching(matched, expected) };
            break;
        case "empty-folder-delete":
            RequireConfirmation(request);
            if (request.FileTargets is not [var emptyFolder]) throw new InvalidDataException("Exactly one folder is required.");
            data = new { deleted = FileLease.DeleteEmptyFolder(emptyFolder) };
            break;
        case "cleanup-exclusions-check":
            if (request.FixtureDataRoot is { } fixtureDataRoot && !ChecksFixturePolicy(fixtureDataRoot))
                throw new InvalidDataException("This cleanup host cannot check that test fixture's exclusion list.");
            var exclusions = new CleanupExclusionMatcher(new CleanupExclusionStore(CleanupExclusionStore.DefaultPath).Read().Exclusions);
            foreach (var path in request.FileTargets ?? throw new InvalidDataException("Explicit file targets are required."))
                if (exclusions.Match(path, directory: true) is { } reason) throw new InvalidDataException(reason);
            data = new { allowed = true };
            break;
        case "cleanup-scan":
            data = Cleanup(request).Scan(CancellationToken.None);
            break;
        case "cleanup-preview":
            data = Cleanup(request).Preview(Require(request.OutputPath, "output path"),
                request.ItemIds ?? throw new InvalidDataException("Select leftover item IDs."), request.OwnershipReviewed == true, request.AcceptKeyRecreation == true);
            break;
        case "cleanup-apply":
            RequireConfirmation(request);
            data = Cleanup(request).Apply(Require(request.PreviewPath, "preview path"),
                Require(request.ReviewHash, "review hash"), Require(request.JournalPath, "journal path"));
            break;
        case "cleanup-restore":
            RequireConfirmation(request);
            PolicyRootSecurity.RequireWrittenAfterProtection(Require(request.JournalPath, "journal path"), OperationsFolder.EarlierBackup(request.JournalPath!));
            data = Cleanup(request).Restore(Require(request.JournalPath, "journal path"));
            break;
        case "cleanup-batch-preview":
            data = CleanupBatch.Preview(Require(request.OutputPath, "output path"), request.CleanupOperations ?? throw new InvalidDataException("Application cleanup reviews are required."));
            break;
        case "cleanup-batch-apply":
            RequireConfirmation(request);
            PolicyRootSecurity.RequireConfirmedEarlierVersion(Require(request.JournalPath, "journal path"), request.AcceptEarlierVersion == true);
            data = Batch(request).Apply(Require(request.PreviewPath, "preview path"), Require(request.ReviewHash, "review hash"), Require(request.JournalPath, "journal path"), request.CancellationId);
            break;
        case "cleanup-batch-cancel":
            RequireConfirmation(request);
            data = CleanupBatch.Cancel(Require(request.JournalPath, "journal path"));
            break;
        case "cleanup-batch-restore":
            RequireConfirmation(request);
            PolicyRootSecurity.RequireWrittenAfterProtection(Require(request.JournalPath, "journal path"), OperationsFolder.EarlierBackup(request.JournalPath!));
            data = Batch(request).Restore(Require(request.JournalPath, "journal path"), request.RestoreAppIds);
            break;
        default: throw new InvalidDataException("Unknown optimizer action.");
    }
    if (action != "protected-session-watch") Console.WriteLine(JsonSerializer.Serialize(new { schemaVersion = 1, status = "completed", data }, OperationFiles.Json));
}
catch (Exception error)
{
    if (args.FirstOrDefault() != "protected-session-watch") Console.WriteLine(JsonSerializer.Serialize(new { schemaVersion = 1, status = "failed", error = new { type = error.GetType().Name, message = error.Message } }, OperationFiles.Json));
    Environment.ExitCode = args.FirstOrDefault() == "policy-run" && Publication.Refusal(error) is not null ? 2 : 1;
}

static TweakCatalog ReadTweakCatalog(string root, bool custom = true)
{
    var catalog = OperationFiles.Read<TweakCatalog>(Path.Combine(root, "backend", "catalogs", "windows-tweaks.json"));
    catalog.Validate();
    return custom ? CustomTweaks.Merge(catalog) : catalog;
}
static TweakEngine Tweaks(HostRequest request) => new(ReadTweakCatalog(RuntimeEnvironment.AppRoot(request.RepoRoot)),
    request.FixturePath is null ? new RegistryTweakStore() : new FileTweakStore(request.FixturePath));
static Func<ITweakStore>? RestoreStore(HostRequest request) =>
#if GOVERNOR_TEST_HOOKS
    FixtureRestoreStore(request);
static Func<ITweakStore>? FixtureRestoreStore(HostRequest request) =>
    request.FixturePath is { } fixture ? () => new FileTweakStore(fixture) : null;
#else
    null;
#endif
static bool ChecksFixturePolicy(string fixtureDataRoot) =>
#if GOVERNOR_TEST_HOOKS
    TestStorage.DataRoot is { } dataRoot && string.Equals(Path.TrimEndingDirectorySeparator(Path.GetFullPath(fixtureDataRoot)), Path.TrimEndingDirectorySeparator(dataRoot), StringComparison.OrdinalIgnoreCase);
#else
    false;
#endif
static void WriteNewTweakPreview(string path, object plan) =>
    OperationFiles.WriteBytes(path, JsonSerializer.SerializeToUtf8Bytes(plan, OperationFiles.Json), replace: false);

static void StartProtectedWatch(string repoRoot, string root, string operationId)
{
    var path = Path.Combine(root, "watch-request.json");
    OperationFiles.Write(path, new { schemaVersion = 1, repoRoot, sessionRoot = root, operationId, confirm = true });
    var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
    RuntimeEnvironment.Apply(start);
    if (string.Equals(Path.GetFileNameWithoutExtension(Environment.ProcessPath), "dotnet", StringComparison.OrdinalIgnoreCase))
        start.ArgumentList.Add(System.Reflection.Assembly.GetEntryAssembly()!.Location);
    start.ArgumentList.Add("protected-session-watch"); start.ArgumentList.Add(path);
    using var watcher = Process.Start(start) ?? throw new InvalidOperationException("The recovery watcher did not start.");
}

static byte[] ReadInput()
{
    using var input = Console.OpenStandardInput();
    using var buffer = new MemoryStream();
    input.CopyTo(buffer);
    var bytes = buffer.ToArray();
    return bytes is [0xEF, 0xBB, 0xBF, ..] ? bytes[3..] : bytes;
}

static string Require(string? value, string name) => string.IsNullOrWhiteSpace(value) ? throw new InvalidDataException("Missing " + name + ".") : value;
static void RequireConfirmation(HostRequest request) { if (request.Confirm != true) throw new InvalidDataException("This operation needs explicit confirmation."); }
static ApplicationCleanup Cleanup(HostRequest request) => new(() => CleanupContextFor(request),
    currentExclusions: () => new CleanupExclusionStore(CleanupExclusionStore.DefaultPath).Read().Exclusions,
    registrationsFolder: ApplicationCleanupRegistrations.DefaultFolder);
static CleanupBatch Batch(HostRequest request) => new((source, appId) => Cleanup(request with { QueueJournalPath = source, AppId = appId }));

static CleanupAuthority Authority(HostRequest request, out byte[]? snapshot)
{
#if GOVERNOR_TEST_HOOKS
    string[] fixture = ["-AllowFixtureExecution"];
#else
    string[] fixture = [];
#endif
    var source = Require(request.QueueJournalPath, "removal queue journal");
    snapshot = OperationFiles.ReadOnlyHost ? OperationFiles.ReadBytes<JsonElement>(source) : null;
    string[] arguments = ["-QueueJournalPath", source, "-AppId", Require(request.AppId, "app ID")];
    if (snapshot is not null) fixture = [.. fixture, "-QueueFromInput"];
    var result = RunScript(RuntimeEnvironment.AppRoot(request.RepoRoot), "Get-CleanupAuthority.ps1", arguments, fixture, snapshot);
    return result.Deserialize<CleanupAuthority>(OperationFiles.Json) ?? throw new InvalidDataException("Cleanup authority was not returned.");
}

static CleanupContext CleanupContextFor(HostRequest request)
{
    var authority = Authority(request, out var snapshot);
    authority.Verify(Require(request.AppId, "app ID"), authority.ProviderIdentityHash);
    var source = Path.GetFullPath(Require(request.QueueJournalPath, "queue journal"));
    var queue = snapshot is null ? OperationFiles.Read<JsonElement>(source) : OperationFiles.Deserialize<JsonElement>(snapshot);
    var entries = queue.GetProperty("plan").GetProperty("entries").EnumerateArray().ToArray();
    var selected = entries.Where(entry => entry.GetProperty("appId").GetString() == request.AppId).ToArray();
    if (selected.Length != 1 || !selected[0].TryGetProperty("appSnapshot", out var app)) throw new InvalidDataException("The completed queue has no unique saved application metadata.");
    var snapshots = entries.Select(entry =>
    {
        if (!entry.TryGetProperty("appSnapshot", out var snapshot)) throw new InvalidDataException("Removal queue ownership metadata is incomplete.");
        var application = Application(snapshot);
        if (application.AppId != entry.GetProperty("appId").GetString()) throw new InvalidDataException("Saved ownership metadata belongs to another queue entry.");
        return application;
    }).ToArray();
    string[] inventoryArguments = [], inventorySwitches = [];
    var fixtureFolderOnly = false;
#if GOVERNOR_TEST_HOOKS
    var plan = queue.GetProperty("plan");
    if (plan.TryGetProperty("fixtureUninstallKey", out var fixtureKey) && fixtureKey.GetString() is { Length: > 0 } key)
    {
        inventoryArguments = ["-FixtureUninstallKey", key];
        inventorySwitches = ["-AllowFixtureExecution"];
    }
    else fixtureFolderOnly = plan.TryGetProperty("fixtureRoot", out var fixtureRoot) && fixtureRoot.GetString() is { Length: > 0 };
#endif
    var empty = "{\"complete\":true,\"apps\":[],\"registrations\":[],\"firstVersionRegistrations\":[],\"locationErrors\":[]}";
    var inventory = fixtureFolderOnly
        ? JsonDocument.Parse(empty).RootElement
        : RunScript(RuntimeEnvironment.AppRoot(request.RepoRoot), "Get-InstalledAppInventory.ps1", inventoryArguments, inventorySwitches);
    var complete = inventory.TryGetProperty("complete", out var known) && known.ValueKind == JsonValueKind.True;
    var peers = inventory.GetProperty("apps").EnumerateArray().Select(Application).Concat(snapshots).Distinct().ToArray();
    (string, string)[] Listed(string name) => inventory.GetProperty(name).EnumerateArray()
        .Select(entry => (entry.GetProperty("registration").GetString()!, entry.GetProperty("fingerprint").GetString()!))
        .ToArray();
    return new(source, authority, Application(app), peers, complete)
    {
        Fingerprints = Listed("registrations"),
        FirstVersionFingerprints = Listed("firstVersionRegistrations"),
        LocationsComplete = inventory.GetProperty("locationErrors").GetArrayLength() == 0,
    };
}

static CleanupApplication Application(JsonElement app)
{
    string? Text(string name) => app.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    return new()
    {
        AppId = Text("appId") ?? throw new InvalidDataException("Inventory app identity is missing."),
        DisplayName = Text("displayName") ?? throw new InvalidDataException("Inventory app name is missing."),
        Publisher = Text("publisher"), InstallLocation = Text("installLocation"), PackageFamilyName = Text("packageFamilyName"),
        ExternalLocation = Text("externalLocation"),
    };
}

static JsonElement RunScript(string repoRoot, string script, string[] arguments, string[] switches, byte[]? input = null)
{
    var parameters = new List<(string, object)>();
    if (arguments.Length % 2 != 0) throw new InvalidDataException("Provider parameters must be name/value pairs.");
    for (var index = 0; index < arguments.Length; index += 2) parameters.Add((arguments[index], arguments[index + 1]));
    foreach (var name in switches) parameters.Add((name, true));
    var start = RuntimeEnvironment.PowerShell(Path.Combine(repoRoot, "backend", "scripts", script), parameters);
    start.RedirectStandardInput = input is not null;
    using var process = Process.Start(start) ?? throw new InvalidOperationException("The Windows provider did not start.");
    var output = process.StandardOutput.ReadToEndAsync();
    var errors = process.StandardError.ReadToEndAsync();
    var written = input is null ? Task.CompletedTask : SendInput(process.StandardInput, input);
    if (!process.WaitForExit(60000)) { process.Kill(entireProcessTree: true); process.WaitForExit(); throw new TimeoutException("The Windows inventory provider did not finish."); }
    var text = output.GetAwaiter().GetResult();
    var stderr = errors.GetAwaiter().GetResult();
    if (process.ExitCode != 0) throw new InvalidOperationException(script + " failed with exit " + process.ExitCode + ": " + stderr);
    written.GetAwaiter().GetResult();
    using var document = JsonDocument.Parse(text);
    return document.RootElement.Clone();

    static async Task SendInput(StreamWriter writer, byte[] bytes)
    {
        using (writer) await writer.BaseStream.WriteAsync(bytes);
    }
}

sealed record HostRequest
{
    public bool OwnedRead { get; init; }
    public required int SchemaVersion { get; init; }
    public required string RepoRoot { get; init; }
    public string? FixturePath { get; init; }
    public string? CustomSettingsPath { get; init; }
    public string? SelectedFilePath { get; init; }
    public bool? AllowFreshRestorePoint { get; init; }
    public bool? PartialStatus { get; init; }
    public string[]? SettingIds { get; init; }
    public string? ProfileId { get; init; }
    public string? PresetId { get; init; }
    public TweakSelection[]? Selections { get; init; }
    public int? ProcessId { get; init; }
    public string? GamePath { get; init; }
    public string? ControlsPath { get; init; }
    public string? SessionRoot { get; init; }
    public string? OperationId { get; init; }
    public bool? AcceptLauncherScope { get; init; }
    public AffinityState? Affinity { get; init; }
    public Dictionary<string, JsonElement>? Controls { get; init; }
    public CpuSelection? CpuSelection { get; init; }
    public string? OutputPath { get; init; }
    public string? PreviewPath { get; init; }
    public string? ReviewHash { get; init; }
    public string? JournalPath { get; init; }
    public bool? Confirm { get; init; }
    public bool? AcceptDataLoss { get; init; }
    public bool? AcceptEarlierVersion { get; init; }
    public bool? Progress { get; init; }
    public string? PolicyRoot { get; init; }
    public string? OperationsRoot { get; init; }
    public SavedProcessRule? Rule { get; init; }
    public string? RuleId { get; init; }
    public double? DurationSeconds { get; init; }
    public bool? Paused { get; init; }
    public string? QueueJournalPath { get; init; }
    public string? AppId { get; init; }
    public string[]? ItemIds { get; init; }
    public bool? OwnershipReviewed { get; init; }
    public bool? AcceptKeyRecreation { get; init; }
    public CleanupPart[]? CleanupOperations { get; init; }
    public string? CancellationId { get; init; }
    public CleanupExclusions? Exclusions { get; init; }
    public string? ExpectedRevision { get; init; }
    public string[]? FileTargets { get; init; }
    public string? FixtureDataRoot { get; init; }
    public TreeEntry[]? Entries { get; init; }
    public string[]? RestoreAppIds { get; init; }
}
