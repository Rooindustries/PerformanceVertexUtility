#nullable enable
using System.Text.Json;

namespace RooIndustries.Optimizer;

internal sealed class FileCleanupLog(string path) : IDisposable
{
    private const int WithSteps = 3;
    private static readonly JsonSerializerOptions Line = new(OperationFiles.Json) { WriteIndented = false };
    private FileStream? _steps;
    private FileCleanupJournal? _journal;
    private EntryState[] _saved = [];

    private sealed record EntryState(int Index, string Status, FileIdentity? BackupIdentity, string? BackupHash, string? Error,
        string? RestoreStagingPath, FileIdentity? RestoredIdentity, bool DirectoryMetadataRestored);
    private sealed record Step(string Status, EntryState[] Entries, Dictionary<Guid, FileIdentity?>? VerificationCopies);

    internal static string StepsPath(string path) => path + ".steps";

    internal void Save(FileCleanupJournal journal)
    {
        Dispose();
        journal.StepsId = null;
        Prepare(journal);
        OperationFiles.Write(path, journal);
        try { File.Delete(StepsPath(path)); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return; }
    }

    internal void SaveStep(FileCleanupJournal journal)
    {
        if (_steps is null || _journal != journal)
        {
            Start(journal);
            return;
        }
        Prepare(journal);
#if GOVERNOR_TEST_HOOKS
        OperationFiles.Writing?.Invoke(path, JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json));
#endif
        var changed = new List<EntryState>();
        for (var index = 0; index < _saved.Length; index++)
            if (!Same(journal.Entries[index], _saved[index])) changed.Add(State(journal.Entries[index], index));
        try { Append(JsonSerializer.SerializeToUtf8Bytes(new Step(journal.Status, changed.ToArray(), journal.VerificationCopies), Line)); }
        catch
        {
            Dispose();
            throw;
        }
        foreach (var state in changed) _saved[state.Index] = state;
#if GOVERNOR_TEST_HOOKS
        OperationFiles.Written?.Invoke(path);
#endif
    }

    internal static FileCleanupJournal Read(string path)
    {
        var journal = OperationFiles.Read<FileCleanupJournal>(path);
        if (journal.SchemaVersion != WithSteps) return journal;
        string text;
        try
        {
            using var reader = new StreamReader(new FileStream(StepsPath(path), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
            text = reader.ReadToEnd();
        }
        catch (FileNotFoundException error) { throw new InvalidDataException("The cleanup's saved steps are missing.", error); }
        var lines = text[..(text.LastIndexOf('\n') + 1)].Split('\n', StringSplitOptions.RemoveEmptyEntries);
        if (journal.StepsId is null || lines.FirstOrDefault() != journal.StepsId) throw new InvalidDataException("The cleanup's saved steps belong to another save.");
        for (var index = 1; index < lines.Length; index++)
        {
            Step step;
            try { step = JsonSerializer.Deserialize<Step>(lines[index], Line) ?? throw new InvalidDataException("A saved cleanup step is empty."); }
            catch (JsonException) when (index == lines.Length - 1) { break; }
            foreach (var state in step.Entries)
            {
                if (state.Index < 0 || state.Index >= journal.Entries.Count) throw new InvalidDataException("A saved cleanup step names a file outside the review.");
                var entry = journal.Entries[state.Index];
                entry.Status = state.Status;
                entry.BackupIdentity = state.BackupIdentity;
                entry.BackupHash = state.BackupHash;
                entry.Error = state.Error;
                entry.RestoreStagingPath = state.RestoreStagingPath;
                entry.RestoredIdentity = state.RestoredIdentity;
                entry.DirectoryMetadataRestored = state.DirectoryMetadataRestored;
            }
            journal.Status = step.Status;
            journal.VerificationCopies = step.VerificationCopies;
        }
        journal.StepsId = null;
        Prepare(journal);
        return journal;
    }

    public void Dispose()
    {
        _steps?.Dispose();
        _steps = null;
    }

    private void Start(FileCleanupJournal journal)
    {
        if (File.Exists(StepsPath(path))) Save(journal);
        else Prepare(journal);
        var id = Guid.NewGuid().ToString("N");
        var version = journal.SchemaVersion;
        try
        {
            _steps = new FileStream(StepsPath(path), FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1);
            Append(System.Text.Encoding.ASCII.GetBytes(id));
            journal.SchemaVersion = WithSteps;
            journal.StepsId = id;
            OperationFiles.Write(path, journal);
        }
        catch
        {
            Dispose();
            throw;
        }
        finally
        {
            journal.SchemaVersion = version;
            journal.StepsId = null;
        }
        _saved = journal.Entries.Select(State).ToArray();
        _journal = journal;
    }

    private void Append(byte[] line)
    {
        _steps!.Write([.. line, (byte)'\n']);
        _steps.Flush(flushToDisk: true);
    }

    private static EntryState State(FileBackupEntry entry, int index) => new(index, entry.Status, entry.BackupIdentity, entry.BackupHash,
        entry.Error, entry.RestoreStagingPath, entry.RestoredIdentity, entry.DirectoryMetadataRestored);

    private static bool Same(FileBackupEntry entry, EntryState saved) =>
        entry.Status == saved.Status && entry.BackupIdentity == saved.BackupIdentity && entry.BackupHash == saved.BackupHash && entry.Error == saved.Error &&
        entry.RestoreStagingPath == saved.RestoreStagingPath && entry.RestoredIdentity == saved.RestoredIdentity &&
        entry.DirectoryMetadataRestored == saved.DirectoryMetadataRestored;

    private static void Prepare(FileCleanupJournal journal)
    {
        var hasBackupIdentities = false;
        var needsVersionTwo = journal.VerificationCopies is not null;
        var committed = false;
        foreach (var entry in journal.Entries)
        {
            hasBackupIdentities |= entry.BackupIdentity is not null;
            needsVersionTwo |= entry.Status == "retiring" || entry.RestoreStagingPath is not null ||
                FileCleanupEngine.InterruptedAttributes(entry) is { } attributes && attributes != entry.Original.Attributes;
            committed |= entry.Status is "deleted" or "restoreIntent" or "restored";
        }
        if (committed && hasBackupIdentities)
        {
            foreach (var entry in journal.Entries) entry.BackupIdentity = null;
            hasBackupIdentities = false;
        }
        journal.SchemaVersion = needsVersionTwo || hasBackupIdentities ? 2 : 1;
        journal.UpdatedAtUtc = DateTime.UtcNow;
    }
}
