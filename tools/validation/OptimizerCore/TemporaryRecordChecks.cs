using System.Diagnostics;
using System.Text.Json;
using Microsoft.Win32;
using RooIndustries.Optimizer;
using H = DataRootHarness;

static class TemporaryRecordChecks
{
    public static void Run(Action<bool, string> check)
    {
        var label = "roo-industries-temporary-records-" + Guid.NewGuid().ToString("N");
        var parent = Path.Combine(Path.GetTempPath(), label);
        var store = new ProcessPolicyStore(Path.Combine(parent, "process-rules"));
        using var probe = H.Start(["--probe-ready"]);
        try
        {
            probe.StandardOutput.ReadLine();
            var engine = new ProcessControlEngine(_ => false);
            (string Preview, string Hash, string Journal) Review(string folder, string priority)
            {
                var directory = Path.Combine(parent, "operations", folder);
                var preview = Path.Combine(directory, "preview.json");
                var desired = new Dictionary<string, JsonElement>
                {
                    ["cpuPriority"] = JsonSerializer.SerializeToElement(priority),
                };
                OperationFiles.Write(preview, engine.Preview(probe.Id, desired));
                return (preview, OperationFiles.HashFile(preview), Path.Combine(directory, "journal.json"));
            }
            string Strand(string journal, int seconds)
            {
                var temporary = OperationFiles.TemporaryPath(journal);
                File.Move(journal, temporary);
                File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
                return temporary;
            }
            string Priority()
            {
                probe.Refresh();
                return probe.PriorityClass.ToString();
            }

            probe.PriorityClass = ProcessPriorityClass.BelowNormal;
            var inherited = Review("adopt-" + Guid.NewGuid().ToString("N"), "BelowNormal");
            engine.Adopt(inherited.Preview, inherited.Hash, inherited.Journal);
            Strand(inherited.Journal, -30);
            var refused = false;
            try { engine.Adopt(inherited.Preview, inherited.Hash, inherited.Journal); }
            catch (InvalidDataException) { refused = true; }
            check(refused, "Adopt refuses a control whose record was left under a temporary name, not record it again");

            probe.PriorityClass = ProcessPriorityClass.Normal;
            var once = Review("process-" + Guid.NewGuid().ToString("N"), "BelowNormal");
            engine.Apply(once.Preview, once.Hash, once.Journal);
            var temporary = Strand(once.Journal, 600);
            var rule = new SavedProcessRule
            {
                SchemaVersion = 1, RuleId = Guid.NewGuid().ToString("N"), Owner = OperationOwner.Current(),
                Name = "Disposable claimed rule", Enabled = true, MatchMode = "path", ExecutableHash = null,
                ExecutablePath = Environment.ProcessPath!, CpuSelection = null,
                Controls = new() { ["cpuPriority"] = JsonSerializer.SerializeToElement("AboveNormal") },
            };
            string? Refusal()
            {
                try { store.Save(rule); }
                catch (InvalidOperationException error) { return error.Message; }
                store.Delete(rule.RuleId);
                return null;
            }
            var unsure = Refusal();
            check(unsure?.Contains(OperationFiles.Finishing, StringComparison.Ordinal) == true,
                "A rule over a control whose Apply once record is still being written is refused: the app cannot tell yet"
                + " | got: " + unsure);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
            var held = Refusal();
            check(held?.StartsWith("Undo the Apply once change", StringComparison.Ordinal) == true,
                "A rule over a control whose Apply once record was left under a temporary name waits for that Undo"
                + " | got: " + held);

            var game = Path.Combine("game-session-" + Guid.NewGuid().ToString("N"), "session", "games");
            var session = Review(Path.Combine(game, probe.Id + "-0", "cpuPriority"), "AboveNormal");
            engine.Apply(session.Preview, session.Hash, session.Journal);
            Strand(session.Journal, -30);
            var undone = engine.RestoreApplyOnce(once.Journal, parent, null);
            var after = Priority();
            check(undone.Status == "restored" && undone.Changes.Single().Status == "restored" && after == "Normal",
                "Undo of an Apply once change first puts back a game session change saved under a temporary name | got: "
                + undone.Status + " " + undone.Changes.Single().Status + " " + after);
        }
        finally
        {
            if (!probe.HasExited) probe.Kill();
            probe.WaitForExit();
            if (Directory.Exists(parent)) Directory.Delete(parent, true);
            using var markers = Registry.LocalMachine.OpenSubKey(PolicyRootSecurity.MarkerKey, true);
            var marker = PolicyRootSecurity.MarkerName(store.Root);
            markers?.DeleteValue(marker, false);
            markers?.DeleteValue(marker + PolicyRootSecurity.ProtectedAtSuffix, false);
        }
        check(!Directory.Exists(parent), "Temporary record validation removes its process, rules and records");
    }
}
