using RooIndustries.Optimizer;

static class DownloadBlockerChecks
{
    public static void Native(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-file-controls-" + Guid.NewGuid().ToString("N")); Directory.CreateDirectory(root);
        var path = Path.Combine(root, "downloads"); var address = new ControlAddress("download-blocker", "fixture:" + path, "blocked");
        var policy = new ControlAddress("file-acl", "fixture:" + path, "permissions"); var store = new WindowsControlStore();
        try
        {
            var before = store.Read(address); var plan = new ControlPlan([before], [new(before, ControlValues.From(true))], []);
            ControlExecution.Apply(plan, store, _ => { });
            check(Directory.Exists(path) && store.Read(address).Value.GetBoolean(), "A missing download folder is created and its owned restriction is verified");
            var denied = false; try { File.WriteAllText(Path.Combine(path, "probe.txt"), "unexpected"); } catch (UnauthorizedAccessException error) when ((error.HResult & 0xffff) == 5) { denied = true; }
            check(denied, "The newly created blocker prevents ordinary new file writes");
            ControlExecution.Rollback(plan, 1, store);
            check(!Directory.Exists(path) && !File.Exists(path + ".blocker.json") && store.Read(address).Same(before), "Restore removes an unchanged empty folder created by this operation");
            Directory.CreateDirectory(path); File.WriteAllText(Path.Combine(path, "existing.txt"), "retained data"); var original = store.Read(policy);
            before = store.Read(address); plan = new([before], [new(before, ControlValues.From(true))], []);
            ControlExecution.Apply(plan, store, _ => { });
            var blocked = store.Read(address); var restricted = store.Read(policy);
            var unblock = new ControlPlan([blocked], [new(blocked, ControlValues.From(false))], []);
            var attempts = 0;
            ControlExecution.Apply(unblock, store, count => attempts = count);
            check(attempts == 1 && !File.Exists(path + ".blocker.json") && store.Read(policy).Same(original), "Unblock removed the restriction and retired its receipt with the attempt outstanding");
            store.Write(original, original.Expand(ControlValues.From(new { denyMask = 0x20 })));
            var changed = store.Read(policy); var outstanding = false;
            try { ControlExecution.Rollback(unblock, attempts, store); }
            catch (InvalidOperationException error) when (error.Message.Contains("Recovery still needs attention")) { outstanding = store.Read(policy).Same(changed) && !File.Exists(path + ".blocker.json"); }
            store.Write(changed, original.Value);
            File.SetAttributes(path, File.GetAttributes(path) | FileAttributes.Hidden);
            var complete = ControlExecution.Rollback(unblock, attempts, store).Length == 0;
            var restored = store.Read(address).Value.GetBoolean() && store.Read(policy).Same(restricted);
            check(outstanding && complete && restored, $"Unblock rollback leaves changed permissions pending ({outstanding}) and verifies the restriction after only attributes changed (complete {complete}, blocked {restored})");
            ControlExecution.Rollback(plan, 1, store);
            check(File.ReadAllText(Path.Combine(path, "existing.txt")) == "retained data" && store.Read(policy).Same(original), "An existing download directory keeps its data and exact original permissions");
            Directory.Delete(path, true);
            before = store.Read(address); plan = new([before], [new(before, ControlValues.From(true))], []);
            ControlExecution.Apply(plan, store, _ => { });
            var record = OperationFiles.Read<DownloadBlockerReceipt>(path + ".blocker.json");
            store.Write(store.Read(policy), record.Original!.Value);
            File.WriteAllText(Path.Combine(path, "new-data.txt"), "preserve new data");
            store.Write(store.Read(policy), record.Applied!.Value);
            store.Write(store.Read(address), ControlValues.From(false));
            check(Directory.Exists(path) && File.ReadAllText(Path.Combine(path, "new-data.txt")) == "preserve new data" && !store.Read(address).Value.GetBoolean(), "Undo retains an app-created folder that acquired unrelated data");
            check(store.Read(policy).Same(record.Original), "Retaining new data still restores the original folder permissions");
            Directory.Delete(path, true);
            before = store.Read(address); plan = new([before], [new(before, ControlValues.From(true))], []);
            ControlExecution.Apply(plan, store, _ => { });
            var released = true; try { ControlExecution.Apply(new([before], [], [], null, [new(new ControlHeld(before, ControlValues.From(false)))]), store, _ => { }); } catch (InvalidDataException) { released = false; }
            check(released, "A commit ignores a control it releases without writing even if Windows changed it meanwhile");
            var retaken = false; try { ControlExecution.Apply(new([before], [], [], null, [new(new ControlHeld(before, ControlValues.From(true)))]), store, _ => { }); } catch (InvalidDataException) { retaken = true; }
            check(retaken, "A commit refuses a released control that went back to the tweaked value");
            var kept = false; try { ControlExecution.Apply(new([before], [], [new(before, ControlValues.From(false))]), store, _ => { }); } catch (InvalidDataException) { kept = true; }
            check(kept, "A commit still refuses when a control it keeps ownership of changed");
            var active = store.Read(address); var undo = new ControlPlan([active], [new(active, ControlValues.From(false))], []);
            ControlExecution.Apply(undo, store, _ => { });
            check(!Directory.Exists(path), "Undo removes the folder it created");
            ControlExecution.Rollback(undo, 1, store);
            var recreated = store.Read(address);
            check(Directory.Exists(path) && recreated.Value.GetBoolean() && !recreated.LostLease, "Recovery after a failed undo recreates the blocked folder and verifies it");
            ControlExecution.Rollback(undo, 1, store);
            check(store.Read(address).Value.GetBoolean(), "Checking recovery again after the folder was recreated succeeds");
            store.Write(recreated, ControlValues.From(false));
            check(!Directory.Exists(path) && !File.Exists(path + ".blocker.json"), "A later undo removes the recreated folder");
            OperationFiles.Write(path + ".blocker.json", new DownloadBlockerReceipt(OperationOwner.Current(), path, "creating", true, null, null, 0));
            var unfinished = store.Read(address);
            var off = new TweakProfile("download-blocker-off", "", [], [], [new ControlClaim("download-blocker", "off", unfinished, ControlValues.From(false))]);
            ControlExecution.Apply(ControlPlanning.Plan(null, [off], off.Id, store.Read, out _), store, _ => { });
            var later = store.Read(address);
            check(unfinished.LostLease && !File.Exists(path + ".blocker.json") && !later.Value.GetBoolean() && !later.LostLease, "Choosing off after an interrupted creation ends it instead of leaving its receipt behind");
            Directory.CreateDirectory(path); var made = store.Read(policy);
            OperationFiles.Write(path + ".blocker.json", new DownloadBlockerReceipt(OperationOwner.Current(), path, "creating", true, null, null, 0));
            var (attempted, onRefusal) = (0, "");
            var on = new TweakProfile("download-blocker-on", "", [], [], [new ControlClaim("download-blocker", "on", store.Read(address), ControlValues.From(true))]);
            var reviewed = ControlPlanning.Plan(null, [on], on.Id, store.Read, out _);
            try
            {
                try { ControlExecution.Apply(reviewed, store, at => attempted = at); }
                catch (InvalidDataException error) { onRefusal = error.Message; ControlExecution.Rollback(reviewed, attempted, store); }
            }
            catch (Exception error) { onRefusal += " | " + error.Message; }
            check(onRefusal == "The folder exists without a confirmed creation receipt. Its contents and permissions were left intact." && File.Exists(path + ".blocker.json") && store.Read(address).LostLease && store.Read(policy).Same(made),
                "A refused on over an interruption that already made the folder keeps it unfinished and leaves the folder and its permissions as they were: " + onRefusal);
            var (cancelled, refusal) = (false, "");
            try
            {
                var pending = store.Read(address);
                var cancel = new TweakProfile("download-blocker-off", "", [], [], [new ControlClaim("download-blocker", "off", pending, ControlValues.From(false))]);
                ControlExecution.Apply(ControlPlanning.Plan(null, [cancel], cancel.Id, store.Read, out _), store, _ => { });
                cancelled = pending.LostLease && !File.Exists(path + ".blocker.json") && !store.Read(address).LostLease;
            }
            catch (InvalidDataException error) { refusal = ": " + error.Message; }
            check(cancelled && Directory.Exists(path) && store.Read(policy).Same(made), "Choosing off after an interruption that already made the folder ends the change and leaves the folder and its permissions as they were" + refusal);
            File.Delete(path + ".blocker.json"); Directory.Delete(path);
        }
        finally
        {
            var current = store.Read(address);
            if (current.Value.GetBoolean() || current.LostLease) store.Write(current, ControlValues.From(false));
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Download blocker validation removes all owned test files");
    }
}
