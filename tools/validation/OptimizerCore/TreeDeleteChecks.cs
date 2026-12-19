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
        Exception? runFailure = null;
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

            var deniedChild = Path.Combine(denied, "child");
            Directory.CreateDirectory(deniedChild);
            File.WriteAllText(Path.Combine(deniedChild, "keep.txt"), "denied");
            var security = new DirectoryInfo(denied).GetAccessControl();
            security.AddAccessRule(deny);
            new DirectoryInfo(denied).SetAccessControl(security);
            check(Refused(() => FileLease.DeleteTree(Path.Combine(deniedChild, "keep.txt"))) && File.Exists(Path.Combine(deniedChild, "keep.txt")), "A path under a folder the deleter cannot read is refused");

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

            var matched = Tree(root, "matched");
            var listed = FileLease.Entries(matched);
            File.AppendAllText(Path.Combine(matched, "a", "x.txt"), " changed");
            File.WriteAllText(Path.Combine(matched, "b", "new.txt"), "new");
            AliasOwnershipChecks.Junction(Path.Combine(matched, "b", "link"), canary);
            var left = FileLease.DeleteMatching(matched, listed);
            check(left.Contains(@"a\x.txt") && left.Contains(@"b\new.txt") && left.Contains(@"b\link") && Intact() && File.Exists(Path.Combine(matched, "a", "x.txt")) && File.Exists(Path.Combine(matched, "b", "new.txt")) && !File.Exists(Path.Combine(matched, "a", "y.txt")) && !File.Exists(Path.Combine(matched, "b", "z.txt")) && !File.Exists(Path.Combine(matched, "c.txt")),
                "Only entries that still match their listing are deleted and the changed, new or linked ones are named as kept");

            var whole = Tree(root, "whole");
            var wholeLeft = FileLease.DeleteMatching(whole, FileLease.Entries(whole));
            check(wholeLeft.Count == 0 && !Directory.Exists(whole), "A tree that still matches its listing is removed and nothing is named as kept");

            var writing = Tree(root, "writing");
            var writingListed = FileLease.Entries(writing);
            List<string>? writingLeft = null;
            var writingError = "";
            using (new FileStream(Path.Combine(writing, "c.txt"), FileMode.Open, FileAccess.Write, FileShare.ReadWrite))
                try { writingLeft = FileLease.DeleteMatching(writing, writingListed); } catch (System.ComponentModel.Win32Exception error) { writingError = ": " + error.Message; }
            check(writingLeft is { Count: 2 } && writingLeft.Contains("") && writingLeft.Contains("c.txt") && File.Exists(Path.Combine(writing, "c.txt")) && !Directory.Exists(Path.Combine(writing, "a")) && !Directory.Exists(Path.Combine(writing, "b")),
                "A file another program holds open for writing is named as kept while the rest of the tree is removed" + writingError);

            var refusing = Tree(root, "refusing");
            var refusingListed = FileLease.Entries(refusing);
            var refusingFile = new FileInfo(Path.Combine(refusing, "c.txt"));
            var refusingFolder = new DirectoryInfo(refusing);
            var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            var noDelete = new FileSystemAccessRule(admins, FileSystemRights.Delete, AccessControlType.Deny);
            var noChildDelete = new FileSystemAccessRule(admins, FileSystemRights.DeleteSubdirectoriesAndFiles, AccessControlType.Deny);
            var fileSecurity = refusingFile.GetAccessControl();
            var folderSecurity = refusingFolder.GetAccessControl();
            List<string>? refusingLeft = null;
            var refusingError = "";
            Exception? treeFailure = null;
            try
            {
                fileSecurity.AddAccessRule(noDelete);
                refusingFile.SetAccessControl(fileSecurity);
                folderSecurity.AddAccessRule(noChildDelete);
                refusingFolder.SetAccessControl(folderSecurity);
                refusingLeft = FileLease.DeleteMatching(refusing, refusingListed);
            }
            catch (System.ComponentModel.Win32Exception error) { refusingError = ": " + error.Message; }
            catch (Exception error)
            {
                treeFailure = error;
                throw;
            }
            finally
            {
                try
                {
                    fileSecurity.RemoveAccessRuleSpecific(noDelete);
                    refusingFile.SetAccessControl(fileSecurity);
                    folderSecurity.RemoveAccessRuleSpecific(noChildDelete);
                    refusingFolder.SetAccessControl(folderSecurity);
                }
                catch (Exception error) when (treeFailure is not null)
                {
                    throw new AggregateException("The tree delete checks failed and their cleanup was not complete.", treeFailure, error);
                }
            }
            check(refusingLeft is { Count: 2 } && refusingLeft.Contains("") && refusingLeft.Contains("c.txt") && File.Exists(refusingFile.FullName) && !Directory.Exists(Path.Combine(refusing, "a")) && !Directory.Exists(Path.Combine(refusing, "b")),
                "A file the deleter is refused access to is named as kept while the rest of the tree is removed" + refusingError);

            var unreadable = Tree(root, "unreadable");
            AliasOwnershipChecks.Junction(Path.Combine(unreadable, "a", "link"), canary);
            DenyReading(Path.Combine(unreadable, "c.txt"), link: false);
            DenyReading(Path.Combine(unreadable, "a", "link"), link: true);
            FileLease.DeleteTree(unreadable);
            check(!Directory.Exists(unreadable) && Intact(), "A file and a link that deny reading their contents are still removed, and the link target is kept");

            var shared = Tree(root, "shared");
            using (new FileStream(Path.Combine(shared, "c.txt"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                check(!Refused(() => FileLease.DeleteTree(shared)) && !File.Exists(Path.Combine(shared, "c.txt")) && !Directory.Exists(shared),
                    "A tree with a file another program holds open is reported removed only once its names are gone");

            var big = Path.Combine(root, "big");
            Directory.CreateDirectory(big);
            for (var index = 0; index <= 100000; index++) File.Create(Path.Combine(big, index.ToString("D6") + ".txt")).Dispose();
            File.WriteAllText(Path.Combine(big, "keep.txt"), "keep");
            var sealedBig = !Refused(() => FileLease.DeleteTree(big, FileLease.IdentityOf(big), relative => relative == "keep.txt"));
            check(sealedBig && Directory.GetFileSystemEntries(big).SequenceEqual([Path.Combine(big, "keep.txt")]), "A folder with more than 100,000 entries is walked to the end, keeping only what was asked");
            check(!Refused(() => FileLease.DeleteTree(big)) && !Directory.Exists(big), "A folder that held more than 100,000 entries is removed");

            var emptied = Path.Combine(root, "emptied");
            Directory.CreateDirectory(emptied);
            File.WriteAllText(Path.Combine(emptied, "late.txt"), "late");
            check(!FileLease.DeleteEmptyFolder(emptied) && File.Exists(Path.Combine(emptied, "late.txt")), "Removing an empty folder that gained a file leaves the folder and the file");
            File.Delete(Path.Combine(emptied, "late.txt"));
            check(FileLease.DeleteEmptyFolder(emptied) && !Directory.Exists(emptied), "An empty folder is removed on its own");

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
        catch (Exception error)
        {
            runFailure = error;
            throw;
        }
        finally
        {
            var cleanupFailures = new List<Exception>();
            try
            {
                TestStorage.DeleteStep = null;
                if (Directory.Exists(denied))
                {
                    var security = new DirectoryInfo(denied).GetAccessControl();
                    security.RemoveAccessRuleSpecific(deny);
                    new DirectoryInfo(denied).SetAccessControl(security);
                }
            }
            catch (Exception error) { cleanupFailures.Add(error); }
            try { FileLease.DeleteTree(root); }
            catch (Exception error) { cleanupFailures.Add(error); }
            if (cleanupFailures.Count != 0) throw new AggregateException("The tree delete checks" + (runFailure is null ? " cleanup was not complete." : " failed and their cleanup was not complete."), runFailure is null ? cleanupFailures : cleanupFailures.Prepend(runFailure));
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
        if (!icacls.WaitForExit(RooIndustriesJobChild.ChildDeadline)) throw new TimeoutException("icacls did not deny reading " + path + " within " + RooIndustriesJobChild.ChildDeadline / 1000 + " s (" + RooIndustriesJobChild.Ended(icacls) + ").");

        if (icacls.ExitCode != 0) throw new InvalidOperationException("The fixture could not deny reading " + path);
    }

    private static bool Refused(Action delete)
    {
        try { delete(); return false; }
        catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or System.ComponentModel.Win32Exception) { return true; }
    }
}
#endif
