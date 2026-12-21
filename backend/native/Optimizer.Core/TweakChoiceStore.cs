#nullable enable
using System.Text.Json;
using System.Text.Json.Serialization;

namespace RooIndustries.Optimizer;

public sealed record TweakSavedChoices([property: JsonRequired] string Id, [property: JsonRequired] TweakSelection[] Selections);
public sealed record TweakChoiceFile([property: JsonRequired] int SchemaVersion, [property: JsonRequired] OperationOwner Owner, [property: JsonRequired] string? Revision, [property: JsonRequired] TweakSavedChoices[] Profiles);

public sealed record TweakChoiceKept(byte[]? Bytes, bool Folder, string? Revision);
public sealed class TweakChoiceStore(string path)
{
    public TweakChoiceFile Read()
    {
        var file = OperationFiles.ReadIfPresent<TweakChoiceFile>(path, length =>
        {
            if (length > 8388608) throw new InvalidDataException("Saved Windows choices exceed 8 MiB.");
        });
        if (file is null) return new(1, OperationOwner.Current(), null, []);
        file.Owner.Verify();
        if (file.SchemaVersion != 1 || file.Revision is null || !Guid.TryParseExact(file.Revision, "N", out _) || file.Profiles is null ||
            file.Profiles.Length > 100 || file.Profiles.Select(profile => profile.Id).Distinct(StringComparer.Ordinal).Count() != file.Profiles.Length)
            throw new InvalidDataException("Saved Windows choices are incomplete.");
        foreach (var profile in file.Profiles) Validate(profile.Id, profile.Selections);
        return file;
    }
    public TweakChoiceFile Save(TweakCatalog catalog, string profileId, TweakSelection[] selections, string? expectedRevision) => Save(catalog, profileId, selections, expectedRevision, out _);
    public TweakChoiceFile Save(TweakCatalog catalog, string profileId, TweakSelection[] selections, string? expectedRevision, out TweakChoiceKept kept)
    {
        Validate(profileId, selections);
        foreach (var selection in selections) _ = catalog.Resolve(selection);
        if ((catalog.Incompatible ?? []).FirstOrDefault(rule => rule.Selections.All(selections.Contains)) is { } rule)
            throw new InvalidDataException(string.Join(" and ", rule.Selections.Select(item => catalog.Resolve(item).Definition.Name)) + " cannot be used together. " + rule.Reason);
        var folder = Directory.Exists(Path.GetDirectoryName(Path.GetFullPath(path)));
        using var guard = OperationFiles.Lock(path);
        var file = Read();
        if (file.Revision != expectedRevision) throw new InvalidDataException("Saved choices changed in another window. Refresh before saving.");
        var bytes = file.Revision is null ? null : OperationFiles.ReadAllBytes(path);
        var next = Write(file, file.Profiles.Where(profile => profile.Id != profileId).Concat(selections.Length > 0 ? [new(profileId, selections.OrderBy(selection => selection.SettingId, StringComparer.Ordinal).ToArray())] : []));
        kept = new(bytes, folder, next.Revision);
        return next;
    }
    public bool PutBack(TweakChoiceKept kept, out Exception? folderLeft)
    {
        folderLeft = null;
        var folder = Path.GetDirectoryName(Path.GetFullPath(path))!;
        using (OperationFiles.Lock(path))
        {
            if (Read().Revision != kept.Revision) return false;
            if (kept.Bytes is null) OperationFiles.Retire(path);
            else OperationFiles.WriteBytes(path, kept.Bytes);
        }
        if (!kept.Folder)
            try { if (!Directory.EnumerateFileSystemEntries(folder).Any()) FileLease.DeleteEmptyFolder(folder); }
            catch (System.ComponentModel.Win32Exception error) { if (Directory.Exists(folder)) folderLeft = new IOException(error.Message, error); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { if (Directory.Exists(folder)) folderLeft = error; }
        return true;
    }
    private TweakChoiceFile Write(TweakChoiceFile file, IEnumerable<TweakSavedChoices> profiles)
    {
        var sorted = profiles.OrderBy(profile => profile.Id, StringComparer.Ordinal).ToArray();
        if (sorted.Length == 0)
        {
            OperationFiles.Retire(path);
            return new(1, file.Owner, null, []);
        }
        if (sorted.Length > 100) throw new InvalidDataException("At most 100 Windows choice profiles can be saved.");
        var next = file with { Revision = Guid.NewGuid().ToString("N"), Profiles = sorted };
        if (JsonSerializer.SerializeToUtf8Bytes(next, OperationFiles.Json).Length > 8388608) throw new InvalidDataException("Saved Windows choices exceed 8 MiB.");
        OperationFiles.Write(path, next);
        return next;
    }
    private static void Validate(string profileId, TweakSelection[] selections)
    {
        if (string.IsNullOrWhiteSpace(profileId) || profileId.Length > 100 || profileId != profileId.Trim() || selections is null || selections.Length > 4096 ||
            selections.Any(selection => string.IsNullOrWhiteSpace(selection.SettingId) || string.IsNullOrWhiteSpace(selection.OptionId)) ||
            selections.GroupBy(selection => selection.SettingId).Any(group => group.Count() != 1))
            throw new InvalidDataException("A profile name and unambiguous setting choices are required.");
    }
}
