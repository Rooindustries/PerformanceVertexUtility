#if GOVERNOR_TEST_HOOKS
using System.Security.AccessControl;
using System.Security.Principal;
using RooIndustries.Optimizer;

static class TreeDeleteChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = TestFixtures.InheritingRoot("tree-delete");
        var canary = Path.Combine(root, "canary");
        var denied = Path.Combine(root, "denied");
        var deny = new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null), FileSystemRights.ListDirectory | FileSystemRights.ReadAttributes, AccessControlType.Deny);
        try
        {
            Directory.CreateDirectory(canary);
            File.WriteAllText(Path.Combine(canary, "keep.txt"), "canary");
            var original = FileLease.IdentityOf(Path.Combine(canary, "keep.txt"));
            bool Intact() => File.Exists(Path.Combine(canary, "keep.txt")) && FileLease.IdentityOf(Path.Combine(canary, "keep.txt")) == original;

            var plain = Tree(root, "plain");
            FileLease.DeleteTree(plain);
            check(!Directory.Exists(plain) && Intact(), "The deleter removes an ordinary tree and nothing beside it");

            var linkedTarget = Path.Combine(root, "linked-target");
            AliasOwnershipChecks.Junction(linkedTarget, canary);
            FileLease.DeleteTree(linkedTarget);
            check(!Directory.Exists(linkedTarget) && Intact(), "A link at the target is removed as a link and its target is kept");

            var linkedChild = Tree(root, "linked-child");
            AliasOwnershipChecks.Junction(Path.Combine(linkedChild, "a", "link"), canary);
            FileLease.DeleteTree(linkedChild);
            check(!Directory.Exists(linkedChild) && Intact(), "A link inside the tree is removed as a link and its target is kept");

            var linkedAncestor = Path.Combine(root, "linked-ancestor");
            AliasOwnershipChecks.Junction(linkedAncestor, canary);
            check(Refused(() => FileLease.DeleteTree(Path.Combine(linkedAncestor, "keep.txt"))) && Intact(), "A path under a linked folder is refused");

            Directory.CreateDirectory(denied);
            AliasOwnershipChecks.Junction(Path.Combine(denied, "link"), canary);
            var security = new DirectoryInfo(denied).GetAccessControl();
            security.AddAccessRule(deny);
            new DirectoryInfo(denied).SetAccessControl(security);
            check(Refused(() => FileLease.DeleteTree(Path.Combine(denied, "link", "keep.txt"))) && Intact(), "A path under a folder the deleter cannot read is refused");

            var replaced = Tree(root, "replaced");
            var identity = FileLease.IdentityOf(replaced);
            Directory.Move(replaced, Path.Combine(root, "replaced-aside"));
            Directory.CreateDirectory(replaced);
            File.WriteAllText(Path.Combine(replaced, "other.txt"), "other");
            check(Refused(() => FileLease.DeleteTree(replaced, identity)) && File.Exists(Path.Combine(replaced, "other.txt")), "A folder replaced after its identity was recorded is refused");

            var kept = Tree(root, "kept");
            FileLease.DeleteTree(kept, FileLease.IdentityOf(kept), relative => relative is "a" or @"a\x.txt");
            check(File.Exists(Path.Combine(kept, "a", "x.txt")) && !File.Exists(Path.Combine(kept, "a", "y.txt")) && !Directory.Exists(Path.Combine(kept, "b")) && !File.Exists(Path.Combine(kept, "c.txt")),
                "A kept entry and its folders stay while everything else in the tree goes");

            var unreadable = Tree(root, "unreadable");
            AliasOwnershipChecks.Junction(Path.Combine(unreadable, "a", "link"), canary);
            DenyReading(Path.Combine(unreadable, "c.txt"), link: false);
            DenyReading(Path.Combine(unreadable, "a", "link"), link: true);
            FileLease.DeleteTree(unreadable);
            check(!Directory.Exists(unreadable) && Intact(), "A file and a link that deny reading their contents are still removed, and the link target is kept");

            var held = Tree(root, "held");
            var heldIdentity = FileLease.IdentityOf(held);
            using (FileLease.Hold(held, heldIdentity))
                check(Refused(() => Directory.Move(held, held + "-aside")) && Directory.Exists(held), "A held folder cannot be moved aside");
            Directory.Move(held, held + "-aside");
            Directory.CreateDirectory(held);
            check(Refused(() => FileLease.Hold(held, heldIdentity).Dispose()), "Holding a folder replaced after its identity was recorded is refused");

            foreach (var keep in new Func<string, bool>?[] { null, relative => relative is "a" or @"a\x.txt" })
            {
                var orders = 0;
                for (var order = 0; ; order++)
                {
                    var tree = Tree(root, "order-" + (keep is null ? "all" : "kept") + "-" + order);
                    var step = 0;
                    var swapped = false;
                    var ancestorHeld = true;
                    Exception? stopped = null;
                    TestStorage.DeleteStep = (parent, name) =>
                    {
                        if (step++ != order) return;
                        var volume = parent.IndexOf(@"}\", StringComparison.Ordinal);
                        if (!parent.StartsWith(@"\\?\Volume{", StringComparison.Ordinal) || volume < 0) throw new InvalidOperationException("The walk named its folder in an unexpected form: " + parent);
                        var folder = Path.Combine(Path.GetPathRoot(root)!, parent[(volume + 2)..]);
                        var child = Path.Combine(folder, name);
                        var aside = Path.Combine(root, "aside-" + Guid.NewGuid().ToString("N"));
                        if (Directory.Exists(child)) Directory.Move(child, aside); else File.Move(child, aside);
                        AliasOwnershipChecks.Junction(child, canary);
                        swapped = true;
                        try { Directory.Move(folder, aside + "-parent"); ancestorHeld = false; } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { ancestorHeld = true; }
                    };
                    try { FileLease.DeleteTree(tree, null, keep); }
                    catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException) { stopped = error; }
                    finally { TestStorage.DeleteStep = null; }
                    if (!swapped)
                    {
                        if (orders == 0) Console.WriteLine("The walk stopped before its first step: " + stopped);
                        break;
                    }
                    orders++;
                    check(Intact() && ancestorHeld, "A link swapped in at step " + order + (keep is null ? "" : " of a kept tree") + " never reaches its target and the folder being walked cannot be moved");
                }
                check(orders >= 6, "The swap reached every step of the walk (" + orders + " orders)");
            }
        }
        finally
        {
            TestStorage.DeleteStep = null;
            if (Directory.Exists(denied))
            {
                var security = new DirectoryInfo(denied).GetAccessControl();
                security.RemoveAccessRuleSpecific(deny);
                new DirectoryInfo(denied).SetAccessControl(security);
            }
            foreach (var link in Directory.EnumerateDirectories(root, "*", new EnumerationOptions { RecurseSubdirectories = true, AttributesToSkip = 0 })
                .Where(path => (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0).OrderByDescending(path => path.Length).ToArray())
                Directory.Delete(link);
            Directory.Delete(root, true);
        }
    }

    private static string Tree(string root, string name)
    {
        var tree = Path.Combine(root, name);
        Directory.CreateDirectory(Path.Combine(tree, "a"));
        Directory.CreateDirectory(Path.Combine(tree, "b"));
        File.WriteAllText(Path.Combine(tree, "a", "x.txt"), "x");
        File.WriteAllText(Path.Combine(tree, "a", "y.txt"), "y");
        File.WriteAllText(Path.Combine(tree, "b", "z.txt"), "z");
        File.WriteAllText(Path.Combine(tree, "c.txt"), "c");
        return tree;
    }

    private static void DenyReading(string path, bool link)
    {
        using var icacls = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("icacls.exe", "\"" + path + "\" /deny *S-1-5-32-544:(RD)" + (link ? " /L" : "")) { UseShellExecute = false, CreateNoWindow = true })!;
        icacls.WaitForExit();
        if (icacls.ExitCode != 0) throw new InvalidOperationException("The fixture could not deny reading " + path);
    }

    private static bool Refused(Action delete)
    {
        try { delete(); return false; }
        catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or System.ComponentModel.Win32Exception) { return true; }
    }
}
#endif
