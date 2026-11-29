using RooIndustries.Optimizer;

static class CleanupBatchStateChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("cleanup-state");
        Directory.CreateDirectory(root);
        try
        {
            var fixtures = 0;
            CleanupBatchJournal State(string status, params (string EntryStatus, string? Journal)[] entries)
            {
                var parts = new List<CleanupBatchPart>();
                var stateEntries = new List<CleanupBatchEntry>();
                for (var index = 0; index < entries.Length; index++)
                {
                    var operationId = "operation-" + index;
                    var recoveryPath = Path.Combine(root, "recovery-" + ++fixtures + ".json");
                    var preview = new ApplicationCleanupPreview
                    {
                        SchemaVersion = 1,
                        Owner = new OperationOwner("fixture", "fixture"),
                        OperationId = operationId,
                        Source = "fixture",
                        AppId = "fixture:" + index,
                        DisplayName = "Fixture " + index,
                        ProviderIdentityHash = "provider",
                        InventoryHash = "inventory",
                        Selection = [],
                        Registry = null,
                        Files = null,
                    };
                    var journal = entries[index].Journal;
                    if (journal == "unreadable") File.WriteAllText(recoveryPath, "{}");
                    else if (journal is not null)
                    {
                        var saved = journal.Split(' ')[^1];
                        var foreign = journal.StartsWith("foreign ", StringComparison.Ordinal);
                        OperationFiles.Write(recoveryPath, new ApplicationCleanupJournal
                        {
                            SchemaVersion = 1, PreviewPath = "preview-" + index, Preview = preview, Status = saved,
                            ReviewHash = foreign ? "another-review" : "hash-" + index,
                            RestoreStarted = saved is "restoring" or "restored", Errors = [], UpdatedAtUtc = DateTime.UtcNow,
                        });
                    }
                    parts.Add(new(preview, new CleanupPart("preview-" + index, "hash-" + index, recoveryPath)));
                    stateEntries.Add(new CleanupBatchEntry { OperationId = operationId, Status = entries[index].EntryStatus });
                }
                return new CleanupBatchJournal
                {
                    SchemaVersion = 1,
                    PreviewPath = "batch-preview",
                    ReviewHash = "batch-hash",
                    Preview = new CleanupBatchPreview
                    {
                        SchemaVersion = 1,
                        BatchId = Guid.NewGuid().ToString("N"),
                        Owner = new OperationOwner("fixture", "fixture"),
                        Parts = parts.ToArray(),
                    },
                    RestoreStarted = status is "restoring" or "restored" or "partiallyRestored",
                    Status = status,
                    Entries = stateEntries,
                    UpdatedAtUtc = DateTime.UtcNow,
                };
            }

            check(!CleanupBatch.HasRestorableEntries(State("prepared", ("pending", null))),
                "A prepared all-pending cleanup with no application journal is not recoverable");
            check(CleanupBatch.HasRestorableEntries(State("partiallyRestored", ("restored", "restored"), ("pending", "applied"))),
                "A pending entry whose own journal shows its app was cleaned is recoverable");
            check(!CleanupBatch.HasRestorableEntries(State("prepared", ("pending", "foreign applied"))),
                "A journal another review left at a pending entry's path is not that entry's record");
            check(CleanupBatch.HasRestorableEntries(State("prepared", ("pending", "unreadable"))),
                "A pending entry whose journal cannot be read is offered for recovery instead of assumed untouched");
            check(CleanupBatch.HasRestorableEntries(State("running", ("applying", null))),
                "An app stopped before its journal is offered so Undo can settle it");
            check(CleanupBatch.HasRestorableEntries(State("applied", ("applied", null))),
                "An applied entry whose journal is missing keeps Restore so Undo can say it needs reconciliation");
            check(CleanupBatch.HasRestorableEntries(State("applied", ("applied", "applied"))),
                "An applied cleanup with its application recovery journal is recoverable");
            check(CleanupBatch.HasRestorableEntries(State("stopped", ("applied", "applied"), ("pending", null))),
                "A stopped batch can restore the attempted application without treating the pending app as changed");
            var failed = State("needsReconciliation", ("needsReconciliation", "needsReconciliation"));
            check(CleanupBatch.HasRestorableEntries(failed),
                "A failed attempted cleanup retains recovery when its journal exists");
            var partial = State("partiallyRestored", ("restored", "restored"), ("applied", "applied"));
            check(CleanupBatch.HasRestorableEntries(partial),
                "A partially restored batch remains recoverable while an applied entry remains");
            check(!CleanupBatch.HasRestorableEntries(State("restored", ("restored", "restored"), ("restored", null))),
                "An already restored batch does not offer another restore");
            check(CleanupBatch.HasRestorableEntries(State("restored", ("restored", "applied"))),
                "A restored entry whose app was cleaned again on its own is offered again");

            if (OperatingSystem.IsWindows())
            {
                VerifyPreparedRestoreRejection(check, root);
                VerifyApplicationRestoreState(check, root);
            }
            else Console.WriteLine("WINDOWS-PENDING Prepared restore mutation guard requires native Windows ownership verification.");
        }
        finally
        {
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(root), "Cleanup batch state checks remove their file fixtures");
    }

    private static void VerifyPreparedRestoreRejection(Action<bool, string> check, string root)
    {
        var owner = OperationOwner.Current();
        var operationId = Guid.NewGuid().ToString("N");
        var appPreviewPath = Path.Combine(root, "native-app-preview.json");
        var appPreview = new ApplicationCleanupPreview
        {
            SchemaVersion = 1,
            Owner = owner,
            OperationId = operationId,
            Source = "fixture",
            AppId = "fixture:prepared",
            DisplayName = "Prepared Fixture",
            ProviderIdentityHash = "provider",
            InventoryHash = "inventory",
            Selection = [],
            Registry = null,
            Files = null,
        };
        OperationFiles.Write(appPreviewPath, appPreview);
        var applicationJournalPath = Path.Combine(root, "native-app-journal.json");
        var batchPreviewPath = Path.Combine(root, "native-batch-preview.json");
        var batchPreview = new CleanupBatchPreview
        {
            SchemaVersion = 1,
            BatchId = Guid.NewGuid().ToString("N"),
            Owner = owner,
            Parts = [new(appPreview, new(appPreviewPath, OperationFiles.HashFile(appPreviewPath), applicationJournalPath))],
        };
        OperationFiles.Write(batchPreviewPath, batchPreview);
        var batchJournalPath = Path.Combine(root, "native-batch-journal.json");
        var journal = new CleanupBatchJournal
        {
            SchemaVersion = 1,
            PreviewPath = batchPreviewPath,
            ReviewHash = OperationFiles.HashFile(batchPreviewPath),
            Preview = batchPreview,
            RestoreStarted = false,
            Status = "prepared",
            Entries = [new() { OperationId = operationId, Status = "pending" }],
            UpdatedAtUtc = DateTime.UtcNow,
        };
        OperationFiles.Write(batchJournalPath, journal);
        var before = File.ReadAllBytes(batchJournalPath);
        var dispatched = false;
        var rejected = false;
        var engine = new CleanupBatch((_, _) => { dispatched = true; throw new InvalidOperationException("Cleanup batch state check dispatched application cleanup."); });
        try
        {
            engine.Restore(batchJournalPath);
        }
        catch (InvalidDataException error)
        {
            rejected = error.Message.Contains("no attempted cleanup", StringComparison.OrdinalIgnoreCase);
        }
        var after = CleanupBatch.ReadJournal(batchJournalPath);
        check(rejected && !dispatched && !after.RestoreStarted && after.Status == "prepared" && before.SequenceEqual(File.ReadAllBytes(batchJournalPath)),
            "A prepared all-pending batch is rejected before restore state or application dispatch changes");

        journal.RestoreStarted = true;
        journal.Status = "restored";
        journal.Entries[0].Status = "restored";
        OperationFiles.Write(batchJournalPath, journal);
        before = File.ReadAllBytes(batchJournalPath);
        dispatched = false;
        var repeated = engine.Restore(batchJournalPath);
        check(!dispatched && repeated.Status == "restored" && before.SequenceEqual(File.ReadAllBytes(batchJournalPath)),
            "An already restored batch remains an unchanged idempotent backend result");

        foreach (var contradiction in new[]
        {
            (Status: "restored", RestoreStarted: false, EntryStatus: "restored"),
            (Status: "applied", RestoreStarted: true, EntryStatus: "applied"),
        })
        {
            journal.Status = contradiction.Status;
            journal.RestoreStarted = contradiction.RestoreStarted;
            journal.Entries[0].Status = contradiction.EntryStatus;
            OperationFiles.Write(batchJournalPath, journal);
            before = File.ReadAllBytes(batchJournalPath);
            rejected = false;
            try { CleanupBatch.ReadJournal(batchJournalPath); }
            catch (InvalidDataException error) { rejected = error.Message.Contains("contradicts", StringComparison.OrdinalIgnoreCase); }
            check(rejected && before.SequenceEqual(File.ReadAllBytes(batchJournalPath)),
                "Contradictory batch restore phase is rejected without changing its journal: " + contradiction.Status);
        }
    }

    private static void VerifyApplicationRestoreState(Action<bool, string> check, string root)
    {
        var owner = OperationOwner.Current();
        var childJournalPath = Path.Combine(root, "single-child-journal.json");
        var previewPath = Path.Combine(root, "single-preview.json");
        var preview = new ApplicationCleanupPreview
        {
            SchemaVersion = 1,
            Owner = owner,
            OperationId = Guid.NewGuid().ToString("N"),
            Source = "fixture",
            AppId = "fixture:single-prepared",
            DisplayName = "Single Prepared Fixture",
            ProviderIdentityHash = new string('A', 64),
            InventoryHash = new string('B', 64),
            Selection = [new LeftoverCandidate
            {
                ItemId = "single-item",
                Kind = "file",
                Target = Path.Combine(root, "single-item"),
                Exists = true,
                Evidence = [],
                SharedOwners = [],
                Protected = false,
                UserData = false,
            }],
            Registry = null,
            Files = new("single-child-preview", "single-child-hash", childJournalPath),
        };
        OperationFiles.Write(previewPath, preview);
        var journalPath = Path.Combine(root, "single-journal.json");
        var journal = new ApplicationCleanupJournal
        {
            SchemaVersion = 1,
            PreviewPath = previewPath,
            ReviewHash = OperationFiles.HashFile(previewPath),
            Preview = preview,
            Status = "prepared",
            RestoreStarted = false,
            Errors = [],
            UpdatedAtUtc = DateTime.UtcNow,
        };
        OperationFiles.Write(journalPath, journal);
        var dispatched = false;
        var engine = new ApplicationCleanup(() =>
        {
            dispatched = true;
            throw new InvalidOperationException("Single-app cleanup state check reached context dispatch.");
        });
        var restored = engine.Restore(journalPath);
        check(restored.Status == "restored" && restored.RestoreStarted && !dispatched,
            "A single-app cleanup stopped before any part started restores as nothing changed, without checking app ownership");

        foreach (var contradiction in new[]
        {
            (Status: "restored", RestoreStarted: false),
            (Status: "applied", RestoreStarted: true),
        })
        {
            journal.Status = contradiction.Status;
            journal.RestoreStarted = contradiction.RestoreStarted;
            journal.FileStatus = contradiction.Status;
            OperationFiles.Write(journalPath, journal);
            var before = File.ReadAllBytes(journalPath);
            var rejected = false;
            try { engine.Restore(journalPath); }
            catch (InvalidDataException error) { rejected = error.Message.Contains("contradicts", StringComparison.OrdinalIgnoreCase); }
            check(rejected && !dispatched && before.SequenceEqual(File.ReadAllBytes(journalPath)),
                "Contradictory single-app restore phase is rejected without changing its journal: " + contradiction.Status);
        }
    }
}
