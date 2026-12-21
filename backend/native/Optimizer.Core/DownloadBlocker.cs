#nullable enable
using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using RooIndustries.Storage;

namespace RooIndustries.Optimizer;

public sealed record DownloadBlockerReceipt([property: JsonRequired] OperationOwner Owner, [property: JsonRequired] string Path, [property: JsonRequired] string Phase, [property: JsonRequired] bool CreatedDirectory,
    [property: JsonRequired] TweakControlRead? Original, [property: JsonRequired] JsonElement? Applied, [property: JsonRequired] uint Attributes);

public static class DownloadBlocker
{
    private static (string Path, string Receipt, ControlAddress Policy) Target(ControlAddress address)
    {
        if (address.Property != "blocked" || address.Target is not ("razer-downloads" or "logitech-downloads") && !address.Target.StartsWith("fixture:", StringComparison.Ordinal)) throw new InvalidDataException("Unknown download-folder blocker.");
        var policy = new ControlAddress("file-acl", address.Target, "permissions"); var path = FileAccessControl.Target(policy);
        var receipt = address.Target.StartsWith("fixture:", StringComparison.Ordinal) ? Path.Combine(Path.GetDirectoryName(path)!, Path.GetFileName(path) + ".blocker.json")
            : Path.Combine(OperationsFolder.DefaultRoot, "download-blockers", address.Target + ".json");
        return (path, receipt, policy);
    }
    private static DownloadBlockerReceipt? Receipt(string file, string path)
    {
        try
        {
            var receipt = OperationFiles.Read<DownloadBlockerReceipt>(file); receipt.Owner.Verify();
            if (receipt.Path != path || receipt.Phase is not ("creating" or "created" or "active" or "restoring" or "retained")) throw new InvalidDataException("Download-folder ownership is incomplete.");
            if (receipt.Phase == "creating")
            {
                if (!receipt.CreatedDirectory || receipt.Original is not null || receipt.Applied is not null || receipt.Attributes != 0) throw new InvalidDataException("Download-folder creation ownership is incomplete.");
            }
            else
            {
                if (receipt.Original is null || receipt.Applied is null || (receipt.Attributes & 16) == 0) throw new InvalidDataException("Download-folder ownership is incomplete.");
                receipt.Original.Validate();
                try
                {
                    var original = receipt.Original;
                    var binding = original.Binding.Split(':');
                    if (original.Address.Kind != "file-acl" || FileAccessControl.Target(original.Address) != path || original.Value.EnumerateObject().Count() != 4 ||
                        binding.Length != 3 || !ulong.TryParse(binding[0], out _) || binding[1].Length != 32 || !binding[1].All(char.IsAsciiHexDigit) || !long.TryParse(binding[2], out _) ||
                        !string.Equals(original.Identity, "file-acl:" + binding[0] + ":" + binding[1], StringComparison.OrdinalIgnoreCase) ||
                        original.Value.GetProperty("flags").GetInt32() is < 0 or > ushort.MaxValue) throw new InvalidDataException("Download-folder original permissions are incomplete.");
                    _ = new System.Security.Principal.SecurityIdentifier(original.Value.GetProperty("owner").GetString()!);
                    _ = new System.Security.Principal.SecurityIdentifier(original.Value.GetProperty("group").GetString()!);
                    if (!ControlValues.Equal(receipt.Applied.Value, Blocked(original))) throw new InvalidDataException("Download-folder applied permissions differ from their original receipt.");
                }
                catch (Exception error) when (error is ArgumentException or InvalidOperationException or KeyNotFoundException or FormatException or OverflowException)
                { throw new InvalidDataException("Download-folder original permissions are incomplete.", error); }
            }
            return receipt;
        }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
    }
    private static (TweakControlRead? Policy, uint Attributes, bool Pending) Policy(ControlAddress address, string path, bool allowPending = false)
    {
        try
        {
            using var lease = FileLease.OpenPolicy(path);
            var attributes = lease.Attributes;
            var folder = (attributes & (uint)FileAttributes.Directory) != 0;
            return (folder ? FileAccessControl.Snapshot(address, lease) : null, attributes, false);
        }
        catch (Win32Exception error) when (NativeFiles.Pending(error))
        {
            if (allowPending) return (null, 0, true);
            throw FileCleanupEngine.DeletePending(path);
        }
        catch (Win32Exception error) when (NativeFiles.Missing(error)) { return (null, 0, false); }
    }
    private static bool Reserved(DownloadBlockerReceipt? receipt, TweakControlRead current) =>
        receipt is { CreatedDirectory: true, Phase: "creating" or "created" } && FileLease.ReservationPolicy(FileAccessControl.Descriptor(current.Value));
    private static (bool Active, string? RemovedFolderId) Ownership(DownloadBlockerReceipt? receipt, TweakControlRead? current, FileLease parent)
    {
        if (receipt is null || receipt.Phase is "creating" or "retained") return default;
        if (receipt.Original is not { } original || receipt.Applied is not { } applied) throw new InvalidDataException("Download-folder ownership is incomplete.");
        if (current?.Id != original.Id)
        {
            var binding = original.Binding.Split(':');
            if (parent.Gone(new(ulong.Parse(binding[0]), binding[1]))) return (false, original.Id);
            throw new TweakResourceChangedException("The owned download folder is missing or was replaced.");
        }
        var active = ControlValues.Equal(current.Value, applied);
        if (!active && !ControlValues.Equal(current.Value, original.Value) && !Reserved(receipt, current)) throw new TweakResourceChangedException("Download-folder permissions changed outside this profile.");
        return (active, null);
    }
    private static JsonElement Blocked(TweakControlRead policy) => policy.Expand(ControlValues.From(new { denyMask = 0x116 }));
    private const string RemovedPrefix = "removed:";
    internal static bool Removed(TweakControlRead read) => read.Address.Kind == "download-blocker" &&
        read.EvidenceHash?.StartsWith(RemovedPrefix, StringComparison.Ordinal) == true;
    private static string Evidence(TweakControlRead? policy, uint attributes) =>
        OperationFiles.Hash(JsonSerializer.SerializeToUtf8Bytes(new { Policy = policy, Attributes = attributes }, OperationFiles.Json));
    private static bool OriginalFolder(TweakControlRead folder, uint attributes, TweakControlRead rollback, DownloadBlockerReceipt? receipt)
    {
        var evidence = rollback.EvidenceHash;
        if (evidence?.Split(':') is [var id, var reviewed, var hash] && uint.TryParse(reviewed, out var saved))
        {
            if (folder.Id != id) return false;
            attributes = saved;
            evidence = hash;
        }
        else if (receipt?.Original is { } original && folder.Id == original.Id && folder.Binding == original.Binding &&
            (ControlValues.Equal(folder.Value, original.Value) || receipt.Applied is { } applied && ControlValues.Equal(folder.Value, applied))) return true;
        if (Evidence(folder with { Value = Blocked(folder) }, attributes) == evidence) return true;
        throw new TweakResourceChangedException("The original download-folder permissions could not be verified.");
    }
    private static TweakControlRead Snapshot(ControlAddress address, string path, FileLease parent, DownloadBlockerReceipt? receipt,
        (TweakControlRead? Policy, uint Attributes, bool Pending) current)
    {
        var parentId = parent.ReadPolicy().Identity;
        var (active, removed) = current.Pending ? default : Ownership(receipt, current.Policy, parent);
        var evidence = Evidence(current.Policy, current.Attributes);
        if (active && current.Policy is { } folder) evidence = folder.Id + ":" + current.Attributes + ":" + evidence;
        else if (removed is not null) evidence = RemovedPrefix + removed + ":" + evidence;
        return new(address, "download-blocker:" + path.ToUpperInvariant(), parentId.Volume + ":" + parentId.Id, ControlValues.From(active),
            receipt?.Phase == "retained" ? "Restriction removed; the folder was kept because it contains data or changed attributes" : "Restrict new writes to " + Path.GetFileName(path),
            LostLease: removed is not null ? current.Attributes == 0 : !active && receipt?.Phase is "creating" or "created" or "restoring",
            EvidenceHash: evidence);
    }
    public static TweakControlRead Read(ControlAddress address)
    {
        var target = Target(address); using var privileges = PrivilegeScope.FilePolicy();
        using var parent = FileLease.OpenPolicy(Path.GetDirectoryName(target.Path)!);
        var receipt = Receipt(target.Receipt, target.Path);
        var removing = receipt is { Phase: "restoring", CreatedDirectory: true };
        return Snapshot(address, target.Path, parent, receipt, Policy(target.Policy, target.Path, removing));
    }
    public static void Write(TweakControlRead before, JsonElement desired) => TryWrite(before, desired, rollback: null);
    private static bool BlockReservation(FileLease folder, FileLease parent, ControlAddress policy, string file, DownloadBlockerReceipt receipt)
    {
        if (receipt.Phase == "creating")
        {
            var inherited = WindowsPermissions.InheritedDirectory(parent.ReadPolicy().Security);
            var original = FileAccessControl.Snapshot(policy, folder) with { Value = FileAccessControl.Permissions(inherited) };
            receipt = receipt with { Phase = "created", Original = original, Applied = Blocked(original), Attributes = folder.Attributes };
            OperationFiles.Write(file, receipt);
        }
        var applied = receipt.Applied!.Value;
        folder.SetReservationPolicy(FileAccessControl.Descriptor(applied));
        if (!ControlValues.Equal(FileAccessControl.Snapshot(policy, folder).Value, applied)) throw new IOException("Created folder permission readback differs.");
        OperationFiles.Write(file, receipt with { Phase = "active" });
        return true;
    }
    internal static bool TryWrite(TweakControlRead before, JsonElement desired, TweakControlRead? rollback)
    {
        var unwritten = true;
        try
        {
            var target = Target(before.Address);
            using var gate = new Publication(target.Path);
            if (!before.Address.Target.StartsWith("fixture:", StringComparison.Ordinal)) OperationsFolder.Ensure(OperationsFolder.DefaultRoot);
#if GOVERNOR_TEST_HOOKS
            TestStorage.Data(target.Receipt);
#endif
            Directory.CreateDirectory(Path.GetDirectoryName(target.Receipt)!);
            using var guard = OperationFiles.Lock(target.Receipt); using var privileges = PrivilegeScope.FilePolicy();
            using var parent = FileLease.OpenPolicy(Path.GetDirectoryName(target.Path)!);
            var receipt = Receipt(target.Receipt, target.Path); var current = Policy(target.Policy, target.Path);
            var now = Snapshot(before.Address, target.Path, parent, receipt, current);
            var removed = Removed(now);
            if (!now.Unchanged(before)) throw new InvalidDataException("The download folder changed after review.");
            if (rollback is null && desired.GetBoolean() && receipt?.Phase == "creating" && current.Policy is not null)
                throw new InvalidDataException("The folder exists without a confirmed creation receipt. Its contents and permissions were left intact.");
            if (!removed && current.Policy is { } occupant && Reserved(receipt, occupant))
            {
                using var reserved = FileLease.OpenForRestore(target.Path);
                if (!FileAccessControl.Snapshot(target.Policy, reserved).Same(occupant)) throw new TweakResourceChangedException("The download folder changed during creation.");
                if (receipt!.Phase == "created" || reserved.EmptyReservation(allowDirectory: true))
                {
                    unwritten = false;
                    if (desired.GetBoolean()) return BlockReservation(reserved, parent, target.Policy, target.Receipt, receipt);
                    if (receipt.Phase == "creating")
                    {
                        FileCleanupEngine.DeleteAndVerify(reserved);
                        OperationFiles.Retire(target.Receipt);
                        return true;
                    }
                    reserved.SetReservationPolicy(FileAccessControl.Descriptor(receipt.Original!.Value));
                    current = (FileAccessControl.Snapshot(target.Policy, reserved), reserved.Attributes, false);
                    if (!ControlValues.Equal(current.Policy.Value, receipt.Original.Value)) throw new IOException("Created folder permission readback differs.");
                }
            }
            if (rollback is not null && desired.GetBoolean())
            {
                if (removed) return false;
                if (current.Policy is { } folder)
                {
                    if (receipt?.Phase == "creating" || receipt is not { Phase: "created", CreatedDirectory: true } &&
                        !OriginalFolder(folder, current.Attributes, rollback, receipt)) return false;
                }
                else if (current.Attributes != 0) return false;
            }
            unwritten = false;
            if (removed)
            {
                OperationFiles.Retire(target.Receipt);
                receipt = null;
            }
            if (desired.GetBoolean())
            {
                if (current.Policy is null && current.Attributes != 0)
                    throw ControlExecution.Refused(new TweakResourceChangedException("The download-folder target is a file, not a directory."));
                var start = receipt is null or { Phase: "retained" };
                if (start)
                {
                    receipt = new(OperationOwner.Current(), target.Path, current.Policy is null ? "creating" : "created", current.Policy is null, current.Policy,
                        current.Policy is null ? null : Blocked(current.Policy), current.Attributes);
                    OperationFiles.Write(target.Receipt, receipt);
                }
                if (receipt?.Phase == "creating" && (start || rollback is not null))
                {
                    using var created = FileLease.CreateProtected(target.Path, directory: true);
                    return BlockReservation(created, parent, target.Policy, target.Receipt, receipt);
                }
                if (receipt?.Original is null || receipt.Applied is null || current.Policy?.Id != receipt.Original.Id) throw ControlExecution.Refused(new InvalidDataException("The folder's original permissions are unavailable."));
                if (!ControlValues.Equal(current.Policy.Value, receipt.Applied.Value)) FileAccessControl.Write(current.Policy, receipt.Applied.Value);
                OperationFiles.Write(target.Receipt, receipt with { Phase = "active" }); return true;
            }
            if (receipt is null || receipt.Phase == "retained") return true;
            if (receipt.Phase == "creating") { OperationFiles.Retire(target.Receipt); return true; }
            if (receipt.Original is null || current.Policy?.Id != receipt.Original.Id) throw ControlExecution.Refused(new InvalidDataException("The original folder identity is unavailable for restoration."));
            OperationFiles.Write(target.Receipt, receipt with { Phase = "restoring" });
            if (!ControlValues.Equal(current.Policy.Value, receipt.Original.Value)) FileAccessControl.Write(current.Policy, receipt.Original.Value);
            if (receipt.CreatedDirectory)
            {
                using var folder = FileLease.OpenForRestore(target.Path);
                if (!FileAccessControl.Snapshot(target.Policy, folder).Same(current.Policy with { Value = receipt.Original.Value })) throw new InvalidDataException("The folder changed before cleanup.");
                if (folder.ReadPolicy().Attributes != receipt.Attributes || folder.Children().Length != 0 || folder.HasExtraData)
                {
                    OperationFiles.Write(target.Receipt, receipt with { Phase = "retained" }); return true;
                }
                try { FileCleanupEngine.DeleteAndVerify(folder); }
                catch (Win32Exception error) when (error.NativeErrorCode == 145) { OperationFiles.Write(target.Receipt, receipt with { Phase = "retained" }); return true; }
            }
            OperationFiles.Retire(target.Receipt);
            return true;
        }
        catch (Exception error) when (unwritten) { error.Data[ControlExecution.Unwritten] = true; throw; }
    }
}
