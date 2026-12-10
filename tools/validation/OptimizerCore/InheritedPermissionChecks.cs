using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;
using RooIndustries.Optimizer;

static class InheritedPermissionChecks
{
    public static void Run(Action<bool, string> check)
    {
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        RoundTrip(check, "LocalAppData", local, explicitDefault: true, probe: false);
        RoundTrip(check, "ProgramData", Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), explicitDefault: false, probe: true);
        RoundTrip(check, "Program Files", Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), explicitDefault: false, probe: false);
        UnfilledRestoreFile(check);
        TrustedInstallerFile(check);
    }

    static CleanupAuthority Authority(string name) => new()
    {
        AppId = "fixture:" + name, ProviderIdentityHash = new string('F', 64), Owner = OperationOwner.Current(),
        ProviderQueryComplete = true, RegistrationPresent = false, RebootPending = false, RemoverRunning = false, RemovalResolved = true,
    };

    static string Operations(string root)
    {
        var operations = Path.Combine(root, "operations");
        var security = new DirectorySecurity();
        security.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;OW)(A;OICI;0x1200a9;;;" + WindowsIdentity.GetCurrent().User!.Value + ")");
        Directory.CreateDirectory(operations).SetAccessControl(security);
        return operations;
    }

    static void RoundTrip(Action<bool, string> check, string name, string location, bool explicitDefault, bool probe)
    {
        var root = TestFixtures.InheritingRoot("inherited-" + name.Replace(" ", "-").ToLowerInvariant());
        var parent = location;
        var own = Sddl(location);
        var inheritable = Regex.IsMatch(own, @"\(A;[A-Z]*OI") && Regex.IsMatch(own, @"\(A;[A-Z]*CI");
        if (!inheritable || (BitConverter.ToUInt16(Read(location), 2) & 0x400) == 0 || !string.Equals(Path.GetPathRoot(Path.GetFullPath(location)), Path.GetPathRoot(Path.GetFullPath(root)), StringComparison.OrdinalIgnoreCase))
        {
            parent = Path.Combine(root, "location");
            var mirror = new DirectorySecurity();
            mirror.SetSecurityDescriptorSddlForm("D:P" + (inheritable ? Aces(own, "ID") : Regex.Replace(Aces(own, "ID|OI|CI|IO"), @"\(([A-Z]+);;", "($1;OICI;")));
            Directory.CreateDirectory(parent).SetAccessControl(mirror);
        }
        var app = Path.Combine(parent, "RooIndustriesInheritedFixture-" + Guid.NewGuid().ToString("N"));
        var data = Path.Combine(app, "data");
        var file = Path.Combine(data, "settings.txt");
        var made = Path.Combine(app, "defaults.txt");
        var target = Path.Combine(root, "target");
        var authority = Authority("inherited-" + name);
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            var operations = Operations(root);
            Directory.CreateDirectory(data);
            File.WriteAllText(file, "inherited " + name);
            if (explicitDefault)
            {
                File.WriteAllText(made, "defaults " + name);
                SetDacl(made, "D:" + Aces(Sddl(location), "ID|OI|CI|IO"));
            }
            var inheritedOnly = new[] { app, data, file }.All(path => Regex.Matches(Sddl(path), @"\(A;[A-Z]*ID[A-Z]*;").Count > 0 && !Regex.IsMatch(Sddl(path), @"\((A|D);(?![A-Z]*ID)[A-Z]*;"));
            var madeShape = !explicitDefault || !Sddl(made).Contains("ID;", StringComparison.Ordinal) && !Sddl(made).Contains("D:P", StringComparison.Ordinal);
            check(inheritedOnly && madeShape, "The " + name + " fixture's folder and file carry only inherited permissions" + (explicitDefault ? " and its defaults file carries only the location's own entries, unprotected" : "") + (parent == location ? "" : ", in a folder carrying the location's entries") + ": " + Sddl(file));
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            var preview = engine.Preview(authority.AppId, authority.ProviderIdentityHash, [app], true);
            OperationFiles.Write(review, preview);
            var before = probe ? DataRootHarness.Standard("open-write", operations) : "";
#if GOVERNOR_TEST_HOOKS
            var during = "not run";
            var planted = "not run";
            var late = "not run";
            var scratch = "";
            Directory.CreateDirectory(target);
            File.WriteAllText(Path.Combine(target, "kept.txt"), "kept");
            if (probe) FileCleanupEngine.Verifying = path =>
            {
                if (during == "not run" && File.Exists(path)) during = DataRootHarness.Standard("open-write", operations);
                if (path == scratch && late == "not run") late = DataRootHarness.Standard("plant", path, "late.txt|late");
                if (scratch.Length == 0 && Directory.Exists(path))
                {
                    scratch = path;
                    planted = DataRootHarness.Standard("plant", path, "planted.txt|planted", @"sub\inner.txt|inner") + " " + DataRootHarness.Standard("junction-new", Path.Combine(path, "link"), target);
                }
            };
#endif
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var after = probe ? DataRootHarness.Standard("open-write", operations) : "";
            var gone = !Directory.Exists(app);
            var restored = engine.Restore(journal);
            var exact = preview.Files.Where(saved => !File.Exists(saved.Path) && !Directory.Exists(saved.Path) || !Read(saved.Path).SequenceEqual(saved.Security)).Select(saved => Path.GetFileName(saved.Path)).ToArray();
            var content = File.Exists(file) && File.ReadAllText(file) == "inherited " + name && (!explicitDefault || File.ReadAllText(made) == "defaults " + name);
            check(applied.Status == "applied" && gone && restored.Status == "restored" && exact.Length == 0 && content,
                "A reviewed cleanup of an app folder under " + name + (explicitDefault ? ", with a file made with the location's defaults," : "") + " whose entries inherit their permissions finishes, and Undo puts every entry back with the saved permissions byte for byte: applied " +
                applied.Status + ", gone " + gone + ", undo " + restored.Status + ", differ " + string.Join(", ", exact) + ", content " + content +
                ", reason " + string.Join("; ", applied.Entries.Select(entry => entry.Error).OfType<string>()) + ", undo reason " + string.Join(" | ", restored.Entries.Select(entry => entry.Error).OfType<string>()));
            if (probe)
            {
#if GOVERNOR_TEST_HOOKS
                check(Closed(during), "A standard account cannot open any file in operations for write while Apply checks a backup copy of a ProgramData app file: " + during);
                var left = Directory.GetFileSystemEntries(operations, "verify-*");
                var kept = Directory.GetFiles(target).Length == 1 && File.ReadAllText(Path.Combine(target, "kept.txt")) == "kept";
                check(planted.Contains("PLANTED", StringComparison.Ordinal) && planted.Contains("CONVERTED", StringComparison.Ordinal) && late.StartsWith("DENIED", StringComparison.Ordinal) && left.Length == 0 && kept && applied.Status == "applied",
                    "A file, a folder and a junction a standard account plants in a ProgramData folder's backup check copy are all removed, the junction's target is untouched, the copy is closed again after the compare and nothing is left in operations: planted " +
                    planted + ", after the compare " + late + ", left " + string.Join(", ", left.Select(Path.GetFileName)) + ", target kept " + kept + ", applied " + applied.Status);
#endif
                check(Closed(before), "A standard account cannot open any file in operations for write before Apply of a ProgramData app folder: " + before);
                check(Closed(after), "A standard account cannot open any file in operations for write after Apply of a ProgramData app folder: " + after);
            }
        }
        finally
        {
#if GOVERNOR_TEST_HOOKS
            FileCleanupEngine.Verifying = null;
#endif
            if (Directory.Exists(app)) Directory.Delete(app, true);
            Directory.Delete(root, true);
        }
        check(!Directory.Exists(app) && !Directory.Exists(root), "The " + name + " permissions fixture is removed");
    }

    static void UnfilledRestoreFile(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("unfilled-restore");
        var app = Path.Combine(root, "app");
        var file = Path.Combine(app, "settings.txt");
        var authority = Authority("unfilled-restore");
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            Directory.CreateDirectory(app);
            File.WriteAllText(file, "kept in the backup");
            var operations = Operations(root);
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [file], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var entry = applied.Entries.Single();
            entry.RestoreStagingPath = Path.Combine(app, ".roo-industries-restore-" + Guid.NewGuid().ToString("N"));
            File.WriteAllBytes(entry.RestoreStagingPath, []);
            OperationFiles.Write(journal, applied);
            var restored = engine.Restore(journal);
            var left = Directory.GetFiles(app, ".roo-industries-restore-*").Select(Path.GetFileName).ToArray();
            var back = File.Exists(file) && File.ReadAllText(file) == "kept in the backup";
            check(applied.Status == "applied" && restored.Status == "restored" && back && left.Length == 0,
                "Undo after a stop that left an empty restore file moves past it and puts the file back from its backup: applied " + applied.Status + ", undo " + restored.Status + ", back " + back +
                ", left " + string.Join(", ", left) + ", undo reason " + string.Join(" | ", restored.Entries.Select(item => item.Error).OfType<string>()));
        }
        finally { Directory.Delete(root, true); }
    }

    static void TrustedInstallerFile(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("trusted-installer-owner");
        var app = Path.Combine(root, "app");
        var file = Path.Combine(app, "owned.txt");
        var authority = Authority("trusted-installer-owner");
        var engine = new FileCleanupEngine(() => authority);
        try
        {
            Directory.CreateDirectory(app);
            File.WriteAllText(file, "owned by TrustedInstaller");
            using (PrivilegeScope.FilePolicy()) SetDacl(file, "O:S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464", 1);
            var saved = Read(file);
            var operations = Operations(root);
            var review = Path.Combine(operations, "review.json");
            var journal = Path.Combine(operations, "journal.json");
            OperationFiles.Write(review, engine.Preview(authority.AppId, authority.ProviderIdentityHash, [file], true));
            var applied = engine.Apply(review, OperationFiles.HashFile(review), journal);
            var gone = !File.Exists(file);
            var restored = engine.Restore(journal);
            var back = File.Exists(file) && File.ReadAllText(file) == "owned by TrustedInstaller" && Read(file).SequenceEqual(saved);
            check(applied.Status == "applied" && gone && restored.Status == "restored" && back,
                "A reviewed cleanup removes a file owned by TrustedInstaller and Undo puts it back with that owner: applied " + applied.Status + ", gone " + gone + ", undo " + restored.Status + ", back " + back +
                ", reason " + string.Join("; ", applied.Entries.Select(entry => entry.Error).OfType<string>()) + ", undo reason " + string.Join(" | ", restored.Entries.Select(entry => entry.Error).OfType<string>()));
        }
        finally { Directory.Delete(root, true); }
    }

    static bool Closed(string output) => !output.Contains("OPENED", StringComparison.Ordinal) && Regex.IsMatch(output, @"CHECKED [1-9]");

    static string Aces(string sddl, string drop)
    {
        var dacl = sddl[(sddl.IndexOf("D:", StringComparison.Ordinal) + 2)..];
        var sacl = dacl.IndexOf("S:", StringComparison.Ordinal);
        if (sacl >= 0) dacl = dacl[..sacl];
        dacl = dacl[dacl.IndexOf('(')..];
        return Regex.Replace(dacl, @"\(([A-Z]+);([A-Z]*);", match => "(" + match.Groups[1].Value + ";" + Regex.Replace(match.Groups[2].Value, "(" + drop + ")", "") + ";");
    }

    static byte[] Read(string path)
    {
        using var handle = Open(path, 0x20000);
        GetKernelObjectSecurity(handle, 7, null, 0, out var needed);
        var bytes = new byte[needed];
        if (!GetKernelObjectSecurity(handle, 7, bytes, needed, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
        return bytes;
    }

    static string Sddl(string path)
    {
        if (!ConvertSecurityDescriptorToStringSecurityDescriptor(Read(path), 1, 7, out var text, out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try { return Marshal.PtrToStringUni(text) ?? ""; } finally { LocalFree(text); }
    }

    static void SetDacl(string path, string sddl, uint information = 4)
    {
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var descriptor, out var size)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            var bytes = new byte[size];
            Marshal.Copy(descriptor, bytes, 0, (int)size);
            using var handle = Open(path, information == 1 ? 0x80000u : 0x40000u);
            if (!SetKernelObjectSecurity(handle, information, bytes)) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally { LocalFree(descriptor); }
    }

    static SafeFileHandle Open(string path, uint access)
    {
        var handle = CreateFile(path, access, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
        return handle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetKernelObjectSecurity(SafeHandle handle, uint information, [Out] byte[]? descriptor, uint size, out uint needed);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetKernelObjectSecurity(SafeHandle handle, uint information, byte[] descriptor);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool ConvertSecurityDescriptorToStringSecurityDescriptor(byte[] descriptor, uint revision, uint information, out IntPtr text, out uint length);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string text, uint revision, out IntPtr descriptor, out uint size);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
}
