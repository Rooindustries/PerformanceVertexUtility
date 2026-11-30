using System.Security.AccessControl;
using System.Security.Principal;
using RooIndustries.Optimizer;

static class VolumeWriteChecks
{
    private sealed record Generation(int Number);

    public static void Run(Action<bool, string> check, string directory, string label, bool keepsPermissions)
    {
        Directory.CreateDirectory(directory);
        var path = Path.Combine(directory, "cs-state.json");
        OperationFiles.Write(path, new Generation(1));
        var created = File.GetCreationTimeUtc(path);
        Thread.Sleep(1100);
        OperationFiles.Write(path, new Generation(2));
        check(OperationFiles.Read<Generation>(path).Number == 2 && File.GetCreationTimeUtc(path) == created,
            label + ": the C# writer replaces a saved file and keeps its creation time");
        if (keepsPermissions)
            check(TakesFolderPermissions(directory), label + ": a C# rewrite takes its folder's permissions, not a per-file or its parent's");
        using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            OperationFiles.Write(path, new Generation(3));
        check(OperationFiles.Read<Generation>(path).Number == 3,
            label + ": a C# rewrite succeeds while a reader holds the file");
    }

    private static bool TakesFolderPermissions(string parent)
    {
        var folder = Directory.CreateDirectory(Path.Combine(parent, "cs-permissions"));
        var inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        var own = new DirectorySecurity();
        own.SetAccessRuleProtection(true, false);
        own.AddAccessRule(new(WindowsIdentity.GetCurrent().User!, FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
        own.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null), FileSystemRights.ReadAndExecute, inherit, PropagationFlags.None, AccessControlType.Allow));
        folder.SetAccessControl(own);
        var path = Path.Combine(folder.FullName, "cs-state.json");
        OperationFiles.Write(path, new Generation(1));
        var stale = new FileInfo(path).GetAccessControl();
        stale.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null), FileSystemRights.Read, AccessControlType.Allow));
        new FileInfo(path).SetAccessControl(stale);
        OperationFiles.Write(path, new Generation(2));
        File.WriteAllText(Path.Combine(folder.FullName, "reference.json"), "{}");
        File.WriteAllText(Path.Combine(parent, "reference.json"), "{}");
        var expected = Security(Path.Combine(folder.FullName, "reference.json"));
        return Security(path) == expected && expected != Security(Path.Combine(parent, "reference.json"));
    }

    private static string Security(string path)
    {
        var sections = AccessControlSections.Owner | AccessControlSections.Access;
        return new FileInfo(path).GetAccessControl().GetSecurityDescriptorSddlForm(sections);
    }
}
