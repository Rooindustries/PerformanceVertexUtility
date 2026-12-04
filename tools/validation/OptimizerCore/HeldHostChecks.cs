using System.Diagnostics;
using System.Text.Json;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class HeldHostChecks
{
    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-held-host-" + Guid.NewGuid().ToString("N"));
        using var probe = H.Start(["--probe-ready"]);
        try
        {
            if (probe.StandardOutput.ReadLine() != "ready") throw new InvalidOperationException("The held host fixture did not become ready.");
            var original = Oracle.Memory(probe.Handle);
            var memory = original == 2 ? 3u : 2u;
            var store = new ProcessPolicyStore(root);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(), Name = "Disposable held host rule",
                Enabled = false, MatchMode = "path", ExecutablePath = Environment.ProcessPath!, ExecutableHash = null, CpuSelection = null,
                Controls = new() { ["memoryPriority"] = JsonSerializer.SerializeToElement(memory) },
            };
            store.Save(rule);
            var program = Path.GetFileName(Environment.ProcessPath);
            var host = new ProcessPolicyHost(store, process => !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
            host.Tick();
            store.Save(rule with { Enabled = true });
            using (new FileStream(store.StatePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (RooIndustriesFileReplace.Defer())
                host.Tick();
            var unsaved = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Count;
            check(Oracle.Memory(probe.Handle) == original && unsaved == 0,
                "A control waits while another program holds host.json, so Windows never changes before its recovery record is saved");
            using (RooIndustriesFileReplace.Defer()) host.Tick();
            var saved = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Where(instance => instance.Status == "active").ToArray();
            check(Oracle.Memory(probe.Handle) == memory && saved.Length == 1 && File.Exists(saved[0].JournalPath),
                "The next check applies the control once host.json is free, with its recovery record saved first");

            var before = File.ReadAllBytes(store.StatePath);
            Exception? stopped = null;
            using (new FileStream(store.StatePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                try { new ProcessPolicyHost(store, process => !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase)).Run(CancellationToken.None, TimeSpan.FromSeconds(6)); }
                catch (Exception failure) { stopped = failure; }
            }
            var log = File.ReadAllText(Path.Combine(root, "logs", "governor.log"));
            var named = "Another program kept " + store.StatePath + " open";
            Console.WriteLine("Held host.json past the limit: " + stopped?.Message);
            check(log.Contains("A governor check failed", StringComparison.Ordinal) && log.Contains(named, StringComparison.Ordinal)
                && stopped is IOException && stopped.Message.Contains(named, StringComparison.Ordinal) && File.ReadAllBytes(store.StatePath).SequenceEqual(before)
                && Oracle.Memory(probe.Handle) == original,
                "A governor whose host.json stays held past about 2 s logs the lock, restores its process, fails its stop with the real error and leaves the saved record whole");

            var relinquishing = new ProcessPolicyHost(store, process => !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
            for (var attempt = 0; attempt < 10 && Oracle.Memory(probe.Handle) != memory; attempt++) { relinquishing.Tick(); Thread.Sleep(300); }
            var outside = memory == 4u ? 5u : 4u;
            bool left;
            PolicyInstance record;
            using (new FileStream(store.StatePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                for (var round = 0; round < 8; round++)
                {
                    Oracle.SetMemory(probe.Handle, outside);
                    Thread.Sleep(2200);
                    using (RooIndustriesFileReplace.Defer()) relinquishing.Tick();
                    if (Oracle.Memory(probe.Handle) == outside) break;
                }
                Oracle.SetMemory(probe.Handle, memory);
                store.Save(rule with { Enabled = false });
                using (RooIndustriesFileReplace.Defer()) relinquishing.Tick();
                record = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Last(instance => instance.Field == "memoryPriority");
                left = OperationFiles.Read<ProcessControlJournal>(record.JournalPath).Changes.Any(change => change.Status == "leftAsSet");
            }
            Console.WriteLine($"Relinquished restore under a held host.json: left={left} savedRelinquished={record.Relinquished} memory={Oracle.Memory(probe.Handle)}");
            check((!left || record.Relinquished) && (record.Relinquished || Oracle.Memory(probe.Handle) == original),
                "A governor that gives a field back to another program only does so after host.json records it");

            store.Save(rule with { Enabled = true });
            var stepping = new ProcessPolicyHost(store, process => !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
            for (var attempt = 0; attempt < 10 && Oracle.Memory(probe.Handle) != memory; attempt++) { stepping.Tick(); Thread.Sleep(300); }
            var state = OperationFiles.Read<PolicyHostState>(store.StatePath);
            var stepped = state.Instances.Last(instance => instance.Field == "memoryPriority" && instance.Status == "active");
            (stepped.Status, stepped.ErrorKind, stepped.Relinquished) = ("conflict", "keepsChanging", false);
            OperationFiles.Write(store.StatePath, state);
            stepping = new ProcessPolicyHost(store, process => !string.Equals(Path.GetFileName(process.ExecutablePath), program, StringComparison.OrdinalIgnoreCase));
            store.Save(rule with { Enabled = false });
            using (new FileStream(store.StatePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                var held = DateTime.UtcNow.AddSeconds(1.5);
                while (DateTime.UtcNow < held)
                {
                    using (RooIndustriesFileReplace.Defer()) stepping.Tick();
                    Thread.Sleep(200);
                }
                record = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Single(instance => instance.JournalPath == stepped.JournalPath);
                left = OperationFiles.Read<ProcessControlJournal>(record.JournalPath).Changes.Any(change => change.Status == "leftAsSet");
            }
            Console.WriteLine($"Recorded step-back under a held host.json: left={left} savedRelinquished={record.Relinquished} memory={Oracle.Memory(probe.Handle)}");
            check(!left && !record.Relinquished && Oracle.Memory(probe.Handle) == memory,
                "A recorded step-back keeps the field while host.json is held, instead of giving it back unrecorded");
            var expired = 0;
            for (var waited = Stopwatch.StartNew(); waited.Elapsed < TimeSpan.FromSeconds(20) && !left;)
            {
                Thread.Sleep(200);
                try { using (RooIndustriesFileReplace.Defer()) stepping.Tick(); }
                catch (IOException failure) when (failure.Message.Contains("Another program kept " + store.StatePath, StringComparison.Ordinal)) { expired++; }
                record = OperationFiles.Read<PolicyHostState>(store.StatePath).Instances.Single(instance => instance.JournalPath == stepped.JournalPath);
                left = OperationFiles.Read<ProcessControlJournal>(record.JournalPath).Changes.Any(change => change.Status == "leftAsSet");
            }
            check(left && record.Relinquished && expired <= 1, $"Once host.json is free the step-back is recorded, then the field is given back: left={left} expired={expired}");
        }
        finally
        {
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(root)) Directory.Delete(root, true);
            using var markers = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            markers?.DeleteValue(PolicyRootSecurity.MarkerName(root), false);
            markers?.DeleteValue(PolicyRootSecurity.MarkerName(root) + PolicyRootSecurity.ProtectedAtSuffix, false);
        }
        check(!Directory.Exists(root), "The held host.json fixture removes its process, rules and records");
    }
}
