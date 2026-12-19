using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;
using RooIndustries.Storage;

static class PublicationAccessChecks
{
    internal delegate void MoveCheck(Action<bool, string> check, SecurityIdentifier owner, SafeAccessTokenHandle other);

    public static void Run(Action<bool, string> check, string folder, string governor, string? launcher = null,
        string? token = null, MoveCheck? moves = null)
    {
        var assembly = Assembly.LoadFrom(governor);
        var type = assembly.GetType("RooIndustries.Storage.Publication", true)!;
        if (folder.StartsWith(@"\\", StringComparison.Ordinal))
        {
            RefusedSaveRetry(check, folder);
            return;
        }
        using var user = PublicationAppLaunch.StandardUser(token!);
        using var runner = WindowsIdentity.GetCurrent();
        Publication.Record(folder, runner.User!);
        using var access = new FolderAccess(folder, runner.User!);
        Publication.Gate Secure() => Publication.Open(PolicyRootSecurity.MarkerName(folder));
        dynamic Governor()
        {
            var key = type.GetMethod("Marker")!.Invoke(null, [folder]);
            return type.GetMethod("Open", [typeof(string)])!.Invoke(null, [key])!;
        }
        Publication.Gate App() => WindowsIdentity.RunImpersonated(user, () =>
        {
            if (PolicyRootSecurity.Elevated()) throw new IOException("The app still has administrator rights.");
            return Publication.Open(Publication.Marker(folder));
        });

        NamespaceOrders(check, folder, type);
        foreach (var (name, open) in new (string, Func<dynamic>)[]
            { ("backend", Secure), ("governor", Governor), ("app", App) })
        {
            check(Contends(Secure, open), $"The {name} opens the mutex created by the folder copy");
            check(Contends(open, Secure), $"The folder copy opens the mutex created by the {name}");
        }

        try { SecondAccountSquat(check, folder, governor, launcher!, moves); }
        catch (Exception error) when (Environment.GetEnvironmentVariable("ROO_INDUSTRIES_SCENARIO_CONTINUE") == "1")
        {
            check(false, "The second-account save check stopped with " + error.GetType().Name
                + Environment.NewLine + error.StackTrace);
        }
        CustomRoot(check, folder);
        RecordRows(check, folder, user);
        StartupLogRows(check, folder);
#if GOVERNOR_TEST_HOOKS
        DisplacedStorageTargetRows(check, folder);
#endif
        var path = Path.Combine(folder, "timeout.json");
        File.WriteAllText(path, "old");
        var held = Secure();
        held.WaitOne();
        var clock = Stopwatch.StartNew();
        var save = Task.Factory.StartNew(() =>
        {
            try { OperationFiles.WriteBytes(path, "new"u8.ToArray()); return false; }
            catch (IOException error) { return error.Message.Contains("moving its data folder"); }
        }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        try
        {
            var refused = save.WaitAsync(TimeSpan.FromSeconds(15)).GetAwaiter().GetResult();
            check(refused && clock.ElapsedMilliseconds >= 4900 && File.ReadAllText(path) == "old",
                "A save blocked by a move times out and leaves the old file intact");
        }
        finally { KeepHeldUntilEnded(held, save); }
    }

    private sealed class FolderAccess : IDisposable
    {
        private const FileSystemRights Rights = FileSystemRights.ReadAttributes | FileSystemRights.ListDirectory |
            FileSystemRights.Traverse | FileSystemRights.Synchronize;
        private readonly DirectoryInfo folder;
        private readonly SecurityIdentifier sid;

        internal FolderAccess(string folder, SecurityIdentifier sid)
        {
            this.folder = new DirectoryInfo(folder);
            this.sid = sid;
            var acl = this.folder.GetAccessControl();
            acl.AddAccessRule(Rule());
            this.folder.SetAccessControl(acl);
            if (Granted().Any(rule => rule.AccessControlType == AccessControlType.Allow &&
                rule.FileSystemRights == Rights && rule.InheritanceFlags == InheritanceFlags.ContainerInherit)) return;
            Dispose();
            throw new InvalidOperationException("The test folder does not grant the harness account its read access.");
        }

        public void Dispose()
        {
            var acl = folder.GetAccessControl();
            acl.RemoveAccessRuleSpecific(Rule());
            folder.SetAccessControl(acl);
            if (Granted().Any())
                throw new InvalidOperationException("The test folder still grants the harness account access after removal.");
        }

        private FileSystemAccessRule Rule() =>
            new(sid, Rights, InheritanceFlags.ContainerInherit, PropagationFlags.None, AccessControlType.Allow);

        private IEnumerable<FileSystemAccessRule> Granted() => folder.GetAccessControl()
            .GetAccessRules(true, false, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>()
            .Where(rule => sid.Equals(rule.IdentityReference));
    }

    private static void CustomRoot(Action<bool, string> check, string folder)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var owner = identity.User!;
        var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(owner);
        acl.AddAccessRule(new(owner, FileSystemRights.FullControl, InheritanceFlags.ContainerInherit |
            InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(users, FileSystemRights.ReadAndExecute, AccessControlType.Allow));
        var root = new DirectoryInfo(Path.Combine(folder, "custom"));
        root.Create(acl);
        Exception? customRootTestFailure = null;
        try
        {
            Publication.Record(root.FullName, Publication.Classify(root.FullName));
            var path = Path.Combine(root.FullName, "state.json");
            OperationFiles.WriteBytes(path, "private"u8.ToArray());
            var marker = Publication.Marker(root.FullName);
            IDisposable Open() => Publication.Open(marker);
            var privateRecord = Publication.Recorded(marker) == owner;
            var privatePair = Contends(Open, Open);
            var shared = root.GetAccessControl();
            shared.AddAccessRule(new(users, FileSystemRights.CreateFiles, AccessControlType.Allow));
            bool kept;
            Exception? customRootFailure = null;
            try
            {
                kept = Contends(Open, () =>
                {
                    root.SetAccessControl(shared);
                    return Open();
                }) && Publication.Recorded(marker) == owner && Publication.Classify(root.FullName) == users;
            }
            catch (Exception error)
            {
                customRootFailure = error;
                throw;
            }
            finally
            {
                try
                {
                    var restore = root.GetAccessControl();
                    restore.SetAccessRule(new(users, FileSystemRights.ReadAndExecute, AccessControlType.Allow));
                    root.SetAccessControl(restore);
                }
                catch (Exception error) when (customRootFailure is not null)
                {
                    throw new AggregateException("The publication access checks failed and their cleanup was not complete.", customRootFailure, error);
                }
            }
            OperationFiles.WriteBytes(path, "restored"u8.ToArray());
            check(privateRecord && privatePair && File.ReadAllText(path) == "restored",
                "An owner-only custom folder records its owner as its save boundary");
            check(kept, "A custom folder opened to Users after its record keeps the recorded save lock");
        }
        catch (Exception error)
        {
            customRootTestFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(root.FullName, true);
            }
            catch (Exception error) when (customRootTestFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", customRootTestFailure, error);
            }
        }
    }

    private static void StartupLogRows(Action<bool, string> check, string folder)
    {
        var root = Directory.CreateDirectory(Path.Combine(folder, "startup")).FullName;
        Exception? startupLogRowsFailure = null;
        try
        {
            var logs = Directory.CreateDirectory(Path.Combine(root, "logs")).FullName;
            var path = Path.Combine(logs, "governor.log");
            string ReadLog()
            {
                using var stream = File.OpenRead(path);
                if (stream.Length > 4096) throw new IOException("Repeated starts grew the fixture log past 4 KiB.");
                var bytes = new byte[(int)stream.Length];
                stream.ReadExactly(bytes);
                return Encoding.UTF8.GetString(bytes);
            }
            GovernorRecord[] records =
            [
                new GovernorLockRefused(LockRecordProblem.Missing, GovernorFailure.Of(new InvalidDataException())),
                new GovernorFirstSaveFailed(GovernorFailure.Of(new IOException()))
            ];
            foreach (var record in records)
            {
                var line = GovernorLog.Line(record, DateTime.UtcNow);
                foreach (var (name, ending) in new[] { ("LF", "\n"), ("CRLF", "\r\n"), ("CR", "\r"), ("none", "") })
                {
                    File.WriteAllText(path, line + ending);
                    GovernorLog.Write(root, record, unlessLast: true);
                    GovernorLog.Write(root, record, unlessLast: true);
                    var expected = ending switch { "" => Environment.NewLine, "\r" => "\r\n", _ => ending };
                    check(ReadLog() == line + expected,
                        $"{record.GetType().Name} keeps one collectable entry after two starts with {name}");
                }
                var damaged = new string('x', 28) + line[28..];
                File.WriteAllText(path, damaged);
                GovernorLog.Write(root, record, unlessLast: true);
                GovernorLog.Write(root, record, unlessLast: true);
                var saved = ReadLog();
                var (kept, leftOut) = GovernorLog.Records(saved);
                check(saved.StartsWith(damaged + Environment.NewLine, StringComparison.Ordinal)
                        && leftOut == 1 && GovernorLog.Parse(kept.TrimEnd('\r', '\n')) == record,
                    $"{record.GetType().Name} preserves malformed content separately and appends once");
            }
        }
        catch (Exception error)
        {
            startupLogRowsFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(root, true);
            }
            catch (Exception error) when (startupLogRowsFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", startupLogRowsFailure, error);
            }
        }
    }

    private static void RecordRows(Action<bool, string> check, string folder, SafeAccessTokenHandle user)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
        var oversized = Directory.CreateDirectory(Path.Combine(folder, "oversized")).FullName;
        Exception? recordRowsFailure = null;
        try
        {
            var child = Directory.CreateDirectory(Path.Combine(oversized, "child")).FullName;
            File.WriteAllText(Path.Combine(oversized, Publication.RecordFile), users.Value.PadRight(184));
            foreach (var root in new[] { oversized, child })
            {
                var damaged = false;
                try { using var gate = new Publication(Path.Combine(root, "output.json")); }
                catch (InvalidDataException error) when (Publication.Refusal(error) == LockRecordProblem.Damaged)
                {
                    damaged = true;
                }
                check(damaged, "An oversized lock record refuses saves as damaged at " + Path.GetFileName(root));
            }
        }
        catch (Exception error)
        {
            recordRowsFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(oversized, true);
            }
            catch (Exception error) when (recordRowsFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", recordRowsFailure, error);
            }
        }
        var planted = Directory.CreateDirectory(Path.Combine(folder, "planted", "data")).FullName;
        var record = new FileInfo(Path.Combine(folder, "planted", "lock-boundary.sid"));
        File.WriteAllText(record.FullName, identity.User!.Value);
        var writable = record.GetAccessControl();
        writable.AddAccessRule(new(users, FileSystemRights.Modify, AccessControlType.Allow));
        record.SetAccessControl(writable);
        var plantedResult = Refusal(() => Publication.Open(Publication.Marker(planted)));
        check(plantedResult.Contains("not trusted"), "A per-user lock record that other accounts can change refuses the save lock: " + FormatOutcome(plantedResult));

        var bare = Directory.CreateDirectory(Path.Combine(Path.GetDirectoryName(folder)!,
            "roo-industries-unrecorded-" + Guid.NewGuid().ToString("N"))).FullName;
        Exception? recordRowsFailure2 = null;
        try
        {
            var missing = Refusal(() => Publication.Open(Publication.Marker(bare)));
            check(missing.Contains("has no lock record"), "A data folder with no lock record refuses the save lock: " + FormatOutcome(missing));
            var output = Path.Combine(bare, "output.json");
            OperationFiles.WriteBytes(output, "first"u8.ToArray());
            OperationFiles.WriteBytes(output, "second"u8.ToArray());
            check(File.ReadAllText(output) == "second" && Publication.Recorded(Publication.Marker(bare)) == null
                && !File.Exists(Path.Combine(bare, "lock-boundary.sid")),
                "A save outside any data folder replaces its file with no lock and writes no record");
        }
        catch (Exception caught)
        {
            recordRowsFailure2 = caught;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(bare, true);
            }
            catch (Exception caught) when (recordRowsFailure2 is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", recordRowsFailure2, caught);
            }
        }

        var setup = Directory.CreateDirectory(Path.Combine(folder, "setup")).FullName;
        Publication.Record(setup, new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
        var setupMarker = Publication.Marker(setup);
        Publication.Gate Setup() => Publication.Open(setupMarker);
        var created = WindowsIdentity.RunImpersonated(user, () => Refusal(Setup));
        bool again;
        using (var first = Setup()) { first.WaitOne(); first.ReleaseMutex(); }
        using (var second = Setup()) { again = second.WaitOne(0); if (again) second.ReleaseMutex(); }
        var heldOut = "opened";
        using (var held = Setup())
        {
            held.WaitOne();
            try { heldOut = WindowsIdentity.RunImpersonated(user, () => Refusal(Setup)); }
            finally { held.ReleaseMutex(); }
        }
        check(again && Contends(Setup, Setup), "Elevated setup runs take the Administrators save lock back to back and contend on it");
        check(created != "opened" && heldOut != "opened",
            "A standard token can neither create nor open the Administrators save lock: " + FormatOutcome(created) + "; " + FormatOutcome(heldOut));
    }

    private static string Refusal(Func<IDisposable> open)
    {
        try { open().Dispose(); return "opened"; }
        catch (Exception error) { return (error.InnerException ?? error).Message; }
    }

    private static string FormatOutcome(string outcome) =>
        outcome is "opened" or "denied" or "read" or "empty" or "written" ? outcome : "refused";

    private static void NamespaceOrders(Action<bool, string> check, string folder, Type governor)
    {
        var other = Path.Combine(folder, "second-boundary");
        Directory.CreateDirectory(other);
        using (var runner = WindowsIdentity.GetCurrent()) Publication.Record(other, runner.User!);
        var marker = governor.GetMethod("Marker")!;
        var open = governor.GetMethod("Open", [typeof(string)])!;
        var openers = new (string, Func<string, dynamic>)[]
        {
            ("backend", path => Publication.Open(Publication.Marker(path))),
            ("governor", path => open.Invoke(null, [marker.Invoke(null, [path])])!),
        };
        foreach (var (boundary, second) in new[] { ("the same folder", folder), ("two folders", other) })
            foreach (var (order, firstClosed) in new[] { ("first", true), ("second", false) })
            {
                var failed = new List<string>();
                foreach (var (nameA, openA) in openers)
                    foreach (var (nameB, openB) in openers)
                    {
                        var pair = nameA + "+" + nameB;
                        try { if (!Orders(openA, folder, openB, second, firstClosed)) failed.Add(pair); }
                        catch (Exception error) { failed.Add(pair + ": " + (error.InnerException ?? error).GetType().Name); }
                    }
                if (failed.Count > 0) Console.WriteLine("MEASURE namespace " + string.Join("; ", failed));
                check(failed.Count == 0,
                    $"Two save locks on {boundary} in one process open, contend and close with the {order} one closed first");
            }
    }

    private static bool Orders(
        Func<string, dynamic> openA, string a, Func<string, dynamic> openB, string b, bool firstClosed)
    {
        var opened = new List<dynamic>();
        dynamic Take(Func<string, dynamic> open, string path)
        {
            var gate = open(path);
            opened.Add(gate);
            return gate;
        }
        try
        {
            var first = Take(openA, a);
            var second = Take(openB, b);
            var ok = Blocks(first, second) == (a == b);
            (firstClosed ? first : second).Dispose();
            var (remaining, path) = firstClosed ? (second, b) : (first, a);
            ok &= Blocks(remaining, Take(openA, path));
            foreach (var gate in opened) gate.Dispose();
            return ok && Blocks(Take(openA, a), Take(openB, a));
        }
        finally { foreach (var gate in opened) gate.Dispose(); }
    }

    private static bool Blocks(dynamic held, dynamic other)
    {
        held.WaitOne();
        try
        {
            return Task.Factory.StartNew(() =>
            {
                if (!other.WaitOne(0)) return true;
                other.ReleaseMutex();
                return false;
            }, TaskCreationOptions.LongRunning).GetAwaiter().GetResult();
        }
        finally { held.ReleaseMutex(); }
    }

    private static string FormatCleanupFailure(string name, Exception error) =>
        name + " (" + FormatCleanupException(error) + ")";

    private static string FormatCleanupException(Exception error) =>
        error is AggregateException aggregate
            ? "AggregateException: " + (aggregate.InnerExceptions.Count == 0
                ? aggregate.Message
                : string.Join("; ", aggregate.InnerExceptions.Select(FormatCleanupException)))
            : error.GetType().Name;

    private static bool Contends(Func<dynamic> first, Func<dynamic> second)
    {
        using var held = first();
        using var other = second();
        return Blocks(held, other);
    }

    private static void SecondAccountSquat(Action<bool, string> check, string folder, string governor,
        string launcher, MoveCheck? moves)
    {
        var name = "RooIndustries" + Guid.NewGuid().ToString("N")[..7];
        using var password = RandomPassword();
        var runnerFacts = PublicationAppLaunch.ReadCurrentTokenFacts();
        var ownerSid = new SecurityIdentifier(runnerFacts.UserSid);
        SecurityIdentifier? sid = null;
        string? root = null;
        string? control = null;
        SquatProcess? child = null;
        PublicationAppLaunch? appLaunch = null;
        RooIndustriesJobChild? governorSaveChild = null;
        var accountCreated = false;
        var cleanupFailures = new List<string>();
        Exception? secondAccountSquatFailure = null;
        try
        {
            CreateAccount(name, password);
            accountCreated = true;
            using (var token = Logon(name, password))
                sid = WindowsIdentity.RunImpersonated(token, () =>
                {
                    using var identity = WindowsIdentity.GetCurrent();
                    return identity.User ?? throw new InvalidOperationException(
                        "The disposable account has no user SID.");
                });
            AddToGroup(sid, WellKnownSidType.BuiltinUsersSid);
            using (var token = Logon(name, password))
            {
                var facts = WindowsIdentity.RunImpersonated(token, () =>
                {
                    using var identity = WindowsIdentity.GetCurrent();
                    var principal = new WindowsPrincipal(identity);
                    var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
                    var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                    return (identity.User, IsUser: identity.Groups?.Contains(users) == true,
                        IsAdmin: principal.IsInRole(admins));
                });
                var standard = facts.IsUser && !facts.IsAdmin && facts.User == sid && facts.User != ownerSid;
                check(standard, "The squatter is a separate standard local account");
                if (!standard) throw new InvalidOperationException("The disposable account is not a standard user.");
            }
            var controlPath = CreateControlFolder(ownerSid, sid!);
            control = controlPath;
            var fixture = CreatePerUserRoot(controlPath, ownerSid);
            var fixtureOwner = new DirectoryInfo(fixture).GetAccessControl()
                .GetOwner(typeof(SecurityIdentifier)) as SecurityIdentifier
                ?? throw new InvalidOperationException("The per-user save root has no owner.");
            root = fixture;
            check(fixtureOwner == ownerSid, "The per-user save root is owned by the runner");
            if (fixtureOwner != ownerSid)
                throw new InvalidOperationException("The per-user save root is not owned by the runner.");
            Publication.Record(root, ownerSid);
            var runtime = CreateRuntimeCopy(controlPath, ownerSid, sid!);
            var marker = Publication.Marker(root);
            var readyPath = Path.Combine(control, "ready.json");
            using (var squatToken = Logon(name, password))
                child = new SquatProcess(PublicationAppLaunch.StartSquatter(launcher, new PublicationSquatRequest(
                    runtime, marker, ownerSid.Value, readyPath, squatToken.DangerousGetHandle().ToInt64())));
            child.WaitFor(readyPath);
            var ready = JsonSerializer.Deserialize<SquatReady>(File.ReadAllText(readyPath)) ??
                throw new InvalidOperationException("The disposable account returned no mutex squat result.");
            check(ready.Standard && ready.DifferentUser, "The squatter process has a distinct standard token");
            check(ready.GlobalHeld, "A second local account holds the legacy global save name");
            check(!ready.PrivateHeld && ready.NamespaceError == 5,
                "A second local account is denied the private save namespace (error " + ready.NamespaceError + ")");
            AdminOwnedRoot(check, folder, ownerSid, name, password);
            SelectedFileRead(check, folder, sid!);
            OtherAccountRoot(check, sid!, name, password);
            SecondIdentityOrders(check, folder, ownerSid, name, password);
            OtherAccountSaves(check, controlPath, ownerSid, name, password);
            if (moves is not null)
            {
                using var other = Logon(name, password);
                moves(check, ownerSid, other);
            }

            var path = Path.Combine(root, "state.json");
            File.WriteAllText(path, "old");
            var governorBytes = Encoding.UTF8.GetBytes("governor-new");
            var appBytes = Encoding.UTF8.GetBytes("app-new");
            var governorReadyPath = Path.Combine(controlPath, "governor-save.ready");
            var governorGoPath = Path.Combine(controlPath, "governor-save.go");
            var appInputPath = Path.Combine(controlPath, "app-save.bytes");
            var appReadyPath = Path.Combine(controlPath, "app-save.ready");
            var appGoPath = Path.Combine(controlPath, "app-save.go");
            var appResultPath = Path.Combine(controlPath, "app-save.error");
            File.WriteAllBytes(appInputPath, appBytes);
            appLaunch = new PublicationAppLaunch(launcher, runtime, appInputPath, path, appReadyPath,
                appGoPath, appResultPath);
            var launcherFacts = appLaunch.Start();
            var governorStarted = Stopwatch.StartNew();
            governorSaveChild = StartGovernorSave(governor, path, governorBytes,
                governorReadyPath, governorGoPath);
            WaitForGovernorReady(governorSaveChild, governorReadyPath, governorStarted);
            var appFacts = appLaunch.WaitForReady(TimeSpan.FromMilliseconds(RooIndustriesJobChild.ChildDeadline));
            check(appFacts.UserSid == ownerSid.Value, "The app save child reports the runner SID");
            check(!appFacts.IsElevated, "The app save child token is not elevated");
            check(appFacts.IntegrityRid == 0x2000, "The app save child has medium integrity");
            check(appFacts.LogonHigh != runnerFacts.LogonHigh || appFacts.LogonLow != runnerFacts.LogonLow,
                "The app save child uses a separate logon session");
            check(appFacts.ElevationType == 3 && runnerFacts.ElevationType == 2,
                "The app save child runs on the Windows-made limited token");
            check(appFacts.AdminsDenyOnly && !runnerFacts.AdminsDenyOnly,
                "The app save child has administrators only as deny-only");
            check(!appFacts.HasTcb && launcherFacts.HasTcb, "The app save child lacks SeTcbPrivilege");
            check(!appFacts.HasAssignPrimary && launcherFacts.HasAssignPrimary,
                "The app save child lacks SeAssignPrimaryTokenPrivilege");

            var writes = new (string Name, Action<string, byte[]> Save, Func<string, byte[], bool> Saved)[]
            {
                ("backend", (path, bytes) => OperationFiles.WriteBytes(path, bytes),
                    (path, bytes) => File.ReadAllBytes(path).SequenceEqual(bytes)),
                ("governor", (path, bytes) => SaveGovernor(governorSaveChild!, governorGoPath),
                    (path, bytes) => JsonSerializer.Deserialize<string>(File.ReadAllText(path)) ==
                    Encoding.UTF8.GetString(bytes)),
                ("app", (path, bytes) => SaveAsRunner(appLaunch.Process, appGoPath, appResultPath),
                    (path, bytes) => File.ReadAllBytes(path).SequenceEqual(bytes))
            };
            var blocked = new List<string>();
            foreach (var write in writes)
            {
                var bytes = Encoding.UTF8.GetBytes(write.Name + "-new");
                var clock = Stopwatch.StartNew();
                try
                {
                    write.Save(path, bytes);
                    if (!write.Saved(path, bytes)) blocked.Add(write.Name + " (old bytes kept)");
                    else if (clock.Elapsed > TimeSpan.FromSeconds(5)) blocked.Add(write.Name + " (over 5 s)");
                }
                catch (Exception error)
                {
                    blocked.Add(write.Name + " (" + error.GetType().Name + ")");
                }
            }
            check(child.Alive, "The second local account held the legacy save name until the last save finished");
            check(blocked.Count == 0, blocked.Count == 0
                ? "A second local account cannot block the backend, governor or app save"
                : "A second local account blocked these saves: " + string.Join(", ", blocked));
            File.WriteAllText(readyPath + ".release", "");
            check(child.Exited(TimeSpan.FromSeconds(30)) == 0, "The second local account released its squat when told to");
        }
        catch (Exception error)
        {
            secondAccountSquatFailure = error;
            throw;
        }
        finally
        {
            try
            {
                try { appLaunch?.Dispose(); }
                catch (Exception error) { cleanupFailures.Add(FormatCleanupFailure("launcher", error)); }
                try { governorSaveChild?.Dispose(); }
                catch (Exception error) { cleanupFailures.Add(FormatCleanupFailure("process", error)); }
                try { child?.Dispose(); }
                catch (Exception error) { cleanupFailures.Add(FormatCleanupFailure("process", error)); }
                if (sid != null)
                {
                    try { PerRunAdmin.DeleteProfile(sid); }
                    catch (Exception error) { cleanupFailures.Add(FormatCleanupFailure("profile", error)); }
                }
                if (accountCreated)
                {
                    try
                    {
                        var status = NetUserDel(null, name);
                        if (status != 0 && status != 2221 || UserExists(name)) cleanupFailures.Add("account");
                    }
                    catch (Exception error) { cleanupFailures.Add(FormatCleanupFailure("account", error)); }
                }
                if (root != null) RemoveFixture(root, cleanupFailures, "fixture");
                if (control != null) RemoveFixture(control, cleanupFailures, "control");
                check(cleanupFailures.Count == 0, cleanupFailures.Count == 0
                    ? "The disposable local account and its profile are deleted"
                    : "The disposable account cleanup left: " + string.Join(", ", cleanupFailures.Distinct()));
            }
            catch (Exception error) when (secondAccountSquatFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", secondAccountSquatFailure, error);
            }
        }
    }

    private static RooIndustriesJobChild StartGovernorSave(string governor, string path, byte[] bytes,
        string readyPath, string goPath)
    {
        var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var method = "GetType('RooIndustriesProcessGovernor').GetMethod('WriteJsonFile',"
            + "[Reflection.BindingFlags]'NonPublic,Static')";
        var script = "$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';try{$assembly=[Reflection.Assembly]::LoadFrom("
            + RooIndustriesPowerShellText.Literal(governor) + ");$writer=$assembly." + method
            + ";if($null -eq $writer){throw 'The governor writer method is missing.'};"
            + "[IO.File]::WriteAllText(" + RooIndustriesPowerShellText.Literal(readyPath) + ",'ready');"
            + "while(-not [IO.File]::Exists(" + RooIndustriesPowerShellText.Literal(goPath)
            + ")){Start-Sleep -Milliseconds 50};$null=$writer.Invoke($null,@("
            + RooIndustriesPowerShellText.Literal(Encoding.UTF8.GetString(bytes)) + ","
            + RooIndustriesPowerShellText.Literal(path)
            + "))}catch{[Console]::Error.WriteLine($_.Exception.GetBaseException().ToString());exit 1}";
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
        var start = new ProcessStartInfo(shell)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded })
            start.ArgumentList.Add(argument);
        return RooIndustriesJobChild.Start(start);
    }

    private static void WaitForGovernorReady(RooIndustriesJobChild process, string readyPath,
        Stopwatch clock)
    {
        while (!File.Exists(readyPath))
        {
            if (process.WaitForExit(0))
            {
                if (File.Exists(readyPath)) return;
                process.Finish(10000, "The governor save child");
                throw new InvalidOperationException("The governor save child exited " + process.ExitCode + " before becoming ready: " + (process.Error + Environment.NewLine + process.Output).Trim());
            }
            if (clock.ElapsedMilliseconds > RooIndustriesJobChild.ChildDeadline)
                process.Stop("The governor save child did not become ready within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s");
            Thread.Sleep(50);
        }
    }

    private static void SaveGovernor(RooIndustriesJobChild process, string goPath)
    {
        File.WriteAllText(goPath, "go");
        process.Finish(RooIndustriesJobChild.ChildDeadline, "Governor save");
        var error = process.Error.Trim();
        if (process.ExitCode != 0 || error.Length != 0)
        {
            throw new InvalidOperationException("Windows PowerShell 5.1 governor save failed with exit code "
                + process.ExitCode + " and " + error.Length + " characters of error output.");
        }
    }

    private static void SaveAsRunner(SafeProcessHandle process, string goPath, string resultPath)
    {
        File.WriteAllText(goPath, "go");
        if (!PublicationAppLaunch.Exited(process, "app save child", 5000))
            throw new TimeoutException("The app save child did not exit within 5 seconds.");
        if (!GetExitCodeProcess(process.DangerousGetHandle(), out var code))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "GetExitCodeProcess(app save child) failed.");
        if (code != 0)
        {
            var detail = File.Exists(resultPath) ? File.ReadAllText(resultPath)
                : "CreateProcessAsUser app save child exited with code 0x" + code.ToString("X8") + ".";
            throw new InvalidOperationException(detail);
        }
    }

    public static int OwnerSaveChild(string input, string path, string ready, string go, string result)
    {
        try
        {
            var temporary = ready + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(
                PublicationAppLaunch.ReadCurrentTokenFacts()));
            File.Move(temporary, ready);
            while (!File.Exists(go)) Thread.Sleep(50);
            OperationFiles.WriteBytes(path, File.ReadAllBytes(input));
            return 0;
        }
        catch (Exception error)
        {
            try { File.WriteAllText(result, error.GetType().Name); }
            catch (Exception writeError)
            {
                Report("App save", error);
                Report("Writing the app save result", writeError);
            }
            return 1;
        }

        static void Report(string operation, Exception failure)
        {
            for (Exception? cause = failure; cause != null; cause = cause.InnerException)
                Console.Error.WriteLine($"{operation} failed with {cause.GetType().Name} (0x{cause.HResult:X8}). " +
                    new StackTrace(cause, false));
        }
    }

    private static void KeepHeldUntilEnded(Publication.Gate held, Task save)
    {
        if (!save.IsCompleted)
        {
            save.ContinueWith(_ => held.Dispose(), TaskScheduler.Default);
            return;
        }
        try { held.ReleaseMutex(); }
        finally { held.Dispose(); }
    }

    private static void RefusedSaveRetry(Action<bool, string> check, string folder)
    {
        var retryFolder = Path.Combine(folder, "refused-save-retry");
        Directory.CreateDirectory(retryFolder);
        using (var identity = WindowsIdentity.GetCurrent()) Publication.Record(retryFolder, identity.User!);
        var path = Path.Combine(retryFolder, "state.json");
        var temporaryPrefix = Path.GetFileName(path).ToUpperInvariant();
        using (var hash = SHA256.Create())
            temporaryPrefix = BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(temporaryPrefix)))
                .Replace("-", "").Substring(0, 16) + ".";
        var first = Encoding.UTF8.GetBytes("{\"attempt\":1}");
        var retry = Encoding.UTF8.GetBytes("{\"attempt\":2}");
        void Save(byte[] bytes)
        {
            var temporaryName = temporaryPrefix + Guid.NewGuid().ToString("N").Substring(0, 8) + ".tmp";
            var temporary = Path.Combine(retryFolder, temporaryName);
            var file = RooIndustriesTemporaryFile.Create(temporary, path) ??
                throw new IOException("A temporary save name was already taken.");
            try
            {
                file.Stream.Write(bytes, 0, bytes.Length);
                file.Publish();
            }
            finally { file.Dispose(); }
        }
        Exception? refusal;
        bool noTemporaryAfterRefusal;
        var clock = Stopwatch.StartNew();
        var held = Publication.Open(PolicyRootSecurity.MarkerName(retryFolder));
        held.WaitOne();
        var save = Task.Factory.StartNew<Exception?>(() =>
        {
            try { Save(first); return null; }
            catch (Exception error) { return error; }
        }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        try
        {
            refusal = save.WaitAsync(TimeSpan.FromSeconds(15)).GetAwaiter().GetResult();
            noTemporaryAfterRefusal = Directory.GetFiles(retryFolder, "*.tmp").Length == 0;
        }
        finally { KeepHeldUntilEnded(held, save); }
        var refused = refusal is IOException refusalError &&
            refusalError.Message.Contains("moving its data folder", StringComparison.OrdinalIgnoreCase) &&
            clock.ElapsedMilliseconds >= 4900 && !File.Exists(path);
        Exception? retryError = null;
        try { Save(retry); }
        catch (Exception error) { retryError = error; }
        var saved = retryError is null && File.Exists(path) && File.ReadAllBytes(path).SequenceEqual(retry) &&
            Directory.GetFiles(retryFolder, "*.tmp").Length == 0;
        check(refused && noTemporaryAfterRefusal && saved,
            "A refused save leaves no journal and a same-path retry publishes");
    }

#if GOVERNOR_TEST_HOOKS
    private static void DisplacedStorageTargetRows(Action<bool, string> check, string folder)
    {
        check(StorageRefusedFirstSave(folder),
            "A refused first save leaves no temporary copy and a same-path retry publishes");
        check(StorageTargetMissing(folder),
            "A displaced target keeps one copy for Storage, then a later save publishes cleanly");
        check(StorageTargetPresent(folder),
            "A displaced target that remains keeps its old bytes and Storage removes its temporary copy");
    }

    private static bool StorageTargetMissing(string folder)
    {
        var fixture = Path.Combine(folder, "storage-displaced-missing-" + Guid.NewGuid().ToString("N"));
        var created = false;
        Exception? fixtureFailure = null;
        try
        {
            Directory.CreateDirectory(fixture);
            created = true;
            var path = Path.Combine(fixture, "state.json");
            var old = Encoding.UTF8.GetBytes("old-storage-state");
            var next = Encoding.UTF8.GetBytes("new-storage-state");
            File.WriteAllBytes(path, old);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", path);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", "target-missing");
            Exception? failure = null;
            try { SaveStorage(path, next); }
            catch (IOException error) { failure = error; }
            var temporary = Directory.GetFiles(fixture, "*.tmp");
            var displaced = failure is IOException && temporary.Length == 1 && Directory.Exists(path)
                && !File.Exists(path) && File.Exists(path + ".displaced")
                && File.ReadAllBytes(path + ".displaced").SequenceEqual(old)
                && File.ReadAllBytes(temporary[0]).SequenceEqual(next);
            if (!displaced) return false;
            var kept = temporary[0];
            Directory.Delete(path);
            SaveStorage(path, next);
            var remaining = Directory.GetFiles(fixture, "*.tmp");
            var clean = File.Exists(path) && File.ReadAllBytes(path).SequenceEqual(next)
                && File.ReadAllBytes(path + ".displaced").SequenceEqual(old)
                && remaining.Length == 1 && String.Equals(remaining[0], kept, StringComparison.OrdinalIgnoreCase);
            if (File.Exists(kept)) File.Delete(kept);
            return clean;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
        catch (Exception error)
        {
            fixtureFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", null);
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", null);
                if (created && Directory.Exists(fixture)) Directory.Delete(fixture, true);
            }
            catch (Exception error) when (fixtureFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", fixtureFailure, error);
            }
        }
    }

    private static bool StorageRefusedFirstSave(string folder)
    {
        var fixture = Path.Combine(folder, "storage-first-save-" + Guid.NewGuid().ToString("N"));
        var created = false;
        Exception? ownedFixtureFailure = null;
        try
        {
            Directory.CreateDirectory(fixture);
            created = true;
            var path = Path.Combine(fixture, "state.json");
            var next = Encoding.UTF8.GetBytes("new-storage-state");
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", path);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", "first-save");
            Exception? failure = null;
            try { SaveStorage(path, next); }
            catch (IOException error) { failure = error; }
            var refused = failure is IOException && (failure.HResult & 0xffff) == 5
                && !File.Exists(path) && !File.Exists(path + ".displaced")
                && Directory.GetFiles(fixture, "*.tmp").Length == 0;
            if (!refused) return false;
            SaveStorage(path, next);
            return File.Exists(path) && File.ReadAllBytes(path).SequenceEqual(next)
                && Directory.GetFiles(fixture, "*.tmp").Length == 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
        catch (Exception error)
        {
            ownedFixtureFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", null);
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", null);
                if (created && Directory.Exists(fixture)) Directory.Delete(fixture, true);
            }
            catch (Exception error) when (ownedFixtureFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", ownedFixtureFailure, error);
            }
        }
    }

    private static bool StorageTargetPresent(string folder)
    {
        var fixture = Path.Combine(folder, "storage-displaced-present-" + Guid.NewGuid().ToString("N"));
        var created = false;
        Exception? heldFixtureFailure = null;
        try
        {
            Directory.CreateDirectory(fixture);
            created = true;
            var path = Path.Combine(fixture, "state.json");
            var old = Encoding.UTF8.GetBytes("old-storage-state");
            var next = Encoding.UTF8.GetBytes("new-storage-state");
            File.WriteAllBytes(path, old);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", path);
            Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", "target-present");
            Exception? failure = null;
            try { SaveStorage(path, next); }
            catch (IOException error) { failure = error; }
            return failure is IOException && File.Exists(path) && File.ReadAllBytes(path).SequenceEqual(old)
                && !File.Exists(path + ".displaced") && Directory.GetFiles(fixture, "*.tmp").Length == 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
        catch (Exception error)
        {
            heldFixtureFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_DISPLACE", null);
                Environment.SetEnvironmentVariable("ROO_INDUSTRIES_TEST_REPLACE_MODE", null);
                if (created && Directory.Exists(fixture)) Directory.Delete(fixture, true);
            }
            catch (Exception error) when (heldFixtureFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", heldFixtureFailure, error);
            }
        }
    }

    private static void SaveStorage(string path, byte[] bytes)
    {
        var temporary = Path.Combine(Path.GetDirectoryName(path)!, Guid.NewGuid().ToString("N") + ".tmp");
        var file = RooIndustriesTemporaryFile.Create(temporary, path) ??
            throw new IOException("A temporary storage save name was already taken.");
        try
        {
            file.Stream.Write(bytes, 0, bytes.Length);
            file.Publish();
        }
        finally { file.Dispose(); }
    }
#endif

    public static void SquatChild(string marker, string ownerSidValue, string readyPath)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var squatterSid = identity.User ?? throw new InvalidOperationException("The squatter has no user SID.");
        var ownerSid = new SecurityIdentifier(ownerSidValue);
        var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
        var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var principal = new WindowsPrincipal(identity);
        var standard = identity.Groups?.Contains(users) == true && !principal.IsInRole(admins);
        var differentUser = squatterSid != ownerSid;
        using var global = HoldMutex(OldMutexName(marker), squatterSid);
        using var privateNamespace = HoldPrivateNamespace(marker, ownerSid, squatterSid, out var privateMutex, out var namespaceError);
        using (privateMutex)
        {
            var result = new SquatReady(standard, differentUser, global != null, privateMutex != null, namespaceError);
            var temporary = readyPath + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(result));
            File.Move(temporary, readyPath);
            var clock = Stopwatch.StartNew();
            while (!File.Exists(readyPath + ".release") && clock.Elapsed < TimeSpan.FromMinutes(10)) Thread.Sleep(100);
        }
    }

    private static void AdminOwnedRoot(Action<bool, string> check, string folder, SecurityIdentifier ownerSid,
        string name, SecureString password)
    {
        var root = new DirectoryInfo(CreatePerUserRoot(folder, ownerSid));
        var acl = root.GetAccessControl();
        acl.SetOwner(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
        root.SetAccessControl(acl);
        var marker = Publication.Marker(root.FullName);
        Publication.Record(root.FullName, Publication.Classify(root.FullName));
        string other;
        using (var held = Publication.Open(marker))
        using (var token = Logon(name, password))
        {
            held.WaitOne();
            try { other = WindowsIdentity.RunImpersonated(token, () => Refusal(() => Publication.Open(marker))); }
            finally { held.ReleaseMutex(); }
        }
        check(Publication.Recorded(marker) == ownerSid && other != "opened",
            "Two accounts on an owner-only folder owned by Administrators share its one recorded lock: " + FormatOutcome(other));
    }

    private static void SecondIdentityOrders(Action<bool, string> check, string folder, SecurityIdentifier ownerSid,
        string name, SecureString password)
    {
        var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
        var leases = (System.Collections.IDictionary)typeof(Publication)
            .GetField("Leases", BindingFlags.NonPublic | BindingFlags.Static)!.GetValue(null)!;
        HashSet<string> Keys() { lock (leases) return leases.Keys.Cast<string>().ToHashSet(); }
        int Count(string key) { lock (leases) return ((KeyValuePair<SafeHandle, int>)leases[key]!).Value; }
        using var token = Logon(name, password);
        Func<string, dynamic> Runner(SecurityIdentifier sid) => marker => Publication.Open(marker, sid);
        Func<string, dynamic> Other(SecurityIdentifier sid) =>
            marker => WindowsIdentity.RunImpersonated(token, () => Publication.Open(marker, sid));

        var shared = Publication.Marker(Directory.CreateDirectory(Path.Combine(folder, "second-identity-users")).FullName);
        var failed = new List<string>();
        foreach (var (order, openA, openB) in new[]
            { ("runner first", Runner(users), Other(users)), ("other account first", Other(users), Runner(users)) })
            foreach (var firstClosed in new[] { true, false })
            {
                var pair = order + (firstClosed ? ", first closed" : ", second closed");
                try { if (!Orders(openA, shared, openB, shared, firstClosed)) failed.Add(pair); }
                catch (Exception error) { failed.Add(pair + ": " + (error.InnerException ?? error).GetType().Name); }
            }
        var before = Keys();
        string[] added;
        var count = 0;
        using (Publication.Open(shared, users))
        using (WindowsIdentity.RunImpersonated(token, () => Publication.Open(shared, users)))
        {
            added = Keys().Except(before).ToArray();
            if (added.Length == 1) count = Count(added[0]);
        }
        check(failed.Count == 0 && added.Length == 1 && count == 2 && Keys().SetEquals(before),
            "A second account in one process opens the Users save lock through the folder's one namespace and contends on it in every order: "
            + string.Join("; ", failed) + " (" + added.Length + " new namespaces, " + count + " leases)");

        var own = Publication.Marker(Directory.CreateDirectory(Path.Combine(folder, "second-identity-owner")).FullName);
        string Refuse()
        {
            try
            {
                WindowsIdentity.RunImpersonated(token, () => Publication.Open(own, ownerSid)).Dispose();
                return "opened";
            }
            catch (InvalidDataException error) when (Publication.Refusal(error) == LockRecordProblem.OtherAccount)
            {
                return error.InnerException is Win32Exception { NativeErrorCode: 5 } ? "denied" : "refused";
            }
            catch (Exception error) { return error.GetType().FullName!; }
        }
        before = Keys();
        var otherFirst = Refuse();
        var unleased = Keys().SetEquals(before);
        string runnerFirst;
        bool held;
        using (var mine = Publication.Open(own, ownerSid))
        {
            runnerFirst = Refuse();
            using var again = Publication.Open(own, ownerSid);
            held = Keys().Except(before).Count() == 1 && Blocks(mine, again);
        }
        check(otherFirst == "denied" && unleased && runnerFirst == "denied" && held && Keys().SetEquals(before),
            "A second account in one process is refused at the save lock open of a folder recorded for this account in every order: "
            + "other account first " + otherFirst + ", runner first " + runnerFirst);
    }

    private static void OtherAccountSaves(Action<bool, string> check, string parent, SecurityIdentifier owner,
        string name, SecureString password)
    {
        using var token = Logon(name, password);
        var root = Directory.CreateDirectory(Path.Combine(parent, "move")).FullName;
        Publication.Record(root, owner);
        var nested = Directory.CreateDirectory(Path.Combine(root, "operations")).FullName;
        using var gate = Publication.Open(Publication.Marker(root));
        foreach (var folder in new[] { root, nested })
        {
            var file = Path.Combine(folder, "state.json");
            File.WriteAllText(file, "old");
            void Refused(string phase)
            {
                try
                {
                    WindowsIdentity.RunImpersonated(token, () => OperationFiles.WriteBytes(file, "wrong"u8.ToArray()));
                    throw new InvalidOperationException("A second identity opened the owner's save lock " + phase);
                }
                catch (InvalidDataException error) when (Publication.Refusal(error) == LockRecordProblem.OtherAccount)
                {
                    check(error.Message.Contains("another Windows account") && File.ReadAllText(file) == "old",
                        "Another account's save is refused by name " + phase + " the folder copy");
                }
            }
            Refused("before");
            if (!gate.WaitOne(5000)) throw new TimeoutException("The owner could not start the folder copy.");
            try
            {
                Refused("during");
                var copy = Path.Combine(parent, Guid.NewGuid().ToString("N"));
                File.Copy(file, copy);
                check(File.ReadAllText(copy) == "old", "The other account did not change the copied generation");
            }
            finally { gate.ReleaseMutex(); }
            Refused("after");
        }
    }

    private static void SelectedFileRead(Action<bool, string> check, string folder, SecurityIdentifier other)
    {
        var selected = Path.Combine(Path.GetDirectoryName(folder)!, "roo-industries-selected-" + Guid.NewGuid().ToString("N"));
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
        foreach (var sid in new[] { other, new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null) })
            acl.AddAccessRule(new(sid, FileSystemRights.FullControl, InheritanceFlags.ContainerInherit |
                InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(selected).Create(acl);
        Exception? selectedFileReadFailure = null;
        try
        {
            var file = Path.Combine(selected, "game.cfg");
            File.WriteAllText(file, "");
            string read;
            try
            {
                using var lease = FileLease.OpenPolicy(file);
                read = lease.ReadPolicy().Security.Length > 0 ? "read" : "empty";
            }
            catch (Exception error) { read = error.Message; }
            check(read == "read" && Publication.Recorded(Publication.Marker(selected)) == null,
                "A permission snapshot of a file in another account's folder opens no save lock: " + FormatOutcome(read));
        }
        catch (Exception error)
        {
            selectedFileReadFailure = error;
            throw;
        }
        finally
        {
            try
            {
                Directory.Delete(selected, true);
            }
            catch (Exception error) when (selectedFileReadFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", selectedFileReadFailure, error);
            }
        }
    }

    private static void OtherAccountRoot(Action<bool, string> check, SecurityIdentifier other,
        string name, SecureString password)
    {
        var previousTemp = Environment.GetEnvironmentVariable("TEMP", EnvironmentVariableTarget.Process);
        var previousTmp = Environment.GetEnvironmentVariable("TMP", EnvironmentVariableTarget.Process);
        var sharedTemp = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "RooIndustriesPublicationTemp-" + Guid.NewGuid().ToString("N"));
        var controls = Path.Combine(sharedTemp,
            "roo-industries-file-controls-" + Guid.NewGuid().ToString("N"));
        Exception? otherAccountRootFailure = null;
        try
        {
            Environment.SetEnvironmentVariable("TEMP", sharedTemp, EnvironmentVariableTarget.Process);
            Environment.SetEnvironmentVariable("TMP", sharedTemp, EnvironmentVariableTarget.Process);
            var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
            using (var identity = WindowsIdentity.GetCurrent())
            {
                var owner = identity.User ?? throw new InvalidOperationException("The fixture owner is unavailable.");
                var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
                var sharedAcl = new DirectorySecurity();
                sharedAcl.SetAccessRuleProtection(true, false);
                sharedAcl.SetOwner(owner);
                foreach (var sid in new[] { owner, admins, system })
                    sharedAcl.AddAccessRule(new(sid, FileSystemRights.FullControl, inherit,
                        PropagationFlags.None, AccessControlType.Allow));
                sharedAcl.AddAccessRule(new(other, FileSystemRights.Traverse | FileSystemRights.ReadAttributes,
                    InheritanceFlags.None, PropagationFlags.None, AccessControlType.Allow));
                new DirectoryInfo(sharedTemp).Create(sharedAcl);
                var controlsAcl = new DirectorySecurity();
                controlsAcl.SetAccessRuleProtection(true, false);
                controlsAcl.SetOwner(owner);
                foreach (var sid in new[] { owner, admins, system })
                    controlsAcl.AddAccessRule(new(sid, FileSystemRights.FullControl, inherit,
                        PropagationFlags.None, AccessControlType.Allow));
                controlsAcl.AddAccessRule(new(other, FileSystemRights.Modify, inherit,
                    PropagationFlags.None, AccessControlType.Allow));
                new DirectoryInfo(controls).Create(controlsAcl);
            }
            string root;
            string file;
            using (var token = Logon(name, password))
            {
                var fixture = WindowsIdentity.RunImpersonated(token, () =>
                {
                    var path = CreatePerUserRoot(controls, other);
                    var owner = new DirectoryInfo(path).GetAccessControl()
                        .GetOwner(typeof(SecurityIdentifier)) as SecurityIdentifier
                        ?? throw new InvalidOperationException("The disposable account fixture has no owner.");
                    return (Path: path, Owner: owner);
                });
                root = fixture.Path;
                check(fixture.Owner == other, "The per-user rules fixture is owned by its disposable account");
                if (fixture.Owner != other)
                    throw new InvalidOperationException("The disposable account does not own its rules fixture.");
                file = Path.Combine(root, "game.cfg");
                WindowsIdentity.RunImpersonated(token, () =>
                {
                    File.WriteAllText(file, "");
                    Publication.Record(root, other);
                });
            }
            const string reason = "is recorded for another Windows account";
            string snapshot;
            try { FileAccessControl.Read(new("file-acl", "fixture:" + file, "permissions")); snapshot = "read"; }
            catch (Exception error) { snapshot = error.Message; }
            check(snapshot.Contains(reason) && snapshot.Contains(other.Value),
                "A permission snapshot inside another account's recorded folder is refused and names that account: " + FormatOutcome(snapshot));

            var downloads = Path.Combine(root, "downloads");
            var address = new ControlAddress("download-blocker", "fixture:" + downloads, "blocked");
            string[] Listing() => Directory.GetFileSystemEntries(root).Order().ToArray();
            var before = Listing();
            var acl = new DirectoryInfo(root).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All);
            string blocked;
            var unwritten = false;
            try { DownloadBlocker.Write(DownloadBlocker.Read(address), ControlValues.From(true)); blocked = "written"; }
            catch (Exception error) { blocked = error.Message; unwritten = error.Data[ControlExecution.Unwritten] is true; }
            check(blocked.Contains(reason) && blocked.Contains(other.Value) && unwritten && !Directory.Exists(downloads) && Listing().SequenceEqual(before)
                && new DirectoryInfo(root).GetAccessControl().GetSecurityDescriptorSddlForm(AccessControlSections.All) == acl,
                "A download blocker inside another account's recorded folder is refused as nothing written, names that account and changes nothing: "
                + FormatOutcome(blocked) + (unwritten ? "" : " (not marked nothing written)"));
        }
        catch (Exception error)
        {
            otherAccountRootFailure = error;
            throw;
        }
        finally
        {
            try
            {
                try { if (Directory.Exists(sharedTemp)) Directory.Delete(sharedTemp, true); }
                finally
                {
                    Environment.SetEnvironmentVariable("TEMP", previousTemp, EnvironmentVariableTarget.Process);
                    Environment.SetEnvironmentVariable("TMP", previousTmp, EnvironmentVariableTarget.Process);
                }
            }
            catch (Exception error) when (otherAccountRootFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", otherAccountRootFailure, error);
            }
        }
    }

    private static string CreatePerUserRoot(string parent, SecurityIdentifier owner)
    {
        var path = Path.Combine(parent, "squat-" + Guid.NewGuid().ToString("N"));
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(owner);
        var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        foreach (var sid in new[]
        {
            owner,
            new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
            new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null)
        })
            acl.AddAccessRule(new(sid, FileSystemRights.FullControl, inherit,
                PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(path).Create(acl);
        return path;
    }

    internal static string CreateControlFolder(SecurityIdentifier owner, SecurityIdentifier squatter)
    {
        var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "RooIndustriesPublicationSquat-" + Guid.NewGuid().ToString("N"));
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(owner);
        var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        acl.AddAccessRule(new(owner, FileSystemRights.FullControl, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(squatter, FileSystemRights.Modify, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
            FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(path).Create(acl);
        return path;
    }

    internal static string CreateRuntimeCopy(
        string control, SecurityIdentifier owner, SecurityIdentifier squatter)
    {
        var source = AppContext.BaseDirectory;
        var path = Path.Combine(control, "app");
        var acl = new DirectorySecurity();
        acl.SetAccessRuleProtection(true, false);
        acl.SetOwner(owner);
        var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        acl.AddAccessRule(new(owner, FileSystemRights.FullControl, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(squatter, FileSystemRights.ReadAndExecute, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
            FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        acl.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        new DirectoryInfo(path).Create(acl);
        foreach (var directory in Directory.EnumerateDirectories(source, "*", SearchOption.AllDirectories))
            Directory.CreateDirectory(Path.Combine(path, Path.GetRelativePath(source, directory)));
        foreach (var file in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
        {
            var target = Path.Combine(path, Path.GetRelativePath(source, file));
            File.Copy(file, target);
        }
        return path;
    }

    internal static void CreateAccount(string name, SecureString password)
    {
        var namePointer = Marshal.StringToHGlobalUni(name);
        var passwordPointer = Marshal.SecureStringToGlobalAllocUnicode(password);
        try
        {
            var user = new UserInfo1
            {
                Name = namePointer,
                Password = passwordPointer,
                Privilege = 1,
                Flags = 0x201
            };
            var status = NetUserAdd(null, 1, ref user, out _);
            if (status != 0) throw new Win32Exception(status);
        }
        finally
        {
            Marshal.FreeHGlobal(namePointer);
            Marshal.ZeroFreeGlobalAllocUnicode(passwordPointer);
        }
    }

    internal static SafeAccessTokenHandle Logon(string name, SecureString password,
        SecurityIdentifier? logonSid = null)
    {
        var passwordPointer = Marshal.SecureStringToGlobalAllocUnicode(password);
        try
        {
            if (logonSid is not null) return LogonWithSid(name, passwordPointer, logonSid);
            if (LogonUser(name, Environment.MachineName, passwordPointer, 2, 0, out var token)) return token;
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally { Marshal.ZeroFreeGlobalAllocUnicode(passwordPointer); }
    }

    private static SafeAccessTokenHandle LogonWithSid(string name, IntPtr password, SecurityIdentifier logonSid)
    {
        var logon = IntPtr.Zero;
        var local = IntPtr.Zero;
        var groups = IntPtr.Zero;
        SafeAccessTokenHandle? token = null;
        try
        {
            logon = PerRunAdmin.AllocateSidBuffer(logonSid);
            local = PerRunAdmin.AllocateSidBuffer(new SecurityIdentifier(WellKnownSidType.LocalSid, null));
            var offset = Marshal.OffsetOf<PublicationAppLaunch.TokenGroupsHeader>(
                nameof(PublicationAppLaunch.TokenGroupsHeader.First)).ToInt32();
            var size = Marshal.SizeOf<GroupInfo>();
            groups = Marshal.AllocHGlobal(offset + size * 2);
            Marshal.WriteInt32(groups, 2);
            Marshal.StructureToPtr(new GroupInfo { Sid = logon, Attributes = 0xC0000007 },
                IntPtr.Add(groups, offset), false);
            Marshal.StructureToPtr(new GroupInfo { Sid = local, Attributes = 0x7 },
                IntPtr.Add(groups, offset + size), false);
            using (new PrivilegeScope("Log on the per-run admin", "SeTcbPrivilege"))
            {
                if (!LogonUserExExW(name, Environment.MachineName, password, 2, 0, groups, out token,
                    IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "LogonUserExExW failed.");
            }
            return token;
        }
        catch
        {
            token?.Dispose();
            throw;
        }
        finally
        {
            Marshal.FreeHGlobal(groups);
            Marshal.FreeHGlobal(local);
            Marshal.FreeHGlobal(logon);
        }
    }

    internal static SecureString RandomPassword()
    {
        const string alphabet = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#$%";
        var random = RandomNumberGenerator.GetBytes(32);
        var password = new SecureString();
        password.AppendChar('A');
        password.AppendChar('a');
        password.AppendChar('2');
        password.AppendChar('!');
        foreach (var value in random) password.AppendChar(alphabet[value % alphabet.Length]);
        CryptographicOperations.ZeroMemory(random);
        password.MakeReadOnly();
        return password;
    }

    internal static void AddToGroup(SecurityIdentifier sid, WellKnownSidType groupType)
    {
        var groupSid = new SecurityIdentifier(groupType, null);
        var translated = ((NTAccount)groupSid.Translate(typeof(NTAccount))).Value;
        var group = translated[(translated.LastIndexOf('\\') + 1)..];
        var bytes = new byte[sid.BinaryLength];
        sid.GetBinaryForm(bytes, 0);
        var pointer = Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes, 0, pointer, bytes.Length);
        try
        {
            var member = new LocalGroupMembersInfo0 { Sid = pointer };
            var status = NetLocalGroupAddMembers(null, group, 0, ref member, 1);
            if (status != 0 && status != 1378) throw new Win32Exception(status);
        }
        finally { Marshal.FreeHGlobal(pointer); }
    }

    internal static (string Executable, string Arguments, string CommandLine) ValidationCommand(string runtime,
        params string[] childArguments)
    {
        var host = Environment.ProcessPath ??
            throw new InvalidOperationException("The validation executable is unknown.");
        var dotnetHost = Path.GetFileNameWithoutExtension(host).Equals("dotnet", StringComparison.OrdinalIgnoreCase);
        var executable = dotnetHost ? host : Path.Combine(runtime, Path.GetFileName(host));
        var arguments = new List<string>();
        if (dotnetHost)
            arguments.Add(Path.Combine(runtime, Path.GetFileName(Assembly.GetEntryAssembly()!.Location)));
        arguments.AddRange(childArguments);
        var argumentText = string.Join(" ", arguments.Select(Quote));
        var commandLine = string.Join(" ", new[] { executable }.Concat(arguments).Select(Quote));
        if (commandLine.Length >= 32767)
            throw new InvalidOperationException("The validation command exceeds its process limit.");
        return (executable, argumentText, commandLine);
    }

    private static string Quote(string value)
    {
        var result = new StringBuilder("\"");
        var slashes = 0;
        foreach (var character in value)
        {
            if (character == '\\') { slashes++; continue; }
            if (character == '"')
            {
                result.Append('\\', slashes * 2 + 1).Append('"');
                slashes = 0;
                continue;
            }
            result.Append('\\', slashes).Append(character);
            slashes = 0;
        }
        result.Append('\\', slashes * 2).Append('"');
        return result.ToString();
    }

    private static SafeWaitHandle? HoldMutex(string name, SecurityIdentifier sid)
    {
        var descriptor = Descriptor("D:(A;;GA;;;" + sid.Value + ")");
        try
        {
            var attributes = new NativeSecurityAttributes
            {
                Length = Marshal.SizeOf<NativeSecurityAttributes>(),
                Descriptor = descriptor
            };
            var mutex = CreateMutexEx(ref attributes, name, 0, 0x100001);
            if (mutex.IsInvalid) { mutex.Dispose(); return null; }
            var wait = WaitForSingleObject(mutex.DangerousGetHandle(), 0);
            if (wait != 0 && wait != 0x80) { mutex.Dispose(); return null; }
            return mutex;
        }
        finally { LocalFree(descriptor); }
    }

    private static SquatNamespaceHandle? HoldPrivateNamespace(
        string marker, SecurityIdentifier owner, SecurityIdentifier squatter, out SafeWaitHandle? mutex, out int error)
    {
        mutex = null;
        error = 0;
        var alias = PrivateAlias(marker, owner);
        var sidBytes = new byte[owner.BinaryLength];
        owner.GetBinaryForm(sidBytes, 0);
        var boundary = CreateBoundaryDescriptor(alias, 0);
        if (boundary == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        Exception? holdPrivateNamespaceFailure = null;
        try
        {
            if (!AddSIDToBoundaryDescriptor(ref boundary, sidBytes))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            var descriptor = Descriptor("D:(A;;GA;;;" + squatter.Value + ")");
            SquatNamespaceHandle space;
            try
            {
                var attributes = new NativeSecurityAttributes
                {
                    Length = Marshal.SizeOf<NativeSecurityAttributes>(),
                    Descriptor = descriptor
                };
                space = CreatePrivateNamespace(ref attributes, boundary, alias);
                error = Marshal.GetLastWin32Error();
            }
            finally { LocalFree(descriptor); }
            if (!space.IsInvalid) error = 0;
            else
            {
                space.Dispose();
                if (error != 183) return null;
                space = OpenPrivateNamespace(boundary, alias);
                error = Marshal.GetLastWin32Error();
                if (space.IsInvalid) return DisposeAndReturn(space);
                error = 0;
            }
            try
            {
                mutex = HoldMutex(alias + @"\Save", squatter);
                return mutex == null ? DisposeAndReturn(space) : space;
            }
            catch
            {
                space.Dispose();
                throw;
            }
        }
        catch (Exception caught)
        {
            holdPrivateNamespaceFailure = caught;
            throw;
        }
        finally
        {
            try
            {
                DeleteBoundaryDescriptor(boundary);
            }
            catch (Exception caught) when (holdPrivateNamespaceFailure is not null)
            {
                throw new AggregateException("The publication access checks failed and their cleanup was not complete.", holdPrivateNamespaceFailure, caught);
            }
        }
    }

    private static SquatNamespaceHandle? DisposeAndReturn(SquatNamespaceHandle space)
    {
        space.Dispose();
        return null;
    }

    private static string OldMutexName(string marker)
    {
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(marker));
        return @"Global\RooIndustriesGovernorSecure-" + BitConverter.ToString(hash, 0, 16).Replace("-", "");
    }

    private static string PrivateAlias(string marker, SecurityIdentifier sid)
    {
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(marker + "|" + sid.Value));
        return "RooIndustriesPublication-" + BitConverter.ToString(hash, 0, 16).Replace("-", "");
    }

    private static IntPtr Descriptor(string sddl)
    {
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var descriptor, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return descriptor;
    }

    internal static string? ProfilePath(SecurityIdentifier sid)
    {
        using var key = Registry.LocalMachine.OpenSubKey(
            @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\" + sid.Value);
        var profile = key?.GetValue("ProfileImagePath") as string;
        return string.IsNullOrWhiteSpace(profile) ? null : Environment.ExpandEnvironmentVariables(profile);
    }

    internal static bool ProfileLoaded(SecurityIdentifier sid)
    {
        using var hive = Registry.Users.OpenSubKey(sid.Value);
        return hive != null;
    }

    internal static bool UserExists(string name)
    {
        var status = NetUserGetInfo(null, name, 0, out var buffer);
        if (status == 2221) return false;
        if (status != 0) throw new Win32Exception(status);
        NetApiBufferFree(buffer);
        return true;
    }

    private sealed record SquatReady(bool Standard, bool DifferentUser, bool GlobalHeld, bool PrivateHeld, int NamespaceError);

    private sealed class SquatProcess(SafeProcessHandle handle) : IDisposable
    {
        public void WaitFor(string readyPath)
        {
            var clock = Stopwatch.StartNew();
            while (!File.Exists(readyPath))
            {
                if (WaitForSingleObject(handle.DangerousGetHandle(), 250) == 0)
                {
                    if (File.Exists(readyPath)) return;
                    GetExitCodeProcess(handle.DangerousGetHandle(), out var code);
                    throw new InvalidOperationException(
                        "The disposable account's process exited with 0x" + code.ToString("X") +
                        " before the squat.");
                }
                if (clock.ElapsedMilliseconds > RooIndustriesJobChild.ChildDeadline)
                    throw new TimeoutException("The disposable account's process was still running at " + RooIndustriesJobChild.ChildDeadline / 1000 + " s without the mutex squat (ready file missing: " + readyPath + ").");

            }
        }

        public bool Alive => WaitForSingleObject(handle.DangerousGetHandle(), 0) == 0x102;

        public uint Exited(TimeSpan timeout)
        {
            if (WaitForSingleObject(handle.DangerousGetHandle(), (uint)timeout.TotalMilliseconds) != 0) return uint.MaxValue;
            GetExitCodeProcess(handle.DangerousGetHandle(), out var code);
            return code;
        }

        public void Stop()
        {
            var value = handle.DangerousGetHandle();
            if (WaitForSingleObject(value, 0) == 0x102)
            {
                TerminateProcess(value, 1);
                if (WaitForSingleObject(value, 10000) != 0)
                    throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }

        public void Dispose()
        {
            try { Stop(); }
            finally { handle.Dispose(); }
        }
    }

    private sealed class SquatNamespaceHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        public SquatNamespaceHandle() : base(true) { }
        protected override bool ReleaseHandle() => ClosePrivateNamespace(handle, 0);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct UserInfo1
    {
        internal IntPtr Name;
        internal IntPtr Password;
        internal uint PasswordAge;
        internal uint Privilege;
        internal IntPtr HomeDirectory;
        internal IntPtr Comment;
        internal uint Flags;
        internal IntPtr ScriptPath;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LocalGroupMembersInfo0 { internal IntPtr Sid; }

    [StructLayout(LayoutKind.Sequential)]
    internal struct NativeSecurityAttributes
    {
        internal int Length;
        internal IntPtr Descriptor;
        internal int Inherit;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct StartupInfo
    {
        internal uint Size;
        internal IntPtr Reserved;
        internal IntPtr Desktop;
        internal IntPtr Title;
        internal uint X;
        internal uint Y;
        internal uint XSize;
        internal uint YSize;
        internal uint XCountChars;
        internal uint YCountChars;
        internal uint FillAttribute;
        internal uint Flags;
        internal ushort ShowWindow;
        internal ushort Reserved2Length;
        internal IntPtr Reserved2;
        internal IntPtr StdInput;
        internal IntPtr StdOutput;
        internal IntPtr StdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ProcessInformation
    {
        internal IntPtr Process;
        internal IntPtr Thread;
        internal uint ProcessId;
        internal uint ThreadId;
    }

    internal static void RemoveFixture(string path, List<string> failures, string label)
    {
        try
        {
            if (Directory.Exists(path)) Directory.Delete(path, true);
            if (Directory.Exists(path)) failures.Add(label);
        }
        catch { failures.Add(label); }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct GroupInfo { internal IntPtr Sid; internal uint Attributes; }

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int NetUserAdd(string? server, int level, ref UserInfo1 user, out uint parameterError);

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    internal static extern int NetUserDel(string? server, string user);

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int NetUserGetInfo(string? server, string user, int level, out IntPtr buffer);

    [DllImport("netapi32.dll")]
    private static extern int NetApiBufferFree(IntPtr buffer);

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int NetLocalGroupAddMembers(string? server, string group, int level,
        ref LocalGroupMembersInfo0 members, uint count);

    [DllImport("advapi32.dll", EntryPoint = "LogonUserW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool LogonUser(string user, string domain, IntPtr password,
        int logonType, int provider, out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", EntryPoint = "LogonUserExExW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LogonUserExExW(string userName, string? domain, IntPtr passwordPtr,
        uint logonType, uint logonProvider, IntPtr tokenGroups, out SafeAccessTokenHandle token,
        IntPtr logonSid, IntPtr profileBuffer, IntPtr profileLength, IntPtr quotaLimits);

    [DllImport("userenv.dll", EntryPoint = "DeleteProfileW", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern bool DeleteProfile(string sid, string profilePath, string? computerName);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl,
        uint revision, out IntPtr descriptor, IntPtr size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeWaitHandle CreateMutexEx(ref NativeSecurityAttributes attributes,
        string name, uint flags, uint access);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateBoundaryDescriptor(string name, uint flags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AddSIDToBoundaryDescriptor(ref IntPtr boundary, byte[] sid);

    [DllImport("kernel32.dll")]
    private static extern void DeleteBoundaryDescriptor(IntPtr boundary);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SquatNamespaceHandle CreatePrivateNamespace(
        ref NativeSecurityAttributes attributes, IntPtr boundary, string alias);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SquatNamespaceHandle OpenPrivateNamespace(IntPtr boundary, string alias);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ClosePrivateNamespace(IntPtr space, uint flags);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool GetExitCodeProcess(IntPtr process, out uint code);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool TerminateProcess(IntPtr process, uint exitCode);

    [DllImport("kernel32.dll")]
    internal static extern IntPtr LocalFree(IntPtr memory);
}
