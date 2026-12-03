using System;
using System.Collections.Generic;
using System.Diagnostics;

public sealed partial class RooIndustriesProcessGovernor
{
    private static bool Restrained(Process live, BackupSnapshot snapshot, string itemKey, Dictionary<string, BackupSnapshot> active, List<BackupSnapshot> snapshots, Action save)
    {
        if (!active.ContainsKey(itemKey))
        {
            snapshots.Add(snapshot);
            active[itemKey] = snapshot;
        }
        try
        {
            save();
            ApplyChanges(live, snapshot.appliedControls, save);
            return true;
        }
        catch (Exception error)
        {
            if (snapshot.appliedControls.TrueForAll(change => !StringEquals(AsString(change, "state"), "applyIntent") && !StringEquals(AsString(change, "state"), "applied")))
            {
                snapshots.Remove(snapshot);
                active.Remove(itemKey);
            }
            if (error is RooIndustriesFileReplace.Deferred) return false;
            throw;
        }
    }

    private static void Mark(Dictionary<string, object> change, string state, Action checkpoint)
    {
        object saved;
        change.TryGetValue("state", out saved);
        change["state"] = state;
        try
        {
            checkpoint();
        }
        catch
        {
            change["state"] = saved;
            throw;
        }
    }
}
