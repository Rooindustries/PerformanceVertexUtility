using RooIndustries.Optimizer;

static class RecordDeleteChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-record-deletes-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(root, "downloads");
        var address = new ControlAddress("download-blocker", "fixture:" + path, "blocked");
        var receipt = path + ".blocker.json";
        var store = new WindowsControlStore();
        string Block()
        {
            store.Write(store.Read(address), ControlValues.From(true));
            var copy = OperationFiles.TemporaryPath(receipt);
            File.Copy(receipt, copy);
            File.SetLastWriteTimeUtc(copy, DateTime.UtcNow.AddMinutes(-1));
            return copy;
        }
        try
        {
            Directory.CreateDirectory(root);
            Block();
            store.Write(store.Read(address), ControlValues.From(false));
            var found = true;
            try { OperationFiles.Read<DownloadBlockerReceipt>(receipt); } catch (FileNotFoundException) { found = false; }
            check(!found && !File.Exists(receipt), "Undoing the download blocker deletes its receipt for good, and a finished copy of it never brings it back");
            var copy = Block();
            var failed = false;
            using (new FileStream(copy, FileMode.Open, FileAccess.Read, FileShare.Read))
                try { store.Write(store.Read(address), ControlValues.From(false)); } catch (IOException) { failed = true; }
            string kept;
            try { kept = OperationFiles.Read<DownloadBlockerReceipt>(receipt).Phase; } catch (FileNotFoundException) { kept = "missing"; }
            check(failed && File.Exists(receipt) && kept == "restoring", "When a copy of the download blocker's receipt is held open, undo fails and keeps the receipt, and a later read returns the receipt, not the copy: " + kept);
        }
        finally
        {
            try { if (Directory.Exists(path) && store.Read(address) is var current && (current.Value.GetBoolean() || current.LostLease)) store.Write(current, ControlValues.From(false)); }
            finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        }
        check(!Directory.Exists(root), "Record delete validation removes its folders");
    }
}
