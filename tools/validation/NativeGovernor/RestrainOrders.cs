using System;
using System.Collections.Generic;
using System.Diagnostics;

public sealed partial class RooIndustriesProcessGovernor
{
    private const string Key = "order-check";

    public static List<string> CheckRestrainOrders(int processId)
    {
        List<string> failures = new List<string>();
        using (Process live = Process.GetProcessById(processId))
        {
            IntPtr originalAffinity = live.ProcessorAffinity;
            long proposedAffinity = Environment.ProcessorCount > 1 ? 1 : originalAffinity.ToInt64();
            foreach (string next in new string[] { "restore", "resume", "second refusal", "timeout", "blocked restore" })
                for (int refuse = 0; refuse < 5; refuse++)
                    foreach (string outside in new string[] { "none", "proposed", "third" })
                    {
                        string failure = Order(live, originalAffinity, proposedAffinity, next, refuse, outside);
                        if (failure != null) failures.Add(next + " after a refusal at save " + refuse + " with " + outside + " outside change: " + failure);
                    }
            live.PriorityClass = ProcessPriorityClass.Normal;
            live.ProcessorAffinity = originalAffinity;
        }
        return failures;
    }

    private static bool Touched(BackupSnapshot snapshot)
    {
        return !snapshot.appliedControls.TrueForAll(change => AsString(change, "state") != "applyIntent" && AsString(change, "state") != "applied");
    }

    private static string Order(Process live, IntPtr originalAffinity, long proposedAffinity, string next, int refuse, string outside)
    {
        live.PriorityClass = ProcessPriorityClass.Normal;
        live.ProcessorAffinity = originalAffinity;
        GovernorRestraint restraint = new GovernorRestraint { priorityClass = "BelowNormal", affinityMask = proposedAffinity };
        Func<BackupSnapshot> fresh = delegate
        {
            live.Refresh();
            ProcessSnapshot process = SnapshotProcess(live);
            return BackupSnapshot.FromProcess(process, live, ApplicableControlChanges(BuildControlChanges(process, restraint)), Key, Key);
        };
        BackupSnapshot snapshot = fresh();
        Dictionary<string, BackupSnapshot> active = new Dictionary<string, BackupSnapshot>();
        List<BackupSnapshot> snapshots = new List<BackupSnapshot>();
        int saves = 0;
        bool governorWrote = false;
        string outsideValue = null;
        Action save = delegate
        {
            live.Refresh();
            if (live.PriorityClass == ProcessPriorityClass.BelowNormal && outsideValue == null) governorWrote = true;
            if (saves++ != refuse) return;
            string state = AsString(snapshot.appliedControls.Find(change => AsString(change, "control") == "priorityClass"), "state");
            if (outside == "proposed" && state == "applyIntent" && live.PriorityClass == ProcessPriorityClass.Normal)
            {
                live.PriorityClass = ProcessPriorityClass.BelowNormal;
                outsideValue = "BelowNormal";
            }
            if (outside == "third" && governorWrote)
            {
                live.PriorityClass = ProcessPriorityClass.Idle;
                outsideValue = "Idle";
            }
            throw new RooIndustriesFileReplace.Deferred("held", null);
        };
        if (Restrained(live, snapshot, Key, active, snapshots, save))
        {
            RestoreSnapshot(snapshot, 1);
            return null;
        }
        if (governorWrote && !active.ContainsKey(Key)) return "the record of a live change was dropped";
        if (active.ContainsKey(Key) && !Touched(snapshot)) return "a restraint that changed nothing was kept";
        string failure = Then(live, fresh, active, snapshots, next, outsideValue != null, ref refuse, ref saves, save);
        if (failure != null) return failure;
        BackupSnapshot kept;
        if (active.TryGetValue(Key, out kept)) RestoreSnapshot(kept, 1);
        live.Refresh();
        string expected = outsideValue ?? "Normal";
        if (!StringEquals(live.PriorityClass.ToString(), expected)) return "priority ended " + live.PriorityClass + ", expected " + expected;
        if (outsideValue == null && live.ProcessorAffinity != originalAffinity) return "affinity was not put back";
        return null;
    }

    private static string Then(Process live, Func<BackupSnapshot> fresh, Dictionary<string, BackupSnapshot> active, List<BackupSnapshot> snapshots, string next, bool outsideChanged, ref int refuse, ref int saves, Action save)
    {
        BackupSnapshot current;
        if (!active.TryGetValue(Key, out current)) current = fresh();
        if (next == "restore") return null;
        if (next == "resume" || next == "second refusal")
        {
            try
            {
                if (next == "second refusal")
                {
                    refuse = saves;
                    if (Restrained(live, current, Key, active, snapshots, save)) return "a second refused save reported success";
                    if (!active.TryGetValue(Key, out current)) current = fresh();
                }
                refuse = -1;
                if (!Restrained(live, current, Key, active, snapshots, save)) return "the resumed restraint did not finish once saves were free";
            }
            catch (InvalidOperationException error)
            {
                if (!outsideChanged) return "the resumed restraint failed: " + error.Message;
            }
            return null;
        }
        if (next == "timeout")
        {
            bool touched = Touched(current);
            Action expired = delegate { throw new System.IO.IOException("Another program kept backup.json open for 2 s"); };
            try
            {
                Restrained(live, current, Key, active, snapshots, expired);
                return "an attempt whose 2 s ran out reported success";
            }
            catch (System.IO.IOException)
            {
            }
            if (!touched && (active.ContainsKey(Key) || snapshots.Contains(current))) return "an attempt whose 2 s ran out left a restraint that changed nothing";
            if (touched && !active.ContainsKey(Key)) return "an attempt whose 2 s ran out dropped the record of a live change";
            return null;
        }
        Dictionary<string, object> restored = RestoreSnapshot(current, 1);
        refuse = -1;
        save();
        live.Refresh();
        string before = live.PriorityClass.ToString();
        RestoreSnapshot(current, 2);
        live.Refresh();
        if (AsBool(restored, "blocked", false) && !StringEquals(live.PriorityClass.ToString(), before)) return "a restore blocked by another program changed the value after a later backup";
        active.Remove(Key);
        return null;
    }
}
