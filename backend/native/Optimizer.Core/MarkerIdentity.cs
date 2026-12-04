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

    private static void Mark(string marker, SecurityIdentifier user, string root, bool created)
    {
        var identity = IdentityOf(root);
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
            else if (key.GetValue(marker + IdentitySuffix) is null && Directory.Exists(marker) && Problem(marker, DataFolder.Kind, deep: false) is null)
                key.SetValue(marker + IdentitySuffix, IdentityOf(marker), RegistryValueKind.String);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    public static bool TrustedRoot(string root, string userSid)
    {
        root = Normalize(root);
        var marker = MarkerName(root);
        using (var key = Registry.LocalMachine.OpenSubKey(MarkerKey, true))
        {
            if (key?.GetValue(marker) is not string owner || owner != userSid) return false;
            SettleMarker(key, marker);
        }
        using var lease = Verify(root, marker);
        return lease is not null;
    }

    private static void CarryIdentity(SafeFileHandle source, string target, string relative)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(MarkerKey, true);
            if (key is null) return;
            var identity = IdentityText(source);
            var suffix = Path.DirectorySeparatorChar + relative.ToUpperInvariant() + IdentitySuffix;
            foreach (var name in key.GetValueNames().Where(name => name.EndsWith(suffix, StringComparison.Ordinal) && key.GetValue(name) as string == identity))
                key.SetValue(name, IdentityOf(target), RegistryValueKind.String);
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
                if (ProtectedAt(directory) is not { } at || Verify(directory, marker) is not { } lease) { hold.Verified = false; continue; }
                hold.Leases.Add(lease);
                if (hold.ProtectedAt is null || at > hold.ProtectedAt) hold.ProtectedAt = at;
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

    private static PolicyRootLease? Verify(string root, string marker)
    {
        if (RecordedIdentity(root) is not { } recorded) return null;
        PolicyRootLease lease;
        try { lease = PolicyRootLease.Acquire(root, DataFolder.Kind, deep: false); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
        if (lease.Identity == recorded) return lease;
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
