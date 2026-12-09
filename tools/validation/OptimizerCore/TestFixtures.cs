using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class TestFixtures
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern int RegCreateKeyEx(SafeRegistryHandle key, string subKey, int reserved, string? className, int options, int access, IntPtr security, out IntPtr result, out int disposition);

    public static void CreateKeys(RegistryKey hive, string path, List<string> created, Action<string>? beforeCreate = null)
    {
        var prefix = "";
        foreach (var part in path.Split('\\'))
        {
            prefix = prefix.Length == 0 ? part : prefix + "\\" + part;
            beforeCreate?.Invoke(prefix);
            var status = RegCreateKeyEx(hive.Handle, prefix, 0, null, 0, 0x20019 | (int)hive.View, IntPtr.Zero, out var handle, out var disposition);
            if (status != 0) throw new Win32Exception(status);
            new SafeRegistryHandle(handle, true).Dispose();
            if (disposition == 1) created.Add(prefix);
        }
    }

    public static string InheritingRoot(string label)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-" + label + "-" + Guid.NewGuid().ToString("N"));
        var directory = Directory.CreateDirectory(root);
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(true, false);
        foreach (var sid in new[] { new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null), WindowsIdentity.GetCurrent().User! })
            security.AddAccessRule(new FileSystemAccessRule(sid, FileSystemRights.FullControl, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        directory.SetAccessControl(security);
        return root;
    }

    public static DirectoryInfo ScriptFolder(string prefix)
    {
        if (!PolicyRootSecurity.Elevated()) return Directory.CreateTempSubdirectory(prefix);
        var shared = RooIndustries.Optimizer.RuntimeEnvironment.SharedTempFolder;
        if (!PolicyRootSecurity.SharedFolder(shared)) throw new UnauthorizedAccessException(shared + " is not an administrator-only folder, so the elevated check does not write scripts there.");
        var security = new DirectorySecurity();
        security.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
        var folder = new DirectoryInfo(Path.Combine(shared, prefix + Guid.NewGuid().ToString("N")));
        folder.Create(security);
        return folder;
    }

    public static void RequireScript(string path)
    {
        if (!PolicyRootSecurity.Elevated()) return;
        var shared = Path.GetFullPath(RooIndustries.Optimizer.RuntimeEnvironment.SharedTempFolder);
        var trusted = PolicyRootSecurity.SharedFolder(shared);
        var entry = Path.GetFullPath(path);
        for (var directory = false; trusted && !string.Equals(entry, shared, StringComparison.OrdinalIgnoreCase); entry = Path.GetDirectoryName(entry)!, directory = true)
        {
            try { trusted = Path.GetDirectoryName(entry) is not null && PolicyRootSecurity.AdministratorOnlyEntry(entry, directory); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException) { trusted = false; }
        }
        if (!trusted) throw new UnauthorizedAccessException("An elevated check runs only scripts the signed-in account cannot change, and " + path + " is not in an administrator-only folder.");
    }
}

sealed class OwnedRegistryKey : IDisposable
{
    private readonly RegistryKey hive;
    private readonly string path;
    private readonly List<string> created = [];

    private OwnedRegistryKey(RegistryKey hive, string path) { this.hive = hive; this.path = path; }

    public static OwnedRegistryKey Create(RegistryKey hive, string path)
    {
        var owned = new OwnedRegistryKey(hive, path);
        try { TestFixtures.CreateKeys(hive, path, owned.created); }
        catch { owned.Dispose(); throw; }
        if (owned.created.LastOrDefault() != path) { owned.Dispose(); throw new InvalidDataException("The fixture registry key already exists; it will not be reused: " + path); }
        return owned;
    }

    public void Dispose()
    {
        for (var index = created.Count - 1; index >= 0; index--)
        {
            if (created[index] == path) { hive.DeleteSubKeyTree(path, false); continue; }
            using (var key = hive.OpenSubKey(created[index]))
                if (key is not null && (key.SubKeyCount != 0 || key.ValueCount != 0)) break;
            hive.DeleteSubKey(created[index], false);
        }
        created.Clear();
    }
}
