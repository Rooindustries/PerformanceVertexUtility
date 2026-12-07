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
                check(File.Exists(waiting) && Copies(reporting, Spooled(4)) == 0 && report.Records(null) == Spooled(4) + "\n", "A write skips a record the report holds, and the report includes it");
            }
            GovernorLog.Write(reporting, Native);
            check(Copies(reporting, Spooled(4)) == 1 && Waiting(reporting) == 0, "The next write stores the record the report held");

            var stored = Fresh(parent, ++index);
            File.WriteAllText(Path.Combine(Logs(stored), "governor.log"), Spooled(5) + Environment.NewLine);
            Plant(stored, "ffffffff.0.taking", Spooled(5));
            using (var report = new GovernorLog.Spool(Logs(stored)))
            using (var active = new FileStream(Path.Combine(Logs(stored), "governor.log"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                check(report.Records(active) == "" && report.Unread == 0, "The report counts a stored taking file once, from the active log");

            var locked = Fresh(parent, ++index);
            var blocked = Plant(locked, "aaaaaaaa.r", Spooled(6));
            Plant(locked, "bbbbbbbb.r", Spooled(7));
            using (var holder = new FileStream(blocked, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                holder.Lock(0, holder.Length);
                using var report = new GovernorLog.Spool(Logs(locked));
                check(report.Unread == 1 && !report.Refused && report.Records(null) == Spooled(7) + "\n", "A spool file the report cannot read is noted and the other records still attach");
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
                check(!File.Exists(listed) && report.Unread == 0 && !report.Refused && report.Records(null) == Spooled(16) + "\n",
                    "An entry renamed between the report's list and open is read once under its new name");
            }
            finally { GovernorLog.ListedForTest = null; }

            var arriving = Fresh(parent, ++index);
            var full = Path.Combine(Logs(arriving), "governor.log");
            File.WriteAllText(full, new string('x', (int)GovernorLog.Limit) + Environment.NewLine);
            GovernorLog.RenamingForTest = next =>
            {
                GovernorLog.RenamingForTest = null;
                File.WriteAllText(next, Spooled(17) + Environment.NewLine);
            };
            try { GovernorLog.Write(arriving, Native); }
            finally { GovernorLog.RenamingForTest = null; }
            check(File.ReadAllText(full + ".1") == Spooled(17) + Environment.NewLine && File.ReadAllLines(full)[^1][29..] == NativeText,
                "An archive that arrives between the rotation check and the rename is kept, and the record goes to the active log");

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
        check(Copies(root, text) == 0 && File.Exists(entry) && File.ReadAllText(entry) == text && Copies(root, beside) == 1 && report.Unread == 1 && report.Records(null) == "", message);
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

    static string Plant(string root, string name, string text)
    {
        var path = Path.Combine(Logs(root), name);
        File.WriteAllText(path, text, new UTF8Encoding(false));
        return path;
    }

    static int Copies(string root, string text) =>
        new[] { "governor.log", "governor.log.1" }.Select(name => Path.Combine(Logs(root), name)).Where(File.Exists)
            .SelectMany(File.ReadAllLines).Count(line => line == text || (line.Length > 29 && line[29..] == text));

    static int Waiting(string root) => Directory.GetFiles(Logs(root)).Count(entry => entry.EndsWith(".r", StringComparison.Ordinal) || entry.EndsWith(".taking", StringComparison.Ordinal));
}
#endif
