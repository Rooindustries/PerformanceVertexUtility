using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.OptimizationSuite;
using RooIndustries.OptimizationSuite.Helpers;
using RooIndustries.OptimizationSuite.Models;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.OptimizationSuite.ViewModels;
using RooIndustries.Optimizer;

static class UndoChangesChecks
{
    private static readonly string[] Jargon =
    [
        "restorable", "Reversible", "restraint", "Restrained", "Status unavailable", "Backed up", "session backup", "recovery state", "needs recovery", "Interrupted change",
        "verification", "readback", "requested controls", "Partially applied", "Needs recovery", "needs attention", "value changes", "selected settings", "No active profile",
        "Review profile", "saved profiles", "Saved settings", "stepped back", "overnor", "No rules", "could not", "process settings", "file-permissions-", "restore-point-",
        "AboveNormal", "BelowNormal", "RealTime", "restartRequired", "notFound", "leftAsSet", "steppedBack", "notPutBack", "awaiting-restart", "0x", "\u2014", "  ",
    ];
    private static readonly string[] UndoColumn = ["Undo in Games", "Undo in Background limits", "Undo in Running apps", "Undo in Windows", "Done", "Nothing to undo", "Couldn't check"];
    private static readonly string Folder = OperatingSystem.IsWindows() ? @"C:\Fixture\" : "/fixture/";

    public static async Task RunAsync(Action<bool, string> check)
    {
        var savedGame = App.Live.GameStatusModel;
        var savedRestraint = App.Live.GovernorStatusModel;
        var savedGovernor = App.Operations.Governor;
        var savedSessions = App.Operations.GameSessions;
        var savedWindows = App.Operations.WindowsRecovery;
        var savedChoices = App.Operations.WindowsChoices;
        var savedBios = RestoreLogsViewModel.BiosChanged;
        try
        {
            RestoreLogsViewModel.BiosChanged = () => true;
            await BusyPcAsync(check);
            RestoreLogsViewModel.BiosChanged = () => false;
            await ProfileNamesAsync(check);
            await FromRowAsync(check);
            await OutcomesAsync(check);
            await ReloadsAsync(check);
            await RulesRowAsync(check);
            await HeadlinesAsync(check);
            Page(check);
        }
        finally
        {
            App.Live.GameStatusModel = savedGame;
            App.Live.GovernorStatusModel = savedRestraint;
            App.Operations.Governor = savedGovernor;
            App.Operations.GameSessions = savedSessions;
            App.Operations.WindowsRecovery = savedWindows;
            App.Operations.WindowsChoices = savedChoices;
            RestoreLogsViewModel.BiosChanged = savedBios;
        }
    }

    private static async Task BusyPcAsync(Action<bool, string> check)
    {
        var tuned = new SessionChangedItem { ProcessId = 10, ProcessName = "cs2", OriginalPriorityClass = "Normal", AppliedPriorityClass = "AboveNormal", RestoredPriorityClass = "Normal" };
        var idle = new SessionChangedItem { ProcessId = 11, ProcessName = "discord", OriginalPriorityClass = "BelowNormal", AppliedPriorityClass = "Idle" };
        App.Live.GameStatusModel = new GameTuneSessionStatus { DryRun = false, Status = "active", Restorable = true, ChangedItems = [tuned, idle], RestoredItems = [tuned] };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus
        {
            DryRun = false, Status = "active", Restorable = true,
            ActiveRestraints = [new ActiveRestraint { ProcessId = 12, ProcessName = "steamwebhelper", RuleId = "fixture" }, new ActiveRestraint { ProcessId = 13, ProcessName = "onedrive", RuleId = "fixture" }],
        };
        var chrome = GovernorChecks.Process(100, Folder + "chrome.exe");
        var obs = GovernorChecks.Process(101, Folder + "obs64.exe");
        var rule = GovernorChecks.Rule("11111111111111111111111111111111", "Chrome rule", Folder + "chrome.exe", true);
        App.Operations.Governor = GovernorChecks.Snapshot(false, [rule],
            new(GovernorChecks.Host("running", [GovernorChecks.Instance(chrome, "cpuPriority", "active"), GovernorChecks.Instance(obs, "cpuPriority", "restored", "leftAsSet")]), true, null),
            new() { [GovernorChecks.Instance(chrome, "cpuPriority", "active").JournalPath] = GovernorChecks.Journal(chrome, GovernorChecks.Owner, ("cpuPriority", JsonSerializer.SerializeToElement("High", OperationFiles.Json))) },
            new GovernorTaskState("task", true, true, true, 0x00041301, true));
        App.Operations.GameSessions =
        [
            Session("on", "active", "applied", "applied", "applied", true),
            Session("done", "stopped", "restored", "cleared", "restored", false),
            Session("relaunch", "stopped", "restored", "cleared", "restartRequired", false, journal: false),
            Session("stuck", "recoveryRequired", "applied", "applied", "applied", false),
            Session("unknown", "active", "applied", "applied", "applied", null),
        ];
        var file = new ControlAddress("file-ownership", "selected:" + Folder + "game.cfg", "owner");
        var twinPath = Path.Combine(Folder, "Old", Path.GetFileName(Path.TrimEndingDirectorySeparator(Folder)), "game.cfg");
        var twin = file with { Target = "selected:" + twinPath };
        var earlierPath = Path.Combine(Folder, "Earlier", "first.cfg");
        var place = Path.TrimEndingDirectorySeparator(Folder).Replace('/', '\\');
        var twinPlace = @"…\Old\" + Path.GetFileName(Path.TrimEndingDirectorySeparator(Folder));
        App.Operations.WindowsChoices = new(1, FakeOptimizerService.WindowsContext.Owner, null, []);
        App.Operations.WindowsRecovery = new TweakRecovery(new TweakState
        {
            SchemaVersion = 1, Context = FakeOptimizerService.WindowsContext, Revision = "fixture-revision", Held = [], CreatedKeys = [], Notices = [],
            Profiles =
            [
                Profile("my-settings", 2),
                Profile("file-permissions-0123456789abcdef", 1) with { Controls = [new ControlClaim("file-owner", "take", Read(file), JsonSerializer.SerializeToElement("admins"))] },
                Profile("file-permissions-fedcba9876543210", 1) with { Controls = [new ControlClaim("file-owner", "take", Read(twin), JsonSerializer.SerializeToElement("admins"))] },
                Profile("restore-point-0123456789abcdef", 1),
            ],
            History =
            [
                History("a", "old-tweaks", 4, null),
                History("b", "my-settings", 3, null),
                History("moved", "file-permissions-0123456789abcdef", 0, Read(file with { Target = "selected:" + earlierPath })),
                History("c", "file-permissions-0123456789abcdef", 0, Read(file)),
                History("unrecorded", "file-permissions-fedcba9876543210", 1, null),
                History("d", "restore-point-0123456789abcdef", 1, null),
            ],
        }, null, null);

        var page = new RestoreLogsViewModel();
        await page.InitializeAsync();
        var rows = page.RestoreRows.Select(row => (row.Label, row.Value, row.HasAction ? row.Action : "", row.State)).ToArray();
        check(page.RestoreHeadline == "Couldn't check everything. Reopen Undo to try again." && page.ShowHeadline, "A session that can't be checked is said above the changes that can be undone");
        check(rows.SequenceEqual(new[]
            {
                (Naming.FriendlyName("on"), "Boost is on", "Undo", "safe"), (Naming.FriendlyName("stuck"), "Didn't finish undoing", "Undo", "medium"), (Naming.FriendlyName("unknown"), "Couldn't check this session", "Open", "medium"),
                ("Game priority", "CPU priority changed", "Undo", "safe"), ("Background limits", "Background apps limited", "Undo", "safe"),
                ("App rules", "Running · 1 app changed · Undo pauses every rule", "Undo", "safe"),
                ("Windows settings", "Windows · 2 settings", "Review undo", "safe"), ("File ownership: game.cfg", "Windows · 1 setting · " + place, "Review undo", "safe"),
                ("File ownership: game.cfg", "Windows · 1 setting · " + twinPlace, "Review undo", "safe"), ("Restore point time limit", "Windows · 1 setting", "Review undo", "safe"),
                ("BIOS", "BIOS settings changed", "Open", "safe"),
            }), "Each change that can still be undone has one row with its own Undo, finished sessions have none, and no row shows an internal profile id\n    got: " + string.Join("\n      ", rows));

        var history = page.HistoryRows.Select(row => (row.Action, row.Target, row.Change, row.RestoreText)).ToArray();
        string Show((string Action, string Target, string Change, string RestoreText) row) => row.Action + " | " + row.Target + " | " + row.Change + " | " + row.RestoreText;
        check(history.All(row => UndoColumn.Contains(row.RestoreText)), "Every history row's Undo column says where to undo it, that it's done, or that there's nothing to undo\n    got: " + string.Join("\n      ", history.Select(Show)));
        check(history.Where(row => row.Action == "Game session").Select(row => (row.Change, row.RestoreText)).SequenceEqual(new[]
            {
                ("Boost is on", "Undo in Games"), ("Settings put back", "Done"), ("Settings put back · restart the game to clear its launch priorities", "Done"),
                ("Didn't finish undoing", "Undo in Games"), ("Couldn't check this session", "Undo in Games"),
            }), "Game session history says Done once its settings are back and points to Games for every session that still needs Stop or a look\n    got: " + string.Join("\n      ", history.Select(Show)));
        check(history.Contains(("App rules", "OBS Studio", ProcessControlEngine.LeftAsSet, "Nothing to undo")) && history.Contains(("App rules", "Google Chrome", "Chrome rule · on for this app", "Undo in Running apps")),
            "App rules history names the app and its rule and points to Processes for undo\n    got: " + string.Join("\n      ", history.Select(Show)));
        check(history.Where(row => row.Action == "Game priority").Select(row => (row.Change, row.RestoreText)).SequenceEqual(new[]
            {
                ("CPU priority Normal → Above normal", "Done"), ("CPU priority Below normal → Idle", "Undo in Background limits"), ("CPU priority back to Normal", "Done"),
            }), "Game priority history says CPU priority in words, which row is the undo, and never offers Undo for a change already put back\n    got: " + string.Join("\n      ", history.Select(Show)));
        check(history.Contains(("Background limits", "2 background apps", "Lower priority while your game runs", "Undo in Background limits")), "Background limits history says how many background apps it lowered and where to undo it");
        check(history.Where(row => row.Action == "Windows").Select(row => (row.Target, row.Change, row.RestoreText)).SequenceEqual(new[]
            {
                ("Restore point time limit", "1 change", "Undo in Windows"), ("File ownership: game.cfg", "1 change · " + twinPlace, "Undo in Windows"),
                ("File ownership: game.cfg", "1 change · " + place, "Undo in Windows"), ("File ownership: first.cfg", @"1 change · …\Earlier", "Undo in Windows"),
                ("Windows settings", "3 changes", "Undo in Windows"), ("old-tweaks", "4 changes", "Nothing to undo"),
            }), "Windows history names each profile in words, counts its changes and says whether it can still be undone\n    got: " + string.Join("\n      ", history.Select(Show)));

        check(page.HistoryRows.Where(row => row.Path is not null).Select(row => row.Path).SequenceEqual([twinPath, Folder + "game.cfg", earlierPath])
            && page.HistoryRows.Where(row => row.Path is not null).All(row => row.ChangeName.EndsWith(", " + row.Path, StringComparison.Ordinal)),
            "Past changes read out the path a file had at the time, also after it was moved: " + string.Join(" | ", page.HistoryRows.Where(row => row.Path is not null).Select(row => row.ChangeName)));

        var owned = page.RestoreRows.Where(row => row.Label == "File ownership: game.cfg").ToArray();
        check(owned.Select(row => row.Path).SequenceEqual([Folder + "game.cfg", twinPath]) && owned.All(row => row.ActionName == "Review undo File ownership: game.cfg, " + row.Path && row.ValueName.EndsWith(", " + row.Path, StringComparison.Ordinal)),
            "Two files with the same name read out their full paths on Undo: " + string.Join(" | ", owned.Select(row => row.ActionName + " / " + row.ValueName)));

        var shown = new[] { page.RestoreHeadline }.Concat(page.RestoreRows.SelectMany(row => new[] { row.Label, row.Value }))
            .Concat(page.HistoryRows.SelectMany(row => new[] { row.Time, row.Action, row.Target, row.Change, row.RestoreText })).ToArray();
        Clean(check, shown, "Undo rows on a PC with every kind of change");

        App.Live.GameStatusModel = new GameTuneSessionStatus { DryRun = false, Status = "completed", Restorable = false, ChangedItems = [tuned, idle], RestoredItems = [tuned] };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus { DryRun = false, Status = "completed", Restorable = false, ActiveRestraints = App.Live.GovernorStatusModel.ActiveRestraints };
        page = new RestoreLogsViewModel();
        await page.InitializeAsync();
        var finished = page.HistoryRows.Where(row => row.Action is "Game priority" or "Background limits").Select(row => (row.Change, row.RestoreText)).ToArray();
        check(finished.SequenceEqual(new[]
            {
                ("CPU priority Normal → Above normal", "Done"), ("CPU priority Below normal → Idle", "Nothing to undo"), ("CPU priority back to Normal", "Done"),
                ("Lower priority while your game runs", "Nothing to undo"),
            }), "A finished Game priority or Background limits run with no backup left never offers Undo in Games for its old changes\n    got: " + string.Join(" | ", finished));
    }

    private static async Task ProfileNamesAsync(Action<bool, string> check)
    {
        async Task<(string Rows, string History)> Shown(string[] active, string[] history, string[]? choices)
        {
            App.Operations.WindowsRecovery = new TweakRecovery(new TweakState
            {
                SchemaVersion = 1, Context = FakeOptimizerService.WindowsContext, Revision = "fixture-revision", Held = [], CreatedKeys = [], Notices = [],
                Profiles = active.Select(id => Profile(id, 1)).ToArray(), History = history.Select(id => History(id, id, 1, null)).ToArray(),
            }, null, null);
            App.Operations.WindowsChoices = choices is null ? null : new(1, FakeOptimizerService.WindowsContext.Owner, "fixture-revision", choices.Select(id => new TweakSavedChoices(id, [])).ToArray());
            var page = new RestoreLogsViewModel();
            await page.InitializeAsync();
            var rows = string.Join(", ", page.RestoreRows.Where(row => row.Kind == UndoKind.OpenWindowsProfile).Select(row => row.Label + " = " + row.Target));
            App.Operations.CatalogRead = () => Task.FromResult(new TweakCatalogResult(new(1, "fixture", [], []), "fixture"));
            App.Operations.InspectionRead = () => Task.FromResult(new TweakInspection(FakeOptimizerService.WindowsContext, "fixture", App.Operations.WindowsRecovery.State, []));
            try
            {
                var windows = new WindowsTweaksViewModel(); await windows.RefreshCommand.ExecuteAsync(null);
                var listed = string.Join(", ", windows.Profiles.Where(profile => active.Contains(profile.Id)).Select(profile => profile + " = " + profile.Id));
                check((choices is null || listed == rows) && rows.Contains(windows.ProfileName + " = my-settings"), "The Windows page and Undo give each profile the same name: " + listed + " with " + windows.ProfileName + " in the box; Undo " + rows + "; " + windows.Status);
            }
            finally { App.Operations.CatalogRead = null; App.Operations.InspectionRead = null; }
            return (rows,
                string.Join(", ", page.HistoryRows.Where(row => row.Action == "Windows").Select(row => row.Target + row.Source + ": " + row.Change)));
        }
        const string Own = "Windows settings", BuiltIn = "my-settings";
        var both = await Shown([BuiltIn, Own], [BuiltIn, Own], []);
        check(both == ("my-settings = my-settings, Windows settings = Windows settings", "Windows settings: 1 change, my-settings · Windows: 1 change"), "Undo tells the built-in profile from a saved one called Windows settings: " + both);
        var similar = await Shown([BuiltIn, "Windowsfoo"], [BuiltIn, "Windowsfoo"], []);
        check(similar == ("Windows settings = my-settings, Windowsfoo = Windowsfoo", "Windowsfoo · Windows: 1 change, Windows settings: 1 change"), "Undo hides the source only when the name starts with it as a whole word: " + similar);
        var saved = await Shown([BuiltIn], [BuiltIn], [Own]);
        check(saved == ("my-settings = my-settings", "my-settings · Windows: 1 change"), "Undo keeps the name Windows settings for a profile that only has saved choices: " + saved);
        var undone = await Shown([BuiltIn], [BuiltIn, Own], []);
        check(undone == ("my-settings = my-settings", "Windows settings: 1 change, my-settings · Windows: 1 change"), "Undo keeps the two apart while its history still lists the removed profile: " + undone);
        var alone = await Shown([BuiltIn], [BuiltIn], [BuiltIn]);
        check(alone == ("Windows settings = my-settings", "Windows settings: 1 change"), "Without such a profile the built-in one is called Windows settings: " + alone);
        var unread = await Shown([BuiltIn], [BuiltIn], null);
        check(unread == ("my-settings = my-settings", "my-settings · Windows: 1 change"), "While the saved choices can't be read the built-in one is called my-settings: " + unread);
    }

    private static async Task FromRowAsync(Action<bool, string> check)
    {
        App.Live.GameStatusModel = new GameTuneSessionStatus { Status = "notFound", Restorable = false };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus { Status = "notFound", Restorable = false };
        App.Operations.Governor = GovernorChecks.Snapshot(false, [], new(GovernorChecks.Host("stopped", []), false, null));
        App.Operations.WindowsRecovery = new TweakRecovery(null, null, null);
        App.Operations.GameSessions = [Session("on", "active", "applied", "applied", "applied", true), Session("other", "active", "applied", "applied", "applied", true)];
        var stop = App.Operations.GameStop;
        var stopped = new List<string>();
        try
        {
            App.Operations.GameStop = root =>
            {
                stopped.Add(root);
                var done = Session("on", "stopped", "restored", "cleared", "restored", false);
                App.Operations.GameSessions = [done, App.Operations.GameSessions[1]];
                return done.Worker;
            };
            var page = new RestoreLogsViewModel();
            await page.InitializeAsync();
            check(page.RestoreHeadline == "You have changes you can undo." && !page.ShowHeadline, "With changes to undo and everything checked the rows speak for themselves");
            var row = page.RestoreRows[0];
            await page.UndoAsync(row);
            check(stopped.SequenceEqual([row.Target!]) && page.UndoStatus == row.Label + " is back to its old settings" && page.RestoreRows.Single().Target != row.Target && page.CanUndo,
                "Undo on a row stops only that session, says it's back and takes the row away\n    got: " + page.UndoStatus + " / " + page.UndoDetail + " / " + page.RestoreRows.Count);
            App.Operations.GameStop = _ => throw new InvalidOperationException("fixture refusal");
            row = page.RestoreRows.Single();
            await page.UndoAsync(row);
            check(page.UndoStatus == "Couldn't undo " + row.Label && page.UndoDetail == "fixture refusal" && page.RestoreRows.Count == 1 && page.CanUndo, "An undo that fails says why and keeps its row");
        }
        finally { App.Operations.GameStop = stop; }
    }

    private static void Quiet()
    {
        App.Live.GameStatusModel = new GameTuneSessionStatus { Status = "notFound", Restorable = false };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus { Status = "notFound", Restorable = false };
        App.Operations.Governor = GovernorChecks.Snapshot(false, [], new(GovernorChecks.Host("stopped", []), false, null));
        App.Operations.WindowsRecovery = new TweakRecovery(null, null, null);
        App.Operations.GameSessions = [];
    }

    private static async Task OutcomesAsync(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "app-sweep-undo-row-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var live = App.Live;
        var operations = App.Operations;
        var saved = (live.GameTuneStatusText, live.GameTuneRestoreText, live.GovernorStatusText, live.GovernorRestoreText, live.ProcessRestoreText, live.LastError, live.OperationError, live.ProcessProfileRecovery);
        var hooks = (operations.GameStop, operations.GameRecover, operations.RetryRestore, operations.Restores, operations.ProcessPointer, operations.PolicyWorkerError);
        try
        {
            live.LastError = live.OperationError = null;
            async Task Expect(string label, UndoKind kind, string status, string? detail = null)
            {
                var page = new RestoreLogsViewModel();
                await page.InitializeAsync();
                var row = page.RestoreRows.FirstOrDefault(item => item.Kind == kind);
                if (row is null) { check(false, label + ": the row is there\n    got: " + string.Join(" | ", page.RestoreRows)); return; }
                await page.UndoAsync(row);
                check(page.UndoStatus == status && (detail is null || page.UndoDetail == detail) && page.CanUndo, label + "\n    got: " + page.UndoStatus + " / " + page.UndoDetail);
            }

            foreach (var hosted in new[] { true, false })
            {
                var name = hosted ? "Stopping a boosted game" : "Undoing a boost that stopped by itself";
                async Task Game(string label, Func<string, ProtectedSessionStatus> result, string status, string? detail = null)
                {
                    Quiet();
                    operations.GameSessions = [Session("game", hosted ? "active" : "recoveryRequired", "applied", "applied", "applied", hosted)];
                    if (!hosted) operations.GameSessions = [new(operations.GameSessions[0].SessionRoot, operations.GameSessions[0].Worker with { Error = "The worker exited; saved state requires recovery." })];
                    operations.GameStop = target =>
                    {
                        var after = result(target);
                        operations.GameSessions = [new(target, after)];
                        return after;
                    };
                    await Expect(name + label, UndoKind.StopGame, status, detail);
                }
                await Game(" that is put back says it's back", _ => Session("game", "stopped", "restored", "cleared", "restored", false).Worker, "Game is back to its old settings");
                await Game(" that is still open says to restart it, not that it's back", _ => Session("game", "stopped", "restored", "cleared", "restartRequired", false, journal: false).Worker,
                    "Game: Settings put back · restart the game to clear its launch priorities");
                await Game(" whose value another program changed doesn't say it's back", _ => Session("game", "stopped", "restored", "cleared", "restored", false, error: ProcessControlEngine.LeftAsSet).Worker,
                    "Game: Some settings were left as another program set them");
                await Game(" that keeps a setting says it didn't finish", _ => Session("game", "recoveryRequired", "restored", "cleared", "conflict", false).Worker, "Game: Didn't finish undoing");
                foreach (var (state, status, detail) in new[] { ("stoppedWithErrors", "Game is back to its old settings", ""), ("recoveryRequired", "Game: Didn't finish undoing", "") })
                {
                    var failed = Session("game", state, "restored", "cleared", "restored", false).Worker;
                    failed.State!.Errors.Add("fixture earlier error");
                    await Game(" that ends as " + state + " never shows its raw errors", _ => failed, status, detail);
                    var past = new RestoreLogsViewModel();
                    await past.InitializeAsync();
                    check(past.HistoryRows.All(item => !item.Change.Contains("fixture earlier error", StringComparison.Ordinal)), name + " that ends as " + state + " keeps raw errors out of Past changes");
                }
                await Game(" while its launcher is open says to close it", _ => Session("game", "recoveryRequired", "restored", "applied", "restored", false).Worker with { Error = "The boost stopped unexpectedly.", LauncherOpen = true },
                    "Game: Didn't finish undoing", "Close Game, then select Undo.");
                await Game(" of another Windows account says so", _ => new(null, false, @"C:\Fixture is recorded for another Windows account (S-1-5-21-1), so this account cannot take its save lock."),
                    "Game: This boost was started from another Windows account", "");
                await Game(" that can't be checked says so", _ => Session("game", "stopped", "restored", "cleared", "restored", null).Worker, "Game: Couldn't check this session");
                await Game(" that is refused says why", _ => throw new InvalidOperationException("fixture refusal"), "Couldn't undo Game", "fixture refusal");
            }

            Quiet();
            operations.GameSessions = [Session("game", "active", "applied", "applied", "applied", true)];
            operations.GameStop = target =>
            {
                operations.GameSessions = [new(target, Session("game", "stopped", "restored", "cleared", "restored", false).Worker)];
                return operations.GameSessions[0].Worker;
            };
            var away = new RestoreLogsViewModel();
            await away.InitializeAsync();
            var bios = RestoreLogsViewModel.BiosChanged;
            var reading = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            using var release = new ManualResetEventSlim();
            RestoreLogsViewModel.BiosChanged = () => { reading.TrySetResult(); release.Wait(TimeSpan.FromSeconds(30)); return false; };
            try
            {
                var undoing = away.UndoAsync(away.RestoreRows.Single(row => row.Kind == UndoKind.StopGame));
                await reading.Task.WaitAsync(TimeSpan.FromSeconds(30));
                away.Closed(); away.Opened();
                release.Set();
                await undoing;
            }
            finally { release.Set(); RestoreLogsViewModel.BiosChanged = bios; }
            await away.ReloadAsync();
            var kept = away.UndoStatus;
            away.Closed(); away.Opened();
            await away.ReloadAsync();
            check(kept == "Game is back to its old settings" && away.UndoStatus == "", "Leaving Undo during an undo and coming back while the list loads keeps the result until the next visit\n    got: " + kept + " / " + away.UndoStatus);

            foreach (var (kind, action, title) in new[] { (UndoKind.GamePriority, "performance.gameTune", "Game priority"), (UndoKind.BackgroundLimits, "performance.governor", "Background limits") })
            {
                var session = Path.Combine(root, action + "-session.json");
                var backup = Path.Combine(root, action + "-backup.json");
                File.WriteAllText(session, JsonSerializer.Serialize(new { sessionId = "s", profileId = "p", dryRun = false, restorable = true, backupManifestPath = backup }));
                File.WriteAllText(backup, JsonSerializer.Serialize(new { actionId = action + ".startSession", sessionId = "s", profileId = "p", backupId = "b", dryRun = false, snapshots = new[] { new { processId = 1 } } }));
                string Envelope(string step, string status) => JsonSerializer.Serialize(new { actionId = action + step, sessionId = "s", profileId = "p", sessionPath = session, backupManifestPath = backup, dryRun = false, restorable = true, status, sessionStatus = "active", result = new { status } });
                async Task Tune(string label, string? result, string status)
                {
                    Quiet();
                    live.LastError = result is null ? "fixture timeout" : null;
                    if (kind == UndoKind.GamePriority)
                    {
                        live.GameStatusModel = new GameTuneSessionStatus { DryRun = false, Status = "active", Restorable = true };
                        (live.GameTuneStatusText, live.GameTuneRestoreText) = (Envelope(".sessionStatus", "active"), result);
                    }
                    else
                    {
                        live.GovernorStatusModel = new ProcessGovernorSessionStatus { DryRun = false, Status = "active", Restorable = true };
                        (live.GovernorStatusText, live.GovernorRestoreText) = (Envelope(".sessionStatus", "active"), result);
                    }
                    await Expect(title + label, kind, status);
                    live.LastError = null;
                }
                await Tune(" that is put back says it's undone", Envelope(".stopSession", "rolledBack"), title + " undone");
                await Tune(" that isn't put back asks for a look", Envelope(".stopSession", "failed"), "Undo needs attention");
                await Tune(" without an answer says it couldn't confirm", null, "Couldn't confirm undo");
            }

            var profile = Path.Combine(root, "profile.json");
            File.WriteAllText(profile, JsonSerializer.Serialize(new { actionId = "performance.applyProfile", backupId = "b", profileId = "p", dryRun = false, snapshots = new[] { new { processId = 1 } } }));
            string Rollback(string status) => JsonSerializer.Serialize(new { actionId = "performance.rollbackProfile", dryRun = false, status, backup = new { backupId = "b", location = profile }, result = new { status, changedItems = Array.Empty<object>() } });
            foreach (var (label, result, status) in new[]
            {
                ("Background priorities that are put back say so", Rollback("success"), "Changes undone"), ("Background priorities that aren't put back ask for a look", Rollback("partial"), "Undo needs attention"),
                ("Background priorities without an answer say it couldn't confirm", null, "Couldn't confirm undo"),
            })
            {
                Quiet();
                live.ProcessProfileRecovery = new ProcessProfileRecovery(profile, "b", "g");
                live.LastError = result is null ? "fixture timeout" : null;
                live.ProcessRestoreText = result;
                await Expect(label, UndoKind.BackgroundPriorities, status);
            }
            live.ProcessProfileRecovery = null;
            live.LastError = null;

            var chrome = GovernorChecks.Process(100, Folder + "chrome.exe");
            var rule = GovernorChecks.Rule("11111111111111111111111111111111", "Chrome rule", Folder + "chrome.exe", true);
            var task = new GovernorTaskState("task", true, true, true, 0x00041301, true);
            GovernorSnapshot Rules(bool paused, bool? running, params PolicyInstance[] instances)
                => GovernorChecks.Snapshot(paused, [rule], new(GovernorChecks.Host(running == true ? "running" : "stopped", instances), running, null), task: task);
            var stuck = GovernorChecks.Instance(chrome, "cpuPriority", "conflict", "error", "x");
            var left = GovernorChecks.Instance(chrome, "cpuPriority", "restored", "leftAsSet");
            foreach (var (label, after, status) in new[]
            {
                ("App rules retry that puts everything back says so", Rules(true, false), "App rules: The old settings are back."),
                ("App rules retry says when another program's value was kept", Rules(true, false, left), "App rules: Some settings were left as another program set them."),
                ("App rules retry that can't put a setting back says so", Rules(true, false, stuck), "App rules: Some settings still could not be put back."),
                ("App rules retry that can't be checked says so", Rules(true, null, stuck), "App rules: Couldn't confirm the old settings are back."),
            })
            {
                Quiet();
                operations.Governor = Rules(true, false, stuck);
                operations.RetryRestore = () => { operations.Governor = after; return Task.FromResult(GovernorChecks.Host("stopped", [])); };
                await Expect(label, UndoKind.RetryRules, status);
            }
            Quiet();
            operations.Governor = Rules(true, false, stuck);
            operations.RetryRestore = () => throw new InvalidOperationException("fixture refusal");
            await Expect("App rules retry that is refused says why", UndoKind.RetryRules, "Couldn't undo App rules", "fixture refusal");

            var active = GovernorChecks.Instance(chrome, "cpuPriority", "active");
            foreach (var (label, after, status) in new[]
            {
                ("Pausing App rules says the settings are back once they are", Rules(true, false), "App rules paused: The old settings are back."),
                ("Pausing App rules says when another program's value was kept", Rules(true, false, left), "App rules paused: Some settings were left as another program set them."),
                ("Pausing App rules that leaves a setting behind says so", Rules(true, false, stuck), "App rules paused: Some settings still could not be put back."),
                ("Pausing App rules that can't be checked says so", Rules(true, null, active), "App rules paused: Couldn't confirm the old settings are back."),
                ("App rules that didn't pause don't say they did", Rules(false, true, active), "Couldn't confirm app rules paused"),
            })
            {
                Quiet();
                operations.Governor = Rules(false, true, active);
                operations.PolicyWorkerRan = _ => operations.Governor = after;
                await Expect(label, UndoKind.PauseRules, status);
            }
            operations.PolicyWorkerRan = null;
            Quiet();
            operations.Governor = Rules(false, true, active);
            operations.PolicyWorkerError = new InvalidOperationException("fixture refusal");
            await Expect("Pausing App rules that is refused says why", UndoKind.PauseRules, "Couldn't undo App rules", "fixture refusal");
            operations.PolicyWorkerError = null;

            ProcessControlJournal Once(string status, string change, string? kind = null, string? error = null)
            {
                var journal = GovernorChecks.Journal(chrome, GovernorChecks.Owner, ("cpuPriority", JsonSerializer.SerializeToElement("High", OperationFiles.Json)));
                journal.Status = status;
                foreach (var item in journal.Changes) (item.Status, item.ErrorKind, item.Error) = (change, kind, error);
                return journal;
            }
            var row = new UndoRow("Google Chrome", "Changed once in Running apps", "safe", UndoKind.ProcessChange, Folder + "journal.json");
            foreach (var (label, result, status) in new (string, Func<ProcessControlJournal>, string)[]
            {
                ("A one-time app change that is put back says so", () => Once("restored", "restored"), "Google Chrome: Original settings restored."),
                ("A one-time app change says when another program's value was kept", () => Once("restored", "leftAsSet", "leftAsSet", ProcessControlEngine.LeftAsSet), "Google Chrome: " + ProcessControlEngine.LeftAsSet),
                ("A one-time app change whose app closed says that", () => Once("expired", "applied"), "Google Chrome: That app closed, so its temporary settings ended."),
                ("A one-time app change that Windows blocks says so", () => Once("needsReconciliation", "applied", "denied", "denied"), "Google Chrome: Some settings couldn't be restored. Another app changed them or Windows blocked it."),
                ("A one-time app change that is refused says why", () => throw new InvalidOperationException("fixture refusal"), "Couldn't undo Google Chrome"),
            })
            {
                Quiet();
                operations.ProcessPointer = row.Target;
                operations.Restores = _ => result();
                var page = new RestoreLogsViewModel();
                await page.InitializeAsync();
                await page.UndoAsync(row);
                check(page.UndoStatus == status && page.CanUndo, label + "\n    got: " + page.UndoStatus + " / " + page.UndoDetail);
            }
        }
        finally
        {
            (live.GameTuneStatusText, live.GameTuneRestoreText, live.GovernorStatusText, live.GovernorRestoreText, live.ProcessRestoreText, live.LastError, live.OperationError, live.ProcessProfileRecovery) = saved;
            (operations.GameStop, operations.GameRecover, operations.RetryRestore, operations.Restores, operations.ProcessPointer, operations.PolicyWorkerError) = hooks;
            operations.PolicyWorkerRan = null;
            Directory.Delete(root, true);
        }
    }

    private static async Task ReloadsAsync(Action<bool, string> check)
    {
        var stop = App.Operations.GameStop;
        try
        {
            Quiet();
            App.Operations.GameSessions = [Session("on", "active", "applied", "applied", "applied", true)];
            App.Operations.GameStop = _ => (App.Operations.GameSessions = [Session("on", "stopped", "restored", "cleared", "restartRequired", false, journal: false)])[0].Worker;
            var page = new RestoreLogsViewModel();
            await page.InitializeAsync();
            var reload = new TaskCompletionSource<GovernorSnapshot>();
            App.Operations.GovernorRead = () => reload.Task;
            var undo = page.UndoAsync(page.RestoreRows.Single());
            check(!undo.IsCompleted && page.UndoStatus.EndsWith("restart the game to clear its launch priorities", StringComparison.Ordinal) && !page.CanUndo, "Undo buttons stay off until the reload after an undo has finished");
            reload.SetResult(App.Operations.Governor);
            await undo;
            check(page.CanUndo && page.RestoreRows.Count == 0 && page.UndoStatus.EndsWith("restart the game to clear its launch priorities", StringComparison.Ordinal), "The restart note stays after the row goes");
            App.Operations.GovernorRead = null;
            using (DataGeneration.BeginChange()) { }
            await page.RevalidateAsync();
            check(page.UndoStatus == "" && page.UndoDetail == "", "A later reload clears the last undo's result\n    got: " + page.UndoStatus);

            var priorStop = App.Operations.GameStop;
            var sessions = App.Operations.GameSessions;
            App.Operations.GameSessions = [Session("away", "active", "applied", "applied", "applied", true)];
            App.Operations.GameStop = target =>
            {
                var after = Session("away", "stopped", "restored", "cleared", "restartRequired", false, journal: false).Worker;
                App.Operations.GameSessions = [new(target, after)];
                return after;
            };
            var away = new RestoreLogsViewModel();
            async Task Reload() { using (DataGeneration.BeginChange()) { } await away.RevalidateAsync(); }
            away.Opened();
            await away.InitializeAsync();
            var held = new TaskCompletionSource<GovernorSnapshot>();
            App.Operations.GovernorRead = () => held.Task;
            var leaving = away.UndoAsync(away.RestoreRows.Single());
            away.Closed();
            held.SetResult(App.Operations.Governor);
            await leaving;
            App.Operations.GovernorRead = null;
            var arrived = away.UndoStatus;
            away.Opened();
            await Reload();
            await Reload();
            check(arrived.EndsWith("restart the game to clear its launch priorities", StringComparison.Ordinal) && away.UndoStatus == arrived, "An undo that ended while the page was closed shows its result on return\n    got: " + away.UndoStatus);
            away.Closed();
            away.Opened();
            await Reload();
            check(away.UndoStatus == "" && away.UndoDetail == "", "That result goes away after it has been shown once\n    got: " + away.UndoStatus);
            App.Operations.GameStop = priorStop; App.Operations.GameSessions = sessions;

            var context = SynchronizationContext.Current;
            var lookups = new List<bool>();
            App.Operations.JournalRead = () => { lock (lookups) lookups.Add(SynchronizationContext.Current is PageContext); };
            try
            {
                SynchronizationContext.SetSynchronizationContext(new PageContext());
                await new RestoreLogsViewModel().InitializeAsync().ConfigureAwait(false);
            }
            finally { SynchronizationContext.SetSynchronizationContext(context); App.Operations.JournalRead = null; }
            check(lookups.Count == 2 && lookups.All(onPage => !onPage), "Saved app changes are looked up off the page's thread");
        }
        finally
        {
            App.Operations.GameStop = stop;
            App.Operations.GovernorRead = null;
        }
    }

    private sealed class PageContext : SynchronizationContext
    {
        public override void Post(SendOrPostCallback work, object? state) => ThreadPool.QueueUserWorkItem(_ =>
        {
            SetSynchronizationContext(this);
            try { work(state); }
            finally { SetSynchronizationContext(null); }
        });
    }

    private static async Task RulesRowAsync(Action<bool, string> check)
    {
        var chrome = GovernorChecks.Process(100, Folder + "chrome.exe");
        var obs = GovernorChecks.Process(101, Folder + "obs64.exe");
        var off = GovernorChecks.Rule("11111111111111111111111111111111", "Chrome rule", Folder + "chrome.exe", false);
        var on = GovernorChecks.Rule("22222222222222222222222222222222", "OBS rule", Folder + "obs64.exe", true);
        var signedIn = new GovernorTaskState("task", true, true, true, 0x00041301, true);
        var stuck = GovernorChecks.Instance(chrome, "cpuPriority", "conflict", "error", "x");
        var active = GovernorChecks.Instance(obs, "cpuPriority", "active", rule: on.RuleId);
        const string Fix = " · select Start rules in Games > Running apps";
        foreach (var (label, task, instances, value, action, state) in new (string, GovernorTaskState?, PolicyInstance[], string?, string, string)[]
        {
            ("A setting that couldn't be put back has a row while another rule runs", signedIn, [stuck], "Running · 1 app kept a setting that couldn't be put back", "Open", "medium"),
            ("A setting that couldn't be put back is counted next to the apps a rule changed", signedIn, [stuck, active], "Running · 1 app changed · 1 app kept a setting that couldn't be put back · Undo pauses every rule", "Undo", "medium"),
            ("A setting its own running rule stepped back from has no row", signedIn, [GovernorChecks.Instance(chrome, "cpuPriority", "conflict", "error", "x", rule: on.RuleId)], null, "", ""),
            ("Rules that won't start at sign-in say so in amber", signedIn with { Enabled = false }, [], "Running · won't start at sign-in" + Fix, "Open", "medium"),
            ("Rules whose sign-in start can't be confirmed say so in amber next to the apps they changed", null, [active], "Running · 1 app changed · Undo pauses every rule · couldn't confirm sign-in start" + Fix, "Undo", "medium"),
        })
        {
            Quiet();
            App.Operations.Governor = GovernorChecks.Snapshot(false, [off, on], new(GovernorChecks.Host("running", instances), true, null), task: task);
            var page = new RestoreLogsViewModel();
            await page.InitializeAsync();
            var row = page.RestoreRows.SingleOrDefault();
            check(value is null ? row is null && page.RestoreHeadline == Nothing : row?.Value == value && row.Action == action && row.State == state && page.RestoreHeadline != Nothing,
                label + "\n    got: " + row + " / " + page.RestoreHeadline);
        }
    }

    private const string Nothing = "Nothing to undo";

    private static async Task HeadlinesAsync(Action<bool, string> check)
    {
        App.Live.GameStatusModel = new GameTuneSessionStatus { Status = "notFound", Restorable = false };
        App.Live.GovernorStatusModel = new ProcessGovernorSessionStatus { Status = "notFound", Restorable = false };
        App.Operations.Governor = GovernorChecks.Snapshot(false, [], new(GovernorChecks.Host("stopped", []), false, null));
        App.Operations.GameSessions = [];
        var shown = new List<string>();
        async Task<RestoreLogsViewModel> Read(TweakRecovery? windows)
        {
            App.Operations.WindowsRecovery = windows;
            var page = new RestoreLogsViewModel();
            await page.InitializeAsync();
            shown.Add(page.RestoreHeadline);
            shown.AddRange(page.RestoreRows.SelectMany(row => new[] { row.Label, row.Value }));
            shown.AddRange(page.HistoryRows.SelectMany(row => new[] { row.Time, row.Action, row.Target, row.Change, row.RestoreText }));
            return page;
        }
        string Windows(RestoreLogsViewModel page) => page.RestoreRows.Single(row => row.Label == "Windows").Value;

        var page = await Read(new TweakRecovery(null, null, null));
        check(page.RestoreHeadline == "Nothing to undo" && page.ShowHeadline && page.RestoreRows.Count == 0 && !page.HasHistory,
            "A PC with nothing changed says Nothing to undo once and lists no rows");
        RestoreLogsViewModel.BiosChanged = () => throw new IOException("fixture");
        page = await Read(new TweakRecovery(null, null, null));
        check(page.RestoreRows.Single() is { Label: "BIOS", Value: "Couldn't check", Action: "Open" } && page.RestoreHeadline == "Couldn't check everything. Reopen Undo to try again.", "Unreadable BIOS backups say so and still open the BIOS page");
        RestoreLogsViewModel.BiosChanged = () => false;
        page = await Read(null);
        check(page.RestoreHeadline == "Couldn't check everything. Reopen Undo to try again." && Windows(page) == "Couldn't check",
            "An unreadable Windows state says it couldn't check and how to retry");
        var governorError = App.Operations.GovernorError;
        App.Operations.GovernorError = new InvalidOperationException("FULL_LANGUAGE_REQUIRED");
        try { page = await Read(null); }
        finally { App.Operations.GovernorError = governorError; }
        check(Windows(page) == "Couldn't check" && page.RestoreRows.Single(row => row.Label == "App rules").Value == AppLog.Refusal("FULL_LANGUAGE_REQUIRED"),
            "A refused rules read says why on its own row while an unreadable Windows state still says it couldn't check");
        var plan = Plan("op-1", "my-settings");
        page = await Read(new TweakRecovery(null, new ControlJournal(plan, "review", 1), "hash"));
        check(page.RestoreHeadline == "A Windows change didn't finish. Select Review recovery in Windows." && Windows(page) == "A change didn't finish · select Review recovery in Windows",
            "A Windows change cut off part way names the Review recovery button in Windows");
        var state = new TweakState
        {
            SchemaVersion = 1, Context = FakeOptimizerService.WindowsContext, Revision = "fixture-revision", Held = [], CreatedKeys = [], Notices = [], Profiles = [Profile("my-settings", 1)],
            History = [History("op-1", "my-settings", 1, null)],
        };
        page = await Read(new TweakRecovery(state, new ControlJournal(plan, "review", 1, "awaiting-restart"), "hash"));
        check(page.RestoreHeadline == "A Windows feature change needs a restart. After restarting, select Review recovery in Windows."
                && Windows(page) == "Restart your PC, then select Review recovery in Windows",
            "A Windows feature change waiting for a restart says to restart, then finish it with Review recovery, which stays true after the restart until it is checked");
        Clean(check, shown.ToArray(), "Undo headlines and rows for nothing changed, unreadable, cut off and restart states");
    }

    private static void Page(Action<bool, string> check)
    {
        var views = Views();
        if (views is null) { check(false, "Undo page source is next to the checks"); return; }
        var opens = new[] { views, Path.Combine(views, "..", "Services"), Path.Combine(views, "..", "ViewModels") }.SelectMany(folder => Directory.EnumerateFiles(folder, "*.cs")).SelectMany(File.ReadLines)
            .Where(line => line.Contains("RuntimeEnvironment.OpenInExplorer(", StringComparison.Ordinal)).ToArray();
        check(opens.Length >= 6 && opens.All(line => line.Contains("await ", StringComparison.Ordinal)), "Every caller waits for Explorer to start, so a failed start reaches its message");
        var xaml = File.ReadAllText(Path.Combine(views, "RestoreLogsPage.xaml"));
        var code = File.ReadAllText(Path.Combine(views, "RestoreLogsPage.xaml.cs"));
        check(!Regex.IsMatch(xaml + code, @"ContentDialog|CheckBox|MessageBox|Are you sure|I understand", RegexOptions.IgnoreCase),
            "Undo has no are-you-sure checkbox or dialog");
        var texts = Regex.Matches(xaml, @"\b(?:Text|Content|Header|PlaceholderText|ToolTipService\.ToolTip)=""([^""{][^""]*)""").Select(match => match.Groups[1].Value).ToArray();
        check(new[] { "Undo", "Checking what you can undo", "Past changes" }.All(texts.Contains),
            "Undo page labels use plain words\n    got: " + string.Join(" | ", texts));
        Clean(check, texts, "Undo page labels");
    }

    private static void Clean(Action<bool, string> check, string[] shown, string where)
    {
        var hits = shown.SelectMany(text => Jargon.Where(word => text.Contains(word, StringComparison.Ordinal)).Select(word => "'" + word + "' in: " + text)).Distinct().ToArray();
        check(hits.Length == 0, where + " show no internal ids, enum names, hex or developer wording" + string.Concat(hits.Select(hit => "\n    " + hit)));
    }

    private static string? Views()
    {
        for (var folder = new DirectoryInfo(AppContext.BaseDirectory); folder is not null; folder = folder.Parent)
        {
            var views = Path.Combine(folder.FullName, "docs", "internal", "frontend", "RooIndustries.OptimizationSuite.App", "Views");
            if (File.Exists(Path.Combine(views, "RestoreLogsPage.xaml"))) return views;
        }
        return null;
    }

    private static GameSessionEntry Session(string name, string status, string registry, string job, string field, bool? hostRunning, bool journal = true, string? error = null)
    {
        var game = new RunningProcess(200, "133000000000000200", Folder + name + ".exe");
        return new(Folder + name, new ProtectedSessionStatus(new ProtectedSessionState
        {
            SchemaVersion = 1, PreviewPath = Folder + name + "-preview.json", ReviewHash = "review", Host = new RunningProcess(4242, "133000000000004242", Folder + "Optimizer.Host.exe"),
            Status = status, RegistryStatus = registry, JobStatus = job,
            Preview = new ProtectedSessionPreview
            {
                SchemaVersion = 1, OperationId = name, Owner = GovernorChecks.Owner, Launcher = game, LauncherHash = "", GamePath = game.ExecutablePath, GameHash = "", GameLength = 0,
                GameModifiedAtUtc = DateTime.UtcNow, TopologyHash = "", OriginalAffinity = new AffinityState(0, "0xF"), Controls = new() { ["gpuPriority"] = JsonSerializer.SerializeToElement(3) },
                OriginalLaunchSettings = new LaunchPrioritySnapshot { ImageKeyExisted = false, OptionsKeyExisted = false, Values = new() }, LauncherChanges = null, AcceptLauncherScope = true,
            },
            DesiredAffinity = new AffinityState(0, "0xF"), LauncherJournal = null, Errors = [], UpdatedAtUtc = DateTime.UtcNow,
            Games = [new ProtectedGameState { Identity = game, Fields = [new ProtectedFieldState { Name = "gpuPriority", Route = "native", Status = field, JournalPath = journal ? Folder + name + "-journal.json" : null, Error = error }] }],
        }, hostRunning, null));
    }

    private static TweakControlRead Read(ControlAddress address) => new(address, "identity", "binding", JsonSerializer.SerializeToElement("user"));

    private static TweakProfile Profile(string id, int selections)
        => new(id, "catalog", Enumerable.Range(0, selections).Select(index => new TweakSelection("setting-" + index, "option")).ToArray(), []);

    private static TweakHistory History(string operation, string profile, int changes, TweakControlRead? control)
        => new(operation, "review", profile, DateTime.UtcNow, Enumerable.Range(0, changes).Select(_ => new TweakMutation(null!, null)).ToArray(),
            control is null ? null : [new ControlMutation(control, JsonSerializer.SerializeToElement("admins"))]);

    private static TweakPlan Plan(string operation, string profile) => new()
    {
        SchemaVersion = 1, OperationId = operation, CreatedAtUtc = DateTime.UtcNow, Context = FakeOptimizerService.WindowsContext, CatalogHash = "catalog", BeforeRevision = null, AfterRevision = "after",
        ProfileId = profile, Selections = [], Expected = [], Changes = [], Profiles = [], Held = [],
    };
}
