#nullable enable
using System.Security.Principal;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

public sealed class MarkedHold : IDisposable
{
    internal readonly List<PolicyRootLease> Leases = [];
    public bool Marked { get; internal set; }
    public bool Verified { get; internal set; } = true;
    public DateTime? ProtectedAt { get; internal set; }

    public void Dispose()
    {
        foreach (var lease in Leases) lease.Dispose();
    }
}

public sealed record RootVerdict(bool Trusted, bool Paused, bool HasRules);

public static partial class PolicyRootSecurity
{
    public const string IdentitySuffix = "|identity";

    internal static string IdentityText(SafeFileHandle handle)
    {
        var identity = FileLease.Identity(handle);
        return identity.Volume.ToString("X16") + "-" + identity.Id;
    }

    private static string IdentityOf(string root)
    {
        using var handle = PolicyRootLease.OpenDirectory(root);
        return IdentityText(handle);
    }

    private static PolicyRootLease? Checked(string root, ProtectedFolder kind)
    {
        PolicyRootLease lease;
        try { lease = PolicyRootLease.Acquire(root, kind, deep: true); }
        catch (UnauthorizedAccessException) { return null; }
        if (RecordedIdentity(root) is not { } recorded || recorded == lease.Identity) return lease;
        lease.Dispose();
        return null;
    }

    private static void Mark(string marker, SecurityIdentifier user, string root, ProtectedFolder kind, bool created)
    {
        using var lease = PolicyRootLease.Acquire(root, kind, deep: false);
        Mark(marker, user, lease, created);
    }

    private static void Mark(string marker, SecurityIdentifier user, PolicyRootLease lease, bool created)
    {
        Pause("marking");
        var identity = lease.Identity;
        using var key = Registry.LocalMachine.CreateSubKey(MarkerKey, true);
        var recorded = key.GetValue(marker + IdentitySuffix) as string;
        if (created || recorded is not null && recorded != identity) key.DeleteValue(marker + ProtectedAtSuffix, false);
        if (key.GetValue(marker + ProtectedAtSuffix) is null) key.SetValue(marker + ProtectedAtSuffix, DateTime.UtcNow.ToFileTimeUtc(), RegistryValueKind.QWord);
        if (recorded != identity) key.SetValue(marker + IdentitySuffix, identity, RegistryValueKind.String);
        if (key.GetValue(marker) is null) key.SetValue(marker, user.Value, RegistryValueKind.String);
    }

    public static void Forget(RegistryKey key, string marker)
    {
        foreach (var suffix in new[] { "", ProtectedAtSuffix, IdentitySuffix }) key.DeleteValue(marker + suffix, false);
    }

    public static void SettleMarkers()
    {
        if (!Elevated()) return;
        using var key = Registry.LocalMachine.OpenSubKey(MarkerKey, true);
        if (key is null) return;
        foreach (var marker in key.GetValueNames().Where(name => !name.Contains('|')).ToArray()) SettleMarker(key, marker);
    }

    private static void SettleMarker(RegistryKey key, string marker)
    {
        if (key.GetValue(marker + "|repair") is not null) return;
        try
        {
            if (!EntryExists(marker) && Directory.Exists(Path.GetDirectoryName(marker))) Forget(key, marker);
            else if (key.GetValue(marker + IdentitySuffix) is null && Directory.Exists(marker))
            {
                using var lease = PolicyRootLease.Acquire(marker, DataFolder.Kind, deep: false);
                key.SetValue(marker + IdentitySuffix, lease.Identity, RegistryValueKind.String);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    public static RootVerdict TrustedRoot(string root, string userSid)
    {
        root = Normalize(root);
        var marker = MarkerName(root);
        using (var key = Registry.LocalMachine.OpenSubKey(MarkerKey, true))
        {
            if (key?.GetValue(marker) is not string owner || owner != userSid) return new(false, false, false);
            SettleMarker(key, marker);
        }
        if (Verify(root) is not { } held) return new(false, false, false);
        using (held.Lease)
        {
            var store = new ProcessPolicyStore(root);
            bool paused;
            try { paused = store.Paused(); }
            catch (Exception) { paused = true; }
            return new(true, paused, Directory.Exists(store.RulesDirectory) && Directory.EnumerateFiles(store.RulesDirectory, "*.json").Any());
        }
    }

    private static void NoteIdentity(SafeFileHandle source, string relative, Dictionary<string, string> carried)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(MarkerKey);
            if (key is null) return;
            var identity = IdentityText(source);
            var suffix = Path.DirectorySeparatorChar + relative.ToUpperInvariant() + IdentitySuffix;
            if (key.GetValueNames().Any(name => name.EndsWith(suffix, StringComparison.Ordinal) && key.GetValue(name) as string == identity)) carried[relative] = identity;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void CarryIdentities(string root, Dictionary<string, string>? carried)
    {
        if (carried is null || carried.Count == 0) return;
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(MarkerKey, true);
            if (key is null) return;
            foreach (var (relative, original) in carried)
            {
                var name = MarkerName(Path.Combine(root, relative)) + IdentitySuffix;
                if (key.GetValue(name) as string == original) key.SetValue(name, IdentityOf(Path.Combine(root, relative)), RegistryValueKind.String);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static string? RecordedIdentity(string root)
    {
        using var key = Registry.LocalMachine.OpenSubKey(MarkerKey);
        return key?.GetValue(MarkerName(root) + IdentitySuffix) as string;
    }

    public static bool IdentityMatches(string root) => RecordedIdentity(root) is { } recorded && Directory.Exists(root) && IdentityOf(root) == recorded;

    internal static bool IdentityDiffers(string root) => RecordedIdentity(root) is { } recorded && Directory.Exists(root) && IdentityOf(root) != recorded;

    public static MarkedHold Hold(string file)
    {
        var hold = new MarkedHold();
        try
        {
            for (var directory = Path.GetDirectoryName(Normalize(file)); directory is not null; directory = Path.GetDirectoryName(directory))
            {
                var marker = MarkerName(directory);
                if (!Marked(marker)) continue;
                hold.Marked = true;
                Pause("hold");
                if (Verify(directory) is not { } held) { hold.Verified = false; continue; }
                hold.Leases.Add(held.Lease);
                if (hold.ProtectedAt is null || held.At > hold.ProtectedAt) hold.ProtectedAt = held.At;
            }
        }
        catch { hold.Dispose(); throw; }
        return hold;
    }

    public static void Held()
    {
#if GOVERNOR_TEST_HOOKS
        if (Environment.GetEnvironmentVariable("ROO_INDUSTRIES_TEST_HOLD_SIGNAL") is not { Length: > 0 } signal) return;
        File.WriteAllText(signal + ".held", "");
        var waited = System.Diagnostics.Stopwatch.StartNew();
        while (!File.Exists(signal + ".release") && waited.Elapsed < TimeSpan.FromSeconds(60)) Thread.Sleep(50);
#endif
    }

    private static (PolicyRootLease Lease, DateTime At)? Verify(string root)
    {
        PolicyRootLease lease;
        try { lease = PolicyRootLease.Acquire(root, DataFolder.Kind, deep: false); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
        if (RecordedIdentity(root) == lease.Identity && ProtectedAt(root) is { } at) return (lease, at);
        lease.Dispose();
        return null;
    }

    private static bool After(MarkedHold hold, string full)
        => hold.Verified && hold.ProtectedAt is { } at && File.Exists(full) && File.GetCreationTimeUtc(full) > at;

    private static bool SavedBefore(MarkedHold hold, string full)
    {
        string[] saved = File.Exists(full) ? [full] : OperationFiles.Temporaries(full).Where(File.Exists).ToArray();
        return hold.Marked && saved.Any(path => !After(hold, path));
    }

    public static bool WrittenAfterProtection(string file)
    {
        using var hold = Hold(file);
        return After(hold, Normalize(file));
    }

    public static bool SavedBeforeProtection(string file)
    {
        using var hold = Hold(file);
        return SavedBefore(hold, Normalize(file));
    }

    public static MarkedHold HoldWrittenAfterProtection(string file, string message)
    {
        var hold = Hold(file);
        if (After(hold, Normalize(file))) return hold;
        hold.Dispose();
        throw new InvalidDataException(message);
    }

    public static void RequireWrittenAfterProtection(string file, string message) => HoldWrittenAfterProtection(file, message).Dispose();

    public static MarkedHold HoldConfirmedEarlierVersion(string file, bool confirmed)
    {
        var hold = Hold(file);
        if (!hold.Verified || hold.Leases.Count == 0)
        {
            hold.Dispose();
            throw new UnauthorizedAccessException(DataFolder.NotProtected);
        }
        if (confirmed || !SavedBefore(hold, Normalize(file))) return hold;
        hold.Dispose();
        throw new EarlierVersionException(EarlierVersion.Refusal);
    }

    public static void RequireConfirmedEarlierVersion(string file, bool confirmed)
    {
        if (!confirmed && SavedBeforeProtection(file)) throw new EarlierVersionException(EarlierVersion.Refusal);
    }
}
