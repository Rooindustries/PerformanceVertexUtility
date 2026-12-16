using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;

internal sealed class PerRunAdmin : IDisposable
{
    private static readonly string Records = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "RooIndustriesValidationAdmins");
    private static readonly Regex RecordName = new("^RooValAdmin[0-9a-f]{8}$");
    private static readonly string WindowMarker = Path.Combine(Records, "window-access");

    private readonly string record;
    private readonly FileStream hold;
    private SecurityIdentifier? sid;

    private PerRunAdmin(string name, string record, FileStream hold, SecureString password)
    {
        Name = name;
        this.record = record;
        this.hold = hold;
        Password = password;
    }

    internal string Name { get; }
    internal SecureString Password { get; }
    internal SecurityIdentifier Sid => sid ?? throw new InvalidOperationException("The per-run admin SID is unknown.");

    internal static PerRunAdmin Create()
    {
        OpenRecords();
        var name = "RooValAdmin" + RandomNumberGenerator.GetHexString(8, true);
        var record = Path.Combine(Records, name);
        var hold = new FileStream(record, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        var password = PublicationAccessChecks.RandomPassword();
        try { PublicationAccessChecks.CreateAccount(name, password); }
        catch (Exception error)
        {
            password.Dispose();
            var status = error is Win32Exception win32 ? win32.NativeErrorCode.ToString() : Describe(error);
            var refused = new InvalidOperationException(
                "NetUserAdd refused the per-run admin account with status " + status + ", so no account was removed.",
                error);
            try
            {
                hold.Dispose();
                File.Delete(record);
            }
            catch (Exception cleanup) { throw new AggregateException(refused, cleanup); }
            throw refused;
        }
        var admin = new PerRunAdmin(name, record, hold, password);
        try
        {
            admin.sid = (SecurityIdentifier)new NTAccount(Environment.MachineName, name)
                .Translate(typeof(SecurityIdentifier));
            hold.Write(Encoding.ASCII.GetBytes(admin.sid.Value));
            hold.Flush(true);
            PublicationAccessChecks.AddToGroup(admin.sid, WellKnownSidType.BuiltinAdministratorsSid);
            return admin;
        }
        catch (Exception error)
        {
            try { admin.Dispose(); }
            catch (Exception cleanup) { throw new AggregateException(error, cleanup); }
            throw;
        }
    }

    public void Dispose()
    {
        var failures = new List<string>();
        if (sid is not null) Step(failures, "profile", () => DeleteProfile(sid));
        Step(failures, "account", () => DeleteAccount(Name));
        hold.Dispose();
        if (failures.Count == 0) Step(failures, "record", () => File.Delete(record));
        Password.Dispose();
        if (failures.Count != 0)
            throw new InvalidOperationException("The per-run admin cleanup left: " + string.Join(", ", failures) + ".");
    }

    internal static void MarkWindowAccess(SecurityIdentifier logonSid, uint session)
    {
        OpenRecords();
        var temporary = WindowMarker + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllBytes(temporary, Encoding.ASCII.GetBytes(logonSid.Value + " " + session));
            try { File.Move(temporary, WindowMarker); }
            catch (IOException error) when (File.Exists(WindowMarker))
            {
                throw new InvalidOperationException("A window access marker from an earlier run is still present.", error);
            }
        }
        catch (Exception error)
        {
            try { File.Delete(temporary); }
            catch (Exception cleanup) { throw new AggregateException(error, cleanup); }
            throw;
        }
    }

    internal static void ClearWindowAccess() => File.Delete(WindowMarker);

    internal static void Sweep()
    {
        var directory = new DirectoryInfo(Records);
        if (!directory.Exists) return;
        if (!Trusted(directory)) throw Untrusted();
        var failures = new List<string>();
        var saved = new List<(string Path, SecurityIdentifier Sid)>();
        foreach (var file in directory.EnumerateFiles().Where(file => RecordName.IsMatch(file.Name)))
        {
            Step(failures, "record read", () =>
            {
                string text;
                try
                {
                    using var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.None);
                    text = new StreamReader(stream).ReadToEnd().Trim();
                }
                catch (IOException error) when ((error.HResult & 0xFFFF) == 32)
                {
                    Console.WriteLine("KEPT a per-run admin record that a running harness still holds");
                    return;
                }
                try { saved.Add((file.FullName, new SecurityIdentifier(text))); }
                catch (ArgumentException) { Console.WriteLine("KEPT a per-run admin record with no saved SID"); }
            });
        }
        foreach (var (path, owner) in saved)
        {
            var name = Path.GetFileName(path);
            var left = new List<string>();
            SecurityIdentifier? live = null;
            if (!Step(left, "stale account lookup", () => live = LiveSid(name)))
            {
                failures.AddRange(left);
                continue;
            }
            if (live is not null && live != owner)
            {
                Console.WriteLine("KEPT a per-run admin record whose account name now has another SID");
                continue;
            }
            Step(left, "stale profile", () => DeleteProfile(owner));
            if (live is not null) Step(left, "stale account", () => DeleteAccount(name));
            if (left.Count == 0) Step(left, "stale record", () => File.Delete(path));
            failures.AddRange(left);
        }
        if (File.Exists(WindowMarker))
        {
            Step(failures, "marked window access", () =>
            {
                var marked = File.ReadAllText(WindowMarker).Split(' ');
                if (marked.Length != 2 || !uint.TryParse(marked[1], out var session))
                    throw new InvalidOperationException("The window access marker is damaged.");
                var ended = false;
                if (session == PublicationAppLaunch.CurrentSession())
                    PublicationAppLaunch.RemoveWindowAces(new SecurityIdentifier(marked[0]));
                else if (SessionExists(session))
                    throw new InvalidOperationException("Window access is marked by a run in another session that " +
                        "still exists; only one harness run per machine is supported.");
                else ended = true;
                File.Delete(WindowMarker);
                if (ended) Console.WriteLine("REMOVED a window access marker whose session has ended");
            });
        }
        if (failures.Count == 0 && !directory.EnumerateFileSystemInfos().Any())
            Step(failures, "record folder", () => directory.Delete(false));
        if (failures.Count != 0)
            throw new InvalidOperationException("The per-run admin sweep left: " + string.Join(", ", failures) + ".");
    }

    internal static void DeleteProfile(SecurityIdentifier owner)
    {
        var profile = PublicationAccessChecks.ProfilePath(owner);
        if (profile is null) return;
        var unloading = Stopwatch.StartNew();
        while (PublicationAccessChecks.ProfileLoaded(owner) && unloading.Elapsed < TimeSpan.FromSeconds(90))
            Thread.Sleep(500);
        if (!PublicationAccessChecks.DeleteProfile(owner.Value, profile, null))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "DeleteProfileW failed.");
        if (PublicationAccessChecks.ProfilePath(owner) != null || Directory.Exists(profile))
            throw new InvalidOperationException("The profile is still present after DeleteProfileW.");
    }

    internal static string Describe(Exception error) => error switch
    {
        AggregateException all => string.Join("; ", all.InnerExceptions.Select(Describe)),
        Win32Exception win32 => win32.Message + " (Win32 " + win32.NativeErrorCode + ")",
        InvalidOperationException or TimeoutException => error.Message,
        _ => error.GetType().Name + " 0x" + error.HResult.ToString("X8"),
    };

    internal static bool Step(List<string> failures, string name, Action action)
    {
        try
        {
            action();
            return true;
        }
        catch (Exception error)
        {
            failures.Add(name + " (" + Describe(error) + ")");
            return false;
        }
    }

    private static SecurityIdentifier? LiveSid(string name) => PublicationAccessChecks.UserExists(name)
        ? (SecurityIdentifier)new NTAccount(Environment.MachineName, name).Translate(typeof(SecurityIdentifier))
        : null;

    private static bool SessionExists(uint session)
    {
        IntPtr sessions = IntPtr.Zero;
        try
        {
            if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out sessions, out var count))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "WTSEnumerateSessionsW failed.");
            var size = Marshal.SizeOf<WtsSessionInfo>();
            for (var index = 0; index < count; index++)
                if (Marshal.PtrToStructure<WtsSessionInfo>(IntPtr.Add(sessions, checked(index * size))).SessionId ==
                    session)
                    return true;
            return false;
        }
        finally
        {
            if (sessions != IntPtr.Zero) WTSFreeMemory(sessions);
        }
    }

    private static void DeleteAccount(string name)
    {
        var status = PublicationAccessChecks.NetUserDel(null, name);
        if (status != 0 && status != 2221) throw new Win32Exception(status, "NetUserDel failed.");
        if (PublicationAccessChecks.UserExists(name))
            throw new InvalidOperationException("The account still exists after NetUserDel.");
    }

    private static void OpenRecords()
    {
        var directory = new DirectoryInfo(Records);
        if (!directory.Exists)
        {
            var security = new DirectorySecurity();
            security.SetAccessRuleProtection(true, false);
            security.SetOwner(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
            foreach (var type in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid })
                security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(type, null),
                    FileSystemRights.FullControl, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                    PropagationFlags.None, AccessControlType.Allow));
            directory.Create(security);
            directory.Refresh();
        }
        if (!Trusted(directory)) throw Untrusted();
    }

    private static bool Trusted(DirectoryInfo directory)
    {
        if ((directory.Attributes & FileAttributes.ReparsePoint) != 0) return false;
        var security = directory.GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access);
        return Machine(security.GetOwner(typeof(SecurityIdentifier))) && security.AreAccessRulesProtected &&
            security.GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>()
                .All(rule => Machine(rule.IdentityReference));
    }

    private static bool Machine(IdentityReference? identity) => identity is SecurityIdentifier value &&
        (value.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
            value.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid));

    private static InvalidOperationException Untrusted() => new("The per-run admin record folder is not a plain " +
        "folder that only SYSTEM and Administrators own and control, so nothing was read or removed.");

    internal static IntPtr AllocateSidBuffer(SecurityIdentifier sid)
    {
        var bytes = new byte[sid.BinaryLength];
        sid.GetBinaryForm(bytes, 0);
        var buffer = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, buffer, bytes.Length);
            return buffer;
        }
        catch
        {
            Marshal.FreeHGlobal(buffer);
            throw;
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WtsSessionInfo
    {
        internal uint SessionId;
        internal IntPtr WinStationName;
        internal int State;
    }

    [DllImport("wtsapi32.dll", EntryPoint = "WTSEnumerateSessionsW", CharSet = CharSet.Unicode,
        ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSEnumerateSessionsW(IntPtr server, uint reserved, uint version,
        out IntPtr sessions, out int count);

    [DllImport("wtsapi32.dll", EntryPoint = "WTSFreeMemory", ExactSpelling = true)]
    private static extern void WTSFreeMemory(IntPtr memory);
}
