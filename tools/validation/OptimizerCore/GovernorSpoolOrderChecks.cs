#if GOVERNOR_TEST_HOOKS
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using RooIndustries.Optimizer;

static class GovernorSpoolOrderChecks
{
    [DllImport("kernel32.dll", EntryPoint = "CreateHardLinkW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateHardLink(string link, string existing, IntPtr security);

    const string Kind = "Skipped damaged saved rules while checking which process settings the governor manages: ";
    static readonly GovernorRecord Native = new GovernorAdoption(7, false);

    public static void Run(Action<bool, string> check)
    {
        var parent = Path.Combine(Path.GetTempPath(), "roo-industries-spool-order-" + Guid.NewGuid().ToString("N"));
        try
        {
            var length = Encoding.UTF8.GetByteCount(Spooled(1) + Environment.NewLine);
            var stops = new[] { "taken:0", "stored:0" }.Concat(Enumerable.Range(0, length + 1).Select(n => "torn:" + n));
            var index = 0;
            foreach (var stop in stops)
            {
                var root = Fresh(parent, ++index);
                Plant(root, "aaaaaaaa.r", Spooled(1));
                File.WriteAllText(Path.Combine(root, "spool-stop.request"), stop);
                var stopped = false;
                try { GovernorLog.Write(root, Native); }
                catch (GovernorLog.SpoolStopped) { stopped = true; }
                GovernorLog.Write(root, Native);
                check(stopped && Copies(root, Spooled(1)) == 1 && Copies(root, NativeText) == 2 && Waiting(root) == 0,
                    "A spooled record stopped at " + stop + " is stored exactly once by the next write, and both native records are kept");
            }

            var held = Fresh(parent, ++index);
            var taking = Plant(held, "aaaaaaaa.0.taking", Spooled(2));
            Plant(held, "bbbbbbbb.r", Spooled(2));
            using (new FileStream(taking, FileMode.Open, FileAccess.Read, FileShare.Read)) GovernorLog.Write(held, Native);
            var whileHeld = Copies(held, Spooled(2));
            GovernorLog.Write(held, Native);
            check(whileHeld == 1 && Copies(held, Spooled(2)) == 2 && Waiting(held) == 0, "A held taking file and a second record with the same text are both stored, once each");

            var rejected = Fresh(parent, ++index);
            var invalid = Plant(rejected, "cccccccc.r", "not a governor record");
            Plant(rejected, "dddddddd.r", Spooled(3));
            GovernorLog.Write(rejected, Native);
            using (var report = new GovernorLog.Spool(Logs(rejected)))
                check(File.Exists(invalid) && File.ReadAllText(invalid) == "not a governor record" && Copies(rejected, Spooled(3)) == 1 && report.Unread == 1 && !report.Refused,
                    "An entry that is not a record is left in place and the report notes it, and the record beside it is stored");

            var reporting = Fresh(parent, ++index);
            var waiting = Plant(reporting, "eeeeeeee.r", Spooled(4));
            using (var report = new GovernorLog.Spool(Logs(reporting)))
            {
                GovernorLog.Write(reporting, Native);
                check(File.Exists(waiting) && Copies(reporting, Spooled(4)) == 0 && report.Records(null, 0) == Spooled(4) + "\n", "A write skips a record the report holds, and the report includes it");
            }
            GovernorLog.Write(reporting, Native);
            check(Copies(reporting, Spooled(4)) == 1 && Waiting(reporting) == 0, "The next write stores the record the report held");

            var stored = Fresh(parent, ++index);
            File.WriteAllText(Path.Combine(Logs(stored), "governor.log"), Spooled(5) + Environment.NewLine);
            Plant(stored, "ffffffff.0.taking", Spooled(5));
            using (var report = new GovernorLog.Spool(Logs(stored)))
                check(report.Records(File.ReadAllBytes(Path.Combine(Logs(stored), "governor.log")), 0) == "" && report.Unread == 0, "The report counts a stored taking file once, from the active log");

            var locked = Fresh(parent, ++index);
            var blocked = Plant(locked, "aaaaaaaa.r", Spooled(6));
            Plant(locked, "bbbbbbbb.r", Spooled(7));
            using (var holder = new FileStream(blocked, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                holder.Lock(0, holder.Length);
                using var report = new GovernorLog.Spool(Logs(locked));
                check(report.Unread == 1 && !report.Refused && report.Records(null, 0) == Spooled(7) + "\n", "A spool file the report cannot read is noted and the other records still attach");
                holder.Unlock(0, holder.Length);
            }

            var rotating = Fresh(parent, ++index);
            var log = Path.Combine(Logs(rotating), "governor.log");
            var seeded = GovernorLog.Limit - Encoding.UTF8.GetByteCount(GovernorLog.Line(Native, DateTime.UtcNow) + Environment.NewLine) - 1;
            File.WriteAllText(log, new string('x', (int)seeded - 2) + Environment.NewLine);
            Plant(rotating, "aaaaaaaa.r", Spooled(8));
            Plant(rotating, "bbbbbbbb.r", Spooled(9));
            GovernorLog.Write(rotating, Native);
            var archive = File.Exists(log + ".1") ? File.ReadAllLines(log + ".1") : [];
            var current = File.ReadAllLines(log);
            check(archive.Length >= 2 && archive[^1] == Spooled(8) && archive[^2][29..] == NativeText && current is [var only] && only == Spooled(9) && Waiting(rotating) == 0,
                "The size limit is checked before each spooled append, so the log rotates between two spooled records");

            var budget = Fresh(parent, ++index);
            foreach (var letter in "abcdef") Plant(budget, new string(letter, 8) + ".r", Spooled(10 + letter - 'a'));
            GovernorLog.Write(budget, Native);
            check(Waiting(budget) == 2 && Enumerable.Range(10, 6).Sum(rules => Copies(budget, Spooled(rules))) == 4, "One write stores at most four spooled records and leaves the rest waiting");

            var renamed = Fresh(parent, ++index);
            var listed = Plant(renamed, "aaaaaaaa.r", Spooled(16));
            GovernorLog.ListedForTest = entry =>
            {
                GovernorLog.ListedForTest = null;
                File.Move(entry, Path.Combine(Logs(renamed), "aaaaaaaa.5.taking"));
            };
            try
            {
                using var report = new GovernorLog.Spool(Logs(renamed));
                check(!File.Exists(listed) && report.Unread == 0 && !report.Refused && report.Records(null, 0) == Spooled(16) + "\n",
                    "An entry renamed between the report's list and open is read once under its new name");
            }
            finally { GovernorLog.ListedForTest = null; }

            var archived = Fresh(parent, ++index);
            var full = Path.Combine(Logs(archived), "governor.log");
            File.WriteAllText(full, new string('x', (int)GovernorLog.Limit) + Environment.NewLine);
            File.WriteAllText(full + ".1", Spooled(17) + Environment.NewLine);
            using (new FileStream(full + ".1", FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) GovernorLog.Write(archived, Native);
            var kept = File.Exists(full + ".1") && File.ReadAllText(full + ".1") == Spooled(17) + Environment.NewLine && File.ReadAllLines(full)[^1][29..] == NativeText;
            GovernorLog.Write(archived, Native);
            check(kept && File.ReadAllLines(full + ".1")[^1][29..] == NativeText && Copies(archived, NativeText) == 2 && Copies(archived, Spooled(17)) == 0,
                "A rotation while the report reads the previous governor log changes nothing, the record goes to the active log, and the next write rotates");

            var reading = Fresh(parent, ++index);
            var busy = Path.Combine(Logs(reading), "governor.log");
            File.WriteAllText(busy, new string('x', (int)GovernorLog.Limit) + Environment.NewLine);
            Plant(reading, "aaaaaaaa.r", Spooled(22));
            using (new FileStream(busy, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) GovernorLog.Write(reading, Native);
            check(!File.Exists(busy + ".1") && Copies(reading, NativeText) == 1 && Copies(reading, Spooled(22)) == 1 && Waiting(reading) == 0,
                "A reader that keeps the full log from rotating holds back neither the write's own record nor a spooled one");

            var passing = Fresh(parent, ++index);
            var near = Path.Combine(Logs(passing), "governor.log");
            File.WriteAllText(near, new string('x', (int)seeded - 2) + Environment.NewLine);
            var reserved = Plant(passing, "aaaaaaaa.r", Spooled(23), 1);
            Plant(passing, "bbbbbbbb.r", Spooled(24), 2);
            Plant(passing, "cccccccc.r", Spooled(25), 3);
            using (new FileStream(reserved, FileMode.Open, FileAccess.Read, FileShare.Read)) GovernorLog.Write(passing, Native);
            check(File.Exists(near + ".1") && File.ReadAllLines(near + ".1")[^1] == Spooled(24) && File.ReadAllLines(near) is [var after] && after == Spooled(25) && File.Exists(reserved),
                "A spool file the report holds does not keep the log from rotating before the next spooled record");

            var failing = Fresh(parent, ++index);
            Plant(failing, "aaaaaaaa.r", Spooled(26));
            File.WriteAllText(Path.Combine(failing, "spool-stop.request"), "flush:0");
            GovernorLog.Write(failing, Native);
            var unflushed = Waiting(failing) == 1 && Copies(failing, Spooled(26)) == 1;
            GovernorLog.Write(failing, Native);
            check(unflushed && Waiting(failing) == 0 && Copies(failing, Spooled(26)) == 1,
                "A spooled record whose flush fails stays in the spool, and the next write flushes it and removes it, leaving one copy");

            var counted = Fresh(parent, ++index);
            foreach (var letter in "abcdef") Plant(counted, new string(letter, 8) + ".r", Spooled(27), letter - 'a' + 1);
            File.WriteAllText(Path.Combine(counted, "spool-stop.request"), "removing:0");
            GovernorLog.Write(counted, Native);
            check(Copies(counted, Spooled(27)) == 4 && Waiting(counted) == 3, "A spooled record whose removal fails still counts toward the four a write stores");

            var limited = Fresh(parent, ++index);
            for (var bad = 0; bad < 14; bad++) Plant(limited, bad.ToString("x8", System.Globalization.CultureInfo.InvariantCulture) + ".r", "not a governor record", 1);
            foreach (var letter in "abcd") Plant(limited, new string(letter, 8) + ".r", Spooled(28), letter - 'a' + 2);
            GovernorLog.Write(limited, Native);
            check(Copies(limited, Spooled(28)) == 2 && Waiting(limited) == 16, "One write opens at most sixteen spool entries, so a backlog past that waits for the next write");

            var ordered = Fresh(parent, ++index);
            Plant(ordered, "bbbbbbbb.r", Spooled(29), 1);
            Plant(ordered, "aaaaaaaa.r", Spooled(30), 2);
            GovernorLog.Write(ordered, Native);
            check(File.ReadAllLines(Path.Combine(Logs(ordered), "governor.log")) is [_, var first, var second] && first == Spooled(29) && second == Spooled(30),
                "Spooled records are stored in the order they were published, whatever their names");

            var reused = Fresh(parent, ++index);
            Plant(reused, "aaaaaaaa.9.taking", Spooled(31));
            Plant(reused, "aaaaaaaa.r", Spooled(32));
            using (var report = new GovernorLog.Spool(Logs(reused)))
                check(report.Unread == 0 && report.Records(null, 0) is var both && both.Contains(Spooled(31) + "\n") && both.Contains(Spooled(32) + "\n"),
                    "A spool name drawn again while its taking file waits is read as a second record, and the report includes both");

            var tail = Fresh(parent, ++index);
            var active = Path.Combine(Logs(tail), "governor.log");
            var torn = GovernorLog.Line(Native, DateTime.UtcNow) + Environment.NewLine;
            File.WriteAllText(active, torn + Spooled(33));
            Plant(tail, "gggggggg." + Encoding.UTF8.GetByteCount(torn).ToString(System.Globalization.CultureInfo.InvariantCulture) + ".taking", Spooled(33));
            using (var report = new GovernorLog.Spool(Logs(tail)))
            {
                var view = File.ReadAllBytes(active);
                GovernorLog.Write(tail, Native);
                var completed = File.ReadAllLines(active).Contains(Spooled(33));
                check(completed && GovernorLog.Records(Encoding.UTF8.GetString(view)).LeftOut == 1 && report.Records(view, 0) == Spooled(33) + "\n",
                    "A report that read a record's torn tail attaches it from the spool, even when a write completes the line before the report decides");
            }

            var linked = Fresh(parent, ++index);
            var shared = Plant(linked, "aaaaaaaa.r", Spooled(18));
            if (!CreateHardLink(Path.Combine(linked, "link"), shared, IntPtr.Zero)) throw new InvalidOperationException("The spool hard link could not be created.");
            Plant(linked, "bbbbbbbb.r", Spooled(19));
            Rejected(linked, shared, Spooled(18), Spooled(19), "A spool entry with a second hard link is left in place, never stored, and the report notes it", check);

            var open = Fresh(parent, ++index);
            var loose = Plant(open, "aaaaaaaa.r", Spooled(20));
            var security = new FileInfo(loose).GetAccessControl();
            security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), FileSystemRights.Write, AccessControlType.Allow));
            new FileInfo(loose).SetAccessControl(security);
            Plant(open, "bbbbbbbb.r", Spooled(21));
            Rejected(open, loose, Spooled(20), Spooled(21), "A spool entry that a non-administrator can write is left in place, never stored, and the report notes it", check);
        }
        finally
        {
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
        }
    }

    static void Rejected(string root, string entry, string text, string beside, string message, Action<bool, string> check)
    {
        GovernorLog.Write(root, Native);
        using var report = new GovernorLog.Spool(Logs(root));
        check(Copies(root, text) == 0 && File.Exists(entry) && File.ReadAllText(entry) == text && Copies(root, beside) == 1 && report.Unread == 1 && report.Records(null, 0) == "", message);
    }

    static string NativeText => GovernorLog.Line(Native, DateTime.UtcNow)[29..];

    static string Spooled(int rules) => "2026-12-07T10:00:00.0000000Z " + Kind + "{\"rules\":" + rules + ",\"failures\":[{\"exception\":\"InvalidDataException\",\"hResult\":-2146233087,\"reason\":\"EmptyDocument\"}]}";

    static string Fresh(string parent, int index)
    {
        var store = new ProcessPolicyStore(Path.Combine(parent, index.ToString(System.Globalization.CultureInfo.InvariantCulture), "process-rules"));
        if (!store.Secure()) throw new InvalidOperationException("The governor fixture folder could not be secured.");
        Directory.CreateDirectory(Logs(store.Root));
        return store.Root;
    }

    static string Logs(string root) => Path.Combine(root, "logs");

    static string Plant(string root, string name, string text, int day = 0)
    {
        var path = Path.Combine(Logs(root), name);
        File.WriteAllText(path, text, new UTF8Encoding(false));
        if (day > 0) File.SetCreationTimeUtc(path, new DateTime(2026, 1, day, 0, 0, 0, DateTimeKind.Utc));
        return path;
    }

    static int Copies(string root, string text) =>
        new[] { "governor.log", "governor.log.1" }.Select(name => Path.Combine(Logs(root), name)).Where(File.Exists)
            .SelectMany(File.ReadAllLines).Count(line => line == text || (line.Length > 29 && line[29..] == text));

    static int Waiting(string root) => Directory.GetFiles(Logs(root)).Count(entry => entry.EndsWith(".r", StringComparison.Ordinal) || entry.EndsWith(".taking", StringComparison.Ordinal));
}
#endif
