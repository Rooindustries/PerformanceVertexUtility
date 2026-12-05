using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using RooIndustries.Optimizer;

static class RecordStateChecks
{
    private enum Step { Create, Partial, Complete, Publish, Settle }

    public static void Run(Action<bool, string> check)
    {
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-record-states-" + Guid.NewGuid().ToString("N"));
        try
        {
            EveryOrder(check, Path.Combine(root, "orders"));
            Parity(check, Path.Combine(root, "parity"));
        }
        finally { if (Directory.Exists(root)) Directory.Delete(@"\\?\" + root, true); }
        check(!Directory.Exists(root), "Record state validation removes its folders");
    }

    private static void EveryOrder(Action<bool, string> check, string folder)
    {
        var path = Path.Combine(folder, "record.json");
        Step[] writer = [Step.Create, Step.Partial, Step.Complete, Step.Publish];
        var (orders, events, failures, seen) = (0, 0, new List<string>(), new HashSet<string>());
        foreach (var prior in new[] { false, true })
        for (var a = 0; a <= writer.Length; a++)
        for (var b = 0; b <= writer.Length; b++)
        foreach (var order in Interleave(a, b))
        for (var settle = -1; settle <= order.Length; settle++)
        {
            orders++;
            if (Directory.Exists(folder)) Directory.Delete(folder, true);
            Directory.CreateDirectory(folder);
            var temporaries = new string?[2];
            var created = new List<string>();
            string? published = null;
            if (prior) { File.WriteAllText(path, "{\"writer\":\"earlier\"}"); published = "earlier"; }
            var position = new int[2];
            var sequence = new List<(int Writer, Step Step)>();
            foreach (var writerIndex in order) sequence.Add((writerIndex, writer[position[writerIndex]++]));
            if (settle >= 0) sequence.Insert(settle, (-1, Step.Settle));
            var trace = string.Join(" ", sequence.Select(item => item.Step == Step.Settle ? "settle" : "AB"[item.Writer] + "." + item.Step)) + (prior ? " (record saved before)" : "");
            foreach (var (writerIndex, step) in sequence)
            {
                var name = writerIndex >= 0 ? "AB"[writerIndex].ToString() : "";
                switch (step)
                {
                    case Step.Create:
                        temporaries[writerIndex] = OperationFiles.TemporaryPath(path);
                        File.WriteAllBytes(temporaries[writerIndex]!, []);
                        created.Add(temporaries[writerIndex]!);
                        break;
                    case Step.Partial: File.WriteAllText(temporaries[writerIndex]!, "{\"writer\":"); break;
                    case Step.Complete: File.WriteAllText(temporaries[writerIndex]!, "{\"writer\":\"" + name + "\"}"); break;
                    case Step.Publish:
                        File.Move(temporaries[writerIndex]!, path, true);
                        created.Remove(temporaries[writerIndex]!);
                        published = name;
                        break;
                    case Step.Settle:
                        for (var index = 0; index < created.Count; index++) File.SetLastWriteTimeUtc(created[index], DateTime.UtcNow.AddSeconds(-60 + index));
                        break;
                }
                events++;
                var problem = Verify(path, folder, published, created, seen);
                if (problem is not null && failures.Count < 5) failures.Add(trace + " -> after " + (name.Length > 0 ? name + "." : "") + step + ": " + problem);
            }
        }
        check(failures.Count == 0 && orders > 1000,
            "Every order of two writers' create, write, crash, publish and settle steps, listed after each step, gives the record state the table says ("
            + orders + " orders, " + events + " steps)" + string.Concat(failures.Select(failure => " | " + failure)));
    }

    private static IEnumerable<int[]> Interleave(int a, int b)
    {
        if (a == 0 && b == 0) { yield return []; yield break; }
        if (a > 0) foreach (var rest in Interleave(a - 1, b)) yield return [.. rest, 0];
        if (b > 0) foreach (var rest in Interleave(a, b - 1)) yield return [.. rest, 1];
    }

    private static string? Verify(string path, string folder, string? published, List<string> created, HashSet<string> seen)
    {
        var newest = created.Select(file => new FileInfo(file)).OrderByDescending(file => file.LastWriteTimeUtc).ThenBy(file => file.Name, StringComparer.Ordinal).ToArray();
        bool Fresh(FileInfo file) => DateTime.UtcNow - file.LastWriteTimeUtc < TimeSpan.FromSeconds(5);
        string Text(FileInfo file) => File.ReadAllText(file.FullName);
        var complete = newest.FirstOrDefault(file => Text(file).EndsWith('}'));
        var (state, writer) = published is not null ? (RecordState.Live, published)
            : newest.Any(Fresh) ? (RecordState.Finishing, null)
            : complete is not null ? (RecordState.Recoverable, JsonDocument.Parse(Text(complete)).RootElement.GetProperty("writer").GetString())
            : newest.Length > 0 ? (RecordState.Corrupt, null) : (RecordState.Missing, null);
        var record = OperationFiles.Classify(path, OperationFiles.Complete);
        if (record.State != state) return "classified " + record.State + ", expected " + state;
        if (writer is not null && JsonDocument.Parse(File.ReadAllText(record.Source!)).RootElement.GetProperty("writer").GetString() != writer) return "selected " + record.Source + ", expected writer " + writer;
        var listed = OperationFiles.States(folder, "*.json", OperationFiles.Complete);
        if (listed.Length != (state == RecordState.Missing ? 0 : 1) || listed.Length == 1 && listed[0] != record) return "listed " + string.Join(",", listed.Select(item => item.State));
        var shape = (published ?? "-") + ";" + string.Join(",", newest.Select(file => Text(file).Length + (Fresh(file) ? "f" : "s")));
        if (!seen.Add(shape)) return null;
        var present = state is RecordState.Live or RecordState.Finishing or RecordState.Recoverable;
        if (OperationFiles.Records<JsonElement>(folder, "*.json").Length != (present ? 1 : 0)) return "the record list disagrees with " + state;
        if (OperationFiles.WriteStarted<JsonElement>(path) != present) return "the write-started gate disagrees with " + state;
        if (state is RecordState.Missing or RecordState.Corrupt && OperationFiles.TryReadBytes<JsonElement>(path, out _)) return "a reader read a record that is " + state;
        if (writer is not null && OperationFiles.Read<JsonElement>(path).GetProperty("writer").GetString() != writer) return "a reader read another writer's record";
        if (state == RecordState.Finishing && seen.Add("finishing read"))
        {
            try { OperationFiles.ReadBytes<JsonElement>(path); return "a reader read a record still being written"; }
            catch (FileNotFoundException error) when (!OperationFiles.Absent(error)) { }
        }
        return null;
    }

    private static void Parity(Action<bool, string> check, string parity)
    {
        var folders = new[] { parity, parity + "\\" + new string('d', 100) + "\\" + new string('e', 100) };
        string Write(string folder, string record, string text, int seconds)
        {
            var temporary = OperationFiles.TemporaryPath(Path.Combine(folder, record));
            File.WriteAllText(temporary, text);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(seconds));
            return temporary;
        }
        foreach (var folder in folders)
        {
            Directory.CreateDirectory(folder);
            File.WriteAllText(Path.Combine(folder, "live.json"), "{}");
            Write(folder, "live.json", "{\"older\":true}", -60);
            File.WriteAllText(Path.Combine(folder, "live-while-writing.json"), "{}");
            Write(folder, "live-while-writing.json", "", 600);
            Write(folder, "fresh-empty.json", "", 600);
            Write(folder, "fresh-partial.json", "{\"a\":", 600);
            Write(folder, "fresh-over-settled.json", "{}", -60);
            Write(folder, "fresh-over-settled.json", "{\"b\":", 600);
            Write(folder, "settled.json", "{\"older\":true}", -90);
            Write(folder, "settled.json", "{\"newer\":true}", -60);
            Write(folder, "settled-under-partial.json", "{\"complete\":true}", -90);
            Write(folder, "settled-under-partial.json", "{\"c\":", -60);
            Write(folder, "settled-null.json", "null", -60);
            Write(folder, "stale-partial.json", "{\"d\":", -60);
            File.WriteAllText(Path.Combine(folder, "other.txt"), "{}");
            File.WriteAllText(Path.Combine(folder, OperationFiles.TemporaryPrefix("legacy.json") + "0123abcd.tmp"), "{}");
            File.SetLastWriteTimeUtc(Path.Combine(folder, OperationFiles.TemporaryPrefix("legacy.json") + "0123abcd.tmp"), DateTime.UtcNow.AddSeconds(-60));
        }
        var empty = Directory.CreateDirectory(Path.Combine(parity, "empty")).FullName;
        var unreadable = Directory.CreateDirectory(Path.Combine(parity, "unreadable", "rules")).FullName;
        File.WriteAllText(Path.Combine(unreadable, "live.json"), "{}");
        var decided = folders.ToDictionary(folder => folder, _ => "present");
        decided[empty] = "none";
        decided[Path.Combine(parity, "missing")] = "none";
        decided[unreadable] = "error";
        var everyone = new SecurityIdentifier(WellKnownSidType.WorldSid, null);
        var seen = Directory.CreateDirectory(Path.Combine(parity, "seen")).FullName;
        var locks = new[] { (new DirectoryInfo(unreadable), FileSystemRights.ListDirectory | FileSystemRights.ReadAttributes), (new DirectoryInfo(Path.GetDirectoryName(unreadable)!), FileSystemRights.ListDirectory), (new DirectoryInfo(seen), FileSystemRights.ListDirectory) }
            .Select(item => (folder: item.Item1, rule: new FileSystemAccessRule(everyone, item.Item2, AccessControlType.Deny))).ToArray();
        var deletes = Directory.CreateDirectory(Path.Combine(parity, "deletes")).FullName;
        var undo = Path.Combine(deletes, "undo.json");
        string[] copies = ["undo.json.0123abcd.tmp", "Undo.JSON.89abcdef.tmp", "undo.json.0123456789ABCDEF0123456789abcdef.tmp", OperationFiles.TemporaryPrefix(undo) + "0123abcd.tmp"];
        File.WriteAllText(undo, "{}");
        foreach (var name in copies.Concat(["undo.json.0123ABCD.tmp", "undo.json.tmp", "undo.json.extra.0123abcd.tmp", "other.json.0123abcd.tmp", OperationFiles.TemporaryPrefix("other.json") + "0123abcd.tmp"]))
            File.WriteAllText(Path.Combine(deletes, name), "{}");
        File.SetAttributes(Path.Combine(deletes, copies[0]), FileAttributes.Hidden);
        var removed = new[] { "held-native.json", "free-native.json", "held-shell.json", "free-shell.json" }.Select(name => Path.Combine(deletes, name))
            .Concat(new[] { "seen-native.json", "seen-shell.json" }.Select(name => Path.Combine(seen, name))).ToArray();
        foreach (var record in removed)
        {
            File.WriteAllText(record, "{}");
            File.WriteAllText(record + ".0123abcd.tmp", "{}");
            File.SetLastWriteTimeUtc(record + ".0123abcd.tmp", DateTime.UtcNow.AddSeconds(-60));
        }
        var common = Path.Combine(ChildEnv.RepoRoot(), "backend", "scripts", "BrandCompatibility.Common.ps1");
        var script = ". $env:ROO_INDUSTRIES_COMMON; . $env:ROO_INDUSTRIES_STATE; foreach($folder in ($env:ROO_INDUSTRIES_FOLDERS -split '\\|')){"
            + "@(Get-RooIndustriesOperationStates $folder '*.json')+@(Get-RooIndustriesOperationState (Join-Path $folder 'legacy.json'))|ForEach-Object {"
            + "$_.path+'|'+$_.state+'|'+$(if($_.source){[IO.Path]::GetFileName($_.source)})+'|'+$(if($_.time){$_.time.ToFileTimeUtc()}else{0})}}"
            + ";foreach($folder in ($env:ROO_INDUSTRIES_DECIDE -split '\\|')){'decide|'+$folder+'|'+$(try {$null=Get-RooIndustriesOperationStates $folder '*.json';if(@(Get-RooIndustriesOperationListing $folder '*.json').Count){'present'}else{'none'}} catch {'error'})}"
            + ";Get-RooIndustriesOperationTemporaries $env:ROO_INDUSTRIES_UNDO|ForEach-Object {'copy|'+$_.Name}"
            + ";foreach($item in ($env:ROO_INDUSTRIES_DELETES -split '\\|')){$lease=Lock-RooIndustriesOperation $item;$outcome=$(try {Remove-RooIndustriesOperationRecord $item $lease;'deleted'} catch {'failed'});$lease.Dispose();"
            + "'delete|'+[IO.Path]::GetFileName($item).Replace('-shell','')+'|'+$outcome+'|'+$(if([IO.File]::Exists($item)){'kept'}else{'gone'})+'|'+$(try {@(Get-RooIndustriesOperationTemporaries $item).Count} catch {'unknown'})}";
        var start = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8,
        };
        foreach (var argument in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes("[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);" + script)) })
            start.ArgumentList.Add(argument);
        start.Environment["ROO_INDUSTRIES_COMMON"] = common;
        start.Environment["ROO_INDUSTRIES_STATE"] = Path.Combine(Path.GetDirectoryName(common)!, "OperationState.Common.ps1");
        start.Environment["ROO_INDUSTRIES_UNDO"] = undo;
        start.Environment["ROO_INDUSTRIES_DELETES"] = string.Join("|", removed.Where(record => record.Contains("-shell")));
        start.Environment["ROO_INDUSTRIES_FOLDERS"] = string.Join("|", folders);
        start.Environment["ROO_INDUSTRIES_DECIDE"] = string.Join("|", decided.Keys);
        string output, error;
        HashSet<string> nativeDecided, nativeDeleted;
        var holds = new List<FileStream>();
        try
        {
            foreach (var (folder, rule) in locks) { var acl = folder.GetAccessControl(); acl.AddAccessRule(rule); folder.SetAccessControl(acl); }
            foreach (var record in removed.Where(record => Path.GetFileName(record).StartsWith("held"))) holds.Add(new FileStream(record + ".0123abcd.tmp", FileMode.Open, FileAccess.Read, FileShare.Read));
            using var shell = RooIndustriesJobChild.Start(start);
            shell.Finish(120000, "The PowerShell copy of the classifier");
            (output, error) = (shell.Output, shell.Error);
            nativeDecided = decided.Keys.Select(folder => "decide|" + folder + "|" + Decide(folder)).ToHashSet(StringComparer.OrdinalIgnoreCase);
            nativeDeleted = removed.Where(record => record.Contains("-native")).Select(Remove).ToHashSet(StringComparer.Ordinal);
        }
        finally
        {
            foreach (var hold in holds) hold.Dispose();
            foreach (var (folder, rule) in locks) { var acl = folder.GetAccessControl(); acl.RemoveAccessRule(rule); folder.SetAccessControl(acl); }
        }
        var lines = output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        HashSet<string> Tagged(string tag) => lines.Where(line => line.StartsWith(tag)).ToHashSet(StringComparer.Ordinal);
        var twin = lines.Where(line => !line.StartsWith("decide|") && !line.StartsWith("copy|") && !line.StartsWith("delete|")).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var native = folders.SelectMany(folder => OperationFiles.States(folder, "*.json", OperationFiles.Complete).Append(OperationFiles.Classify(Path.Combine(folder, "legacy.json"), OperationFiles.Complete)))
            .Select(record => record.Path + "|" + record.State + "|" + (record.Source is null ? "" : Path.GetFileName(record.Source)) + "|" + (record.State == RecordState.Missing ? 0 : record.Time.ToFileTimeUtc()))
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        var states = native.Select(line => line.Split('|')[1]).Distinct().Order().ToArray();
        check(twin.SetEquals(native) && states.SequenceEqual(["Corrupt", "Finishing", "Live", "Recoverable"]) && native.Any(line => line.Split('|')[0].Length + 13 > 259),
            "The PowerShell classifier gives every record the same state, source and time as the app's, long paths and an earlier version's leftover included"
            + " | only PowerShell: " + string.Join(", ", twin.Except(native)) + " | only native: " + string.Join(", ", native.Except(twin)) + " | " + error);
        var twinDecided = Tagged("decide|").ToHashSet(StringComparer.OrdinalIgnoreCase);
        check(twinDecided.SetEquals(nativeDecided) && nativeDecided.SetEquals(decided.Select(item => "decide|" + item.Key + "|" + item.Value)),
            "Both classifiers find rules present in the same folders, none in an empty or missing folder, and fail on a folder they cannot list"
            + " | PowerShell: " + string.Join(", ", twinDecided) + " | native: " + string.Join(", ", nativeDecided) + " | " + error);
        var twinCopies = Tagged("copy|");
        var nativeCopies = OperationFiles.Temporaries(undo).Select(file => "copy|" + Path.GetFileName(file)).ToHashSet(StringComparer.Ordinal);
        check(twinCopies.SetEquals(nativeCopies) && nativeCopies.SetEquals(copies.Select(name => "copy|" + name)),
            "Both classifiers count the same files as copies of a record, hidden and differently cased ones included"
            + " | PowerShell: " + string.Join(", ", twinCopies) + " | native: " + string.Join(", ", nativeCopies) + " | " + error);
        var twinDeleted = Tagged("delete|");
        foreach (var (records, expected, label) in new[] {
            (new[] { "held", "free" }, new[] { "delete|held.json|failed|kept|1", "delete|free.json|deleted|gone|0" }, "Both deletes remove every copy of a record before the record, and fail and keep the record when a copy is held open"),
            (new[] { "seen" }, new[] { "delete|seen.json|failed|kept|unknown" }, "Both deletes fail and keep the record when its folder can be seen but not listed") })
        {
            bool Mine(string line) => records.Contains(line.Split('|')[1].Replace(".json", ""));
            var (shell, app) = (twinDeleted.Where(Mine).ToHashSet(StringComparer.Ordinal), nativeDeleted.Where(Mine).ToHashSet(StringComparer.Ordinal));
            check(shell.SetEquals(app) && app.SetEquals(expected), label + " | PowerShell: " + string.Join(", ", shell) + " | native: " + string.Join(", ", app) + " | " + error);
        }
    }

    private static string Remove(string record)
    {
        string outcome;
        try { OperationFiles.Delete(record); outcome = "deleted"; } catch (Exception error) { outcome = error is IOException ? "failed" : error.GetType().Name; }
        string copies;
        try { copies = OperationFiles.Temporaries(record).Count().ToString(); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { copies = "unknown"; }
        return "delete|" + Path.GetFileName(record).Replace("-native", "") + "|" + outcome + "|" + (File.Exists(record) ? "kept" : "gone") + "|" + copies;
    }

    private static string Decide(string folder)
    {
        try { return OperationFiles.States(folder, "*.json", OperationFiles.Complete).Any(record => record.Present) ? "present" : "none"; }
        catch { return "error"; }
    }
}
