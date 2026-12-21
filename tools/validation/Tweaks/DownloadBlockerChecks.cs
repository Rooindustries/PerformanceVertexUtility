using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;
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
            foreach (var change in new[] { "unchanged", "replacement", "creation time", "hidden", "retained hidden", "retained permissions" })
                LegacyRecovery(path, address, policy, store, change, check);
        }
        finally
        {
            var current = store.Read(address);
            if (current.Value.GetBoolean() || current.LostLease) store.Write(current, ControlValues.From(false));
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Download blocker validation removes all owned test files");
    }

    static void LegacyRecovery(string path, ControlAddress address, ControlAddress policy, WindowsControlStore store, string change, Action<bool, string> check)
    {
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using (var existing = hive.OpenSubKey(RegistryTweakChecks.Root)) if (existing is not null) throw new InvalidDataException("The native fixture already exists; it will not be reused.");
        bool parentExisted;
        using (var parent = hive.OpenSubKey(@"Software\RooIndustriesTweakTests")) parentExisted = parent is not null;
        var recovery = new RegistryAddress("CurrentUser", "Registry64", RegistryTweakChecks.Root + @"\Recovery", "value", "State");
        var registry = new RegistryTweakStore(recovery, store);
        var moved = path + "-original"; var file = Path.Combine(path, "data.txt"); var receipt = path + ".blocker.json";
        try
        {
            var retained = change is "retained hidden" or "retained permissions";
            if (!retained) { Directory.CreateDirectory(path); File.WriteAllText(file, "original"); }
            var before = store.Read(address);
            ControlExecution.Apply(new([before], [new(before, ControlValues.From(true))], []), store, _ => { });
            var record = OperationFiles.Read<DownloadBlockerReceipt>(receipt); var original = record.Original!;
            if (retained)
            {
                store.Write(store.Read(policy), original.Value);
                File.WriteAllText(file, "original");
                store.Write(store.Read(policy), record.Applied!.Value);
            }
            var blocked = store.Read(address); var restricted = store.Read(policy); var attributes = File.GetAttributes(path);
            var hash = OperationFiles.Hash(JsonSerializer.SerializeToUtf8Bytes(new { Policy = restricted, Attributes = (uint)attributes }, OperationFiles.Json));
            var catalog = new TweakCatalog(1, "fixture", [new("downloads", "Downloads", "Fixture", "Disposable download folder", 10240, null, ["*"], "none",
                [new("off", "Off", [], Controls: [new(address, ControlValues.From(false))])], [new("Roo Industries", "native fixture", "isolated Windows execution")])], []);
            var preview = new TweakEngine(catalog, registry).Preview("unblock", [new("downloads", "off")]);
            var plan = JsonSerializer.Deserialize<TweakPlan>(JsonSerializer.Serialize(preview, OperationFiles.Json).Replace(blocked.EvidenceHash!, hash), OperationFiles.Json)!;
            var journal = new ControlJournal(plan, OperationFiles.Hash(JsonSerializer.SerializeToUtf8Bytes(plan, OperationFiles.Json)), 1);
            using (var key = hive.CreateSubKey(recovery.KeyPath)) key.SetValue("Pending", JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json), RegistryValueKind.Binary);
            var saved = registry.Recovery().Pending!.Plan.Controls!.Changes.Single().Before;
            check(!hash.Contains(':') && hash != blocked.EvidenceHash && saved.Same(blocked with { EvidenceHash = hash }), $"Legacy unblock ({change}) stores the bare policy and attribute hash");
            if (retained)
            {
                store.Write(blocked, ControlValues.From(false));
                check(record.CreatedDirectory && OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase == "retained" && store.Read(policy).Same(original),
                    $"Legacy unblock ({change}) keeps the created folder with its original permissions");
            }
            else
            {
                OperationFiles.Write(receipt, record with { Phase = "restoring" });
                store.Write(restricted, original.Value);
            }
            var savedReceipt = File.ReadAllBytes(receipt);
            if (change == "replacement") { Directory.Move(path, moved); Directory.CreateDirectory(path); File.WriteAllText(file, "replacement"); }
            if (change == "creation time") Directory.SetCreationTime(path, Directory.GetCreationTime(path).AddDays(-1));
            var hidden = change is "hidden" or "retained hidden";
            if (hidden) File.SetAttributes(path, attributes | FileAttributes.Hidden);
            if (change == "retained permissions")
            {
                var folder = new DirectoryInfo(path); var permissions = folder.GetAccessControl();
                permissions.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), FileSystemRights.ReadAttributes, AccessControlType.Allow));
                folder.SetAccessControl(permissions);
            }
            var current = store.Read(policy);
            check(change switch
            {
                "replacement" => current.Id != restricted.Id && File.ReadAllText(Path.Combine(moved, "data.txt")) == "original",
                "creation time" => current.Id == restricted.Id && current.Binding != restricted.Binding && ControlValues.Equal(current.Value, original.Value),
                "retained permissions" => current.Id == restricted.Id && current.Binding == restricted.Binding && File.GetAttributes(path) == attributes &&
                    current.Value.GetProperty("dacl").GetString() != original.Value.GetProperty("dacl").GetString(),
                _ => current.Same(original) && File.GetAttributes(path) == (hidden ? attributes | FileAttributes.Hidden : attributes)
            }, $"Legacy unblock ({change}) starts with the expected folder and the restriction removed");
            var refusals = 0;
            for (var attempt = 1; attempt <= 2; attempt++)
            {
                try { if (registry.Recover(registry.Recovery().PendingHash!)) break; }
                catch (InvalidOperationException error) when (error.Message.Contains("Recovery still needs attention"))
                {
                    refusals++;
                    check(registry.Recovery().Pending is not null && store.Read(policy).Same(current) && File.ReadAllBytes(receipt).SequenceEqual(savedReceipt) &&
                        OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase == (retained ? "retained" : "restoring"),
                        $"Legacy unblock ({change}) attempt {attempt} stays pending with permissions untouched: {error.Message}");
                }
            }
            check(File.ReadAllText(file) == (change == "replacement" ? "replacement" : "original"), $"Legacy unblock ({change}) preserves the folder data");
            if (change is "replacement" or "creation time")
                check(refusals == 2, $"Legacy unblock refuses a changed folder ({change})");
            else
            {
                var denied = false;
                try { File.WriteAllText(Path.Combine(path, "probe.txt"), "unexpected"); } catch (UnauthorizedAccessException error) when ((error.HResult & 0xffff) == 5) { denied = true; }
                if (change == "retained permissions")
                    check(refusals == 2 && !denied, $"Legacy unblock ({change}) refuses twice and allows ordinary writes (refusals {refusals}, denied {denied})");
                else check(refusals == 0 && registry.Recovery().Pending is null && OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase == "active" && store.Read(policy).Same(restricted) && denied,
                    $"Legacy unblock ({change}) clears Pending, restores the active restriction and denies ordinary writes");
            }
        }
        finally
        {
            RegistryTweakChecks.Remove(hive, parentExisted, check);
            if (Directory.Exists(moved)) { if (Directory.Exists(path)) Directory.Delete(path, true); Directory.Move(moved, path); }
        }
        store.Write(store.Read(address), ControlValues.From(false));
        Directory.Delete(path, true);
    }
}
