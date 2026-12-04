using Microsoft.Win32;
using RooIndustries.Optimizer;

static class CleanupBatchChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("cleanup-batch");
        var registryRoot = "Software\\RooIndustriesCleanupBatchTests\\" + Guid.NewGuid().ToString("N");
        using var hive = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        var contexts = new Dictionary<string, CleanupContext>();
        var plans = new List<ApplicationCleanupPreview>();
        var parts = new List<CleanupPart>();
        var batchPath = Path.Combine(root, "operations", "batch-review.json");
        var journalPath = Path.Combine(root, "operations", "batch-journal.json");
        ApplicationCleanup App(string source, string appId) => new(() => contexts[appId], [root], [new("CurrentUser", "Registry64", registryRoot, "key", null)]);
        OwnedRegistryKey? owned = null;
        try
        {
            owned = OwnedRegistryKey.Create(hive, registryRoot);
            foreach (var name in new[] { "Roo Industries Batch One", "Roo Industries Batch Two" })
            {
                var source = Path.Combine(root, name);
                Directory.CreateDirectory(source);
                File.WriteAllText(Path.Combine(source, "data.txt"), name + " file");
                using (var key = hive.CreateSubKey(registryRoot + "\\" + name)) key.SetValue("Original", name + " registry");
                var app = new CleanupApplication { AppId = "fixture:" + name, DisplayName = name, Publisher = "Roo Industries", InstallLocation = source, PackageFamilyName = null };
                var authority = new CleanupAuthority
                {
                    AppId = app.AppId, ProviderIdentityHash = OperationFiles.Hash(System.Text.Encoding.UTF8.GetBytes(name)), Owner = OperationOwner.Current(),
                    ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
                };
                var context = new CleanupContext(Path.Combine(root, "queue.json"), authority, app, [], true);
                contexts.Add(app.AppId, context);
            }
            var snapshots = contexts.Values.Select(context => context.Application).ToArray();
            foreach (var app in snapshots)
            {
                var context = contexts[app.AppId] with { Peers = snapshots };
                contexts[app.AppId] = context;
                var engine = App(context.Source, app.AppId);
                var scan = engine.Scan(CancellationToken.None);
                var path = Path.Combine(root, "operations", app.DisplayName, "review.json");
                var plan = engine.Preview(path, scan.Candidates.Select(item => item.ItemId).ToArray(), true, true);
                plans.Add(plan);
                parts.Add(new(path, OperationFiles.HashFile(path), Path.Combine(Path.GetDirectoryName(path)!, "journal.json")));
            }
            var preview = CleanupBatch.Preview(batchPath, parts.ToArray());
            var hash = OperationFiles.HashFile(batchPath);
            var cancelFirst = true;
            var engineBatch = new CleanupBatch((source, appId) =>
            {
                if (cancelFirst) { cancelFirst = false; CleanupBatch.Cancel(journalPath); }
                return App(source, appId);
            });
            var stopped = engineBatch.Apply(batchPath, hash, journalPath);
            check(stopped.Status == "stopped" && stopped.Entries[0].Status == "applied" && stopped.Entries[1].Status == "pending" &&
                !Directory.Exists(Path.Combine(root, "Roo Industries Batch One")) && Directory.Exists(Path.Combine(root, "Roo Industries Batch Two")), "Batch cancellation finishes the current app and preserves the unstarted app's leftovers");
            var firstPart = parts[0];
            var replay = App(contexts[plans[0].AppId].Source, plans[0].AppId).Apply(firstPart.PreviewPath, firstPart.ReviewHash, firstPart.JournalPath);
            check(replay.Status == "applied" && !Directory.Exists(snapshots[0].InstallLocation), "An applied app replays safely when the Host peer inventory still contains its own deleted queue snapshot");
            var pendingRejected = false;
            try { engineBatch.Restore(journalPath, [plans[1].AppId]); }
            catch (InvalidDataException error) { pendingRejected = error.Message.Contains("no attempted cleanup"); }
            check(pendingRejected && !CleanupBatch.ReadJournal(journalPath).RestoreStarted, "Selecting an unattempted app cannot falsely begin recovery");
            var newer = CleanupBatch.Cancel(journalPath);
            var staleResume = engineBatch.Apply(batchPath, hash, journalPath, stopped.CancellationId);
            check(staleResume.Status == "stopped" && staleResume.CancellationId == newer.CancellationId && Directory.Exists(Path.Combine(root, "Roo Industries Batch Two")), "An old resume token cannot clear a newer cancellation request");
            var second = contexts[plans[1].AppId];
            contexts[plans[1].AppId] = second with { Authority = second.Authority with { RemoverRunning = true } };
            var cancelMarker = journalPath + ".cancel";
            var carriedCancel = OperationFiles.TemporaryPath(cancelMarker);
            File.Move(cancelMarker, carriedCancel);
            File.SetLastWriteTimeUtc(carriedCancel, DateTime.UtcNow.AddSeconds(-30));
            var blocked = engineBatch.Apply(batchPath, hash, journalPath, newer.CancellationId);
            check(!OperationFiles.WriteStarted<System.Text.Json.JsonElement>(cancelMarker), "A resume that acknowledges a cancellation left under its temporary name retires it");
            check(blocked.Status == "needsReconciliation" && blocked.Entries[0].Status == "applied" && blocked.Entries[1].Status == "needsReconciliation" && Directory.Exists(second.Application.InstallLocation), "Resuming a batch rechecks each app's independent remover lifetime before dispatch");
            contexts[plans[1].AppId] = second;
            engineBatch = new CleanupBatch(App);
            var applied = engineBatch.Apply(batchPath, hash, journalPath);
            if (applied.Status != "applied") Console.WriteLine(string.Join("\n", applied.Entries.Select(entry => entry.Error)));
            check(applied.Status == "applied" && contexts.Values.All(context => !Directory.Exists(context.Application.InstallLocation)), "A recreated batch coordinator resumes reviewed cleanup without losing completed app state");
            foreach (var context in contexts.Values)
            {
                using var key = hive.OpenSubKey(registryRoot + "\\" + context.Application.DisplayName);
                check(key is null, "Completed batch cleanup removed the selected app's registry data: " + context.Application.DisplayName);
            }
            var originalJournalHash = OperationFiles.HashFile(journalPath);
            foreach (var invalid in new[] { Array.Empty<string>(), new[] { "fixture:unknown" }, new[] { plans[0].AppId, plans[0].AppId } })
            {
                var rejected = false;
                try { engineBatch.Restore(journalPath, invalid); } catch (InvalidDataException) { rejected = true; }
                check(rejected && OperationFiles.HashFile(journalPath) == originalJournalHash, "Invalid recovery selections leave the saved batch unchanged");
            }
            var selectedId = plans[0].AppId;
            var selectedContext = contexts[selectedId];
            contexts[selectedId] = selectedContext with { Authority = selectedContext.Authority with { RegistrationPresent = true } };
            var failedRestore = engineBatch.Restore(journalPath, [selectedId]);
            check(failedRestore.Status == "needsReconciliation" && contexts.Values.All(context => !Directory.Exists(context.Application.InstallLocation)),
                "A selected app's blocking registration state cannot restore it or dispatch another app");
            contexts[selectedId] = selectedContext;
            engineBatch = new CleanupBatch(App);
            var partial = engineBatch.Restore(journalPath, [selectedId]);
            using (var firstKey = hive.OpenSubKey(registryRoot + "\\Roo Industries Batch One"))
            using (var secondKey = hive.OpenSubKey(registryRoot + "\\Roo Industries Batch Two"))
                check(partial.Status == "partiallyRestored" && partial.RestoreStarted &&
                    File.ReadAllText(Path.Combine(root, "Roo Industries Batch One", "data.txt")) == "Roo Industries Batch One file" &&
                    firstKey?.GetValue("Original") as string == "Roo Industries Batch One registry" && secondKey is null && !Directory.Exists(Path.Combine(root, "Roo Industries Batch Two")),
                    "Selective recovery restores only the chosen application's files and registry data after restart");
            var partialBytes = File.ReadAllBytes(journalPath);
            try
            {
                partial.RestoreStarted = false;
                OperationFiles.Write(journalPath, partial);
                var rejected = false;
                try { engineBatch.Apply(batchPath, hash, journalPath); }
                catch (InvalidDataException error) { rejected = error.Message.Contains("contradicts its restore state"); }
                check(rejected, "A favorable partial status cannot override missing restoration evidence");
                partial.RestoreStarted = true;
                foreach (var entry in partial.Entries.Where(entry => entry.Status == "restored")) entry.Status = "applied";
                OperationFiles.Write(journalPath, partial);
                var unproven = false;
                try { engineBatch.Apply(batchPath, hash, journalPath); }
                catch (InvalidDataException error) { unproven = error.Message.Contains("missing its restoration evidence"); }
                check(unproven, "A started partial restore without a restored application is rejected");
            }
            finally { File.WriteAllBytes(journalPath, partialBytes); }
            check(engineBatch.Apply(batchPath, hash, journalPath).Status == "partiallyRestored" && Directory.Exists(Path.Combine(root, "Roo Industries Batch One")),
                "Partial recovery permanently ends deletion for the entire batch");
            File.WriteAllText(Path.Combine(root, "Roo Industries Batch One", "data.txt"), "edited after recovery");
            check(engineBatch.Restore(journalPath, [selectedId]).Status == "partiallyRestored" &&
                File.ReadAllText(Path.Combine(root, "Roo Industries Batch One", "data.txt")) == "edited after recovery" && !Directory.Exists(Path.Combine(root, "Roo Industries Batch Two")),
                "Repeated selective recovery preserves later edits and leaves unselected apps untouched");
            File.WriteAllText(Path.Combine(root, "Roo Industries Batch One", "data.txt"), "Roo Industries Batch One file");
            var restored = new CleanupBatch(App).Restore(journalPath);
            check(restored.Status == "restored", "Batch recovery restores both application operations");
            foreach (var context in contexts.Values)
            {
                using var key = hive.OpenSubKey(registryRoot + "\\" + context.Application.DisplayName);
                check(key?.GetValue("Original") as string == context.Application.DisplayName + " registry" &&
                    File.ReadAllText(Path.Combine(context.Application.InstallLocation!, "data.txt")) == context.Application.DisplayName + " file", "Independent original file and registry values survive batch recovery: " + context.Application.DisplayName);
            }
            check(engineBatch.Apply(batchPath, hash, journalPath).Status == "restored", "Restoration permanently ends the batch's deletion phase");
        }
        finally
        {
            foreach (var plan in plans)
                if (plan.Registry is { } part) hive.DeleteSubKeyTree(OperationFiles.Read<RegistryCleanupPreview>(part.PreviewPath).Receipt.KeyPath, false);
            owned?.Dispose();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Batch validation removes its cancellation markers, receipts and data fixtures");
    }
}
