#if NET
#nullable disable
#endif
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;

namespace RooIndustries.Optimizer
{
    internal static class ClaimSnapshot
    {
        private static readonly string[] Controls = { "priorityClass", "affinityMask", "ioPriority", "memoryPriority", "gpuPriority" };
        private static readonly string[] Priorities = { "Idle", "BelowNormal", "Normal", "AboveNormal", "High", "Realtime" };
        private static readonly string[] Io = { "Idle", "VeryLow", "Low", "Normal", "High" };

        private static object Get(Dictionary<string, object> record, string key)
        {
            object value;
            return record.TryGetValue(key, out value) ? value : null;
        }

        internal static DateTime? Time(string text)
        {
            DateTime time;
            if (DateTime.TryParseExact(text, "yyyy-MM-ddTHH:mm:ss.FFFFFFFK", CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out time) && time.Year >= 1601) return time;
            return null;
        }

        internal static bool Value(string control, object value)
        {
            string text = value as string;
            bool integer = value is int || value is long;
            long number = integer ? Convert.ToInt64(value) : -1;
            switch (control)
            {
                case "priorityClass":
                case "gpuPriority":
                    return Array.Exists(Priorities, name => String.Equals(name, text, StringComparison.OrdinalIgnoreCase)) ||
                        control == "gpuPriority" && number >= 0 && number <= 5;
                case "ioPriority":
                    return Array.Exists(Io, name => String.Equals(name, text, StringComparison.OrdinalIgnoreCase)) || number >= 0 && number <= 3;
                case "memoryPriority":
                    return number >= 1 && number <= 5 || text != null && text.Length == 1 && text[0] >= '1' && text[0] <= '5';
                case "affinityMask":
                    if (integer) return number != 0;
                    if (text == null) return false;
                    return (text.StartsWith("0x", StringComparison.OrdinalIgnoreCase)
                        ? Int64.TryParse(text.Substring(2), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out number)
                        : Int64.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out number)) && number != 0;
                default: return false;
            }
        }

        internal static void Validate(Dictionary<string, object> snapshot, string sessionId)
        {
            if (snapshot == null) throw new InvalidDataException("Invalid process snapshot.");
            object pid = Get(snapshot, "processId");
            object path = Get(snapshot, "executablePath");
            object name = Get(snapshot, "processName");
            string session = Get(snapshot, "sessionId") as string;
            if (!(pid is int || pid is long) || Convert.ToInt64(pid) <= 0 || Convert.ToInt64(pid) > Int32.MaxValue ||
                path != null && !(path is string) || name != null && !(name is string) ||
                String.IsNullOrWhiteSpace(path as string) && String.IsNullOrWhiteSpace(name as string) ||
                snapshot.ContainsKey("sessionId") && (String.IsNullOrWhiteSpace(session) || session.Contains("|") || session != sessionId) ||
                !Time(Get(snapshot, "capturedAtUtc") as string).HasValue)
                throw new InvalidDataException("Invalid snapshot identity or capture time.");
            if (!Time(Get(snapshot, "processStartTimeUtc") as string).HasValue)
                throw new InvalidDataException("The saved change has no start time or it is invalid.");

            bool hasOriginal = false;
            bool zeroAffinity = false;
            foreach (string control in Controls)
            {
                string suffix = Char.ToUpperInvariant(control[0]) + control.Substring(1);
                foreach (string prefix in new[] { "original", "applied", "proposed" })
                {
                    object value = Get(snapshot, prefix + suffix);
                    if (value == null) continue;
                    if (snapshot.ContainsKey("controlChanges") || snapshot.ContainsKey("appliedControls"))
                    {
                        if (control == "affinityMask" && (Object.Equals(value, 0) || Object.Equals(value, 0L)))
                        {
                            zeroAffinity = true;
                            continue;
                        }
                        if ((control == "ioPriority" || control == "gpuPriority") && value is string &&
                            System.Text.RegularExpressions.Regex.IsMatch((string)value, @"^Unknown\(-?[0-9]+\)$")) continue;
                    }
                    if (!Value(control, value)) throw new InvalidDataException("Invalid " + prefix + " " + control + ".");
                    if (prefix == "original") hasOriginal = true;
                }
            }
            foreach (string key in new[] { "controlChanges", "appliedControls", "releasedControls" })
            {
                if (!snapshot.ContainsKey(key)) continue;
                object[] items = snapshot[key] as object[];
                if (items == null) throw new InvalidDataException("Invalid " + key + " list.");
                var seen = new HashSet<string>();
                foreach (object item in items)
                {
                    var change = item as Dictionary<string, object>;
                    string control = key == "releasedControls" ? item as string : change == null ? null : Get(change, "control") as string;
                    if (Array.IndexOf(Controls, control) < 0 || !seen.Add(control)) throw new InvalidDataException("Invalid or repeated control in " + key + ".");
                    string suffix = Char.ToUpperInvariant(control[0]) + control.Substring(1);
                    if (!Value(control, Get(snapshot, "original" + suffix))) throw new InvalidDataException("Invalid original " + control + ".");
                    if (key == "releasedControls") continue;
                    if (zeroAffinity && control == "affinityMask") throw new InvalidDataException("Invalid recorded affinity mask.");
                    if (change.ContainsKey("blocked") && !(change["blocked"] is bool) ||
                        change.ContainsKey("state") && Array.IndexOf(new[] { "pending", "unchanged", "applyIntent", "applied", "restored" }, change["state"] as string) < 0 ||
                        change.ContainsKey("outcome") && Array.IndexOf(new[] { "pending", "applyIntent", "applied", "failed" }, change["outcome"] as string) < 0)
                        throw new InvalidDataException("Invalid state for " + control + ".");
                    object proposed = change.ContainsKey("proposedValue") ? change["proposedValue"] : Get(snapshot, "applied" + suffix) ?? Get(snapshot, "proposed" + suffix);
                    if (!Value(control, proposed) || Get(change, "currentValue") != null && !Value(control, change["currentValue"]) ||
                        Get(change, "writtenValue") != null && !Value(control, change["writtenValue"]))
                        throw new InvalidDataException("Invalid saved value for " + control + ".");
                }
            }
            if (!hasOriginal && !snapshot.ContainsKey("controlChanges") && !snapshot.ContainsKey("appliedControls"))
                throw new InvalidDataException("The snapshot lists no saved settings.");
        }
    }
}
