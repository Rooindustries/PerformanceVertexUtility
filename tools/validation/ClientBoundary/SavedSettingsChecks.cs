using RooIndustries.Optimizer;

static class SavedSettingsChecks
{
    public static void Run(List<string> failures, string fixture)
    {
        void Soft(bool passed, string message)
        {
            Console.WriteLine((passed ? "PASS " : "FAIL ") + message);
            if (!passed) failures.Add(message);
        }
        string Strand(string path)
        {
            var temporary = OperationFiles.TemporaryPath(path);
            File.Move(path, temporary);
            File.SetLastWriteTimeUtc(temporary, DateTime.UtcNow.AddSeconds(-30));
            return temporary;
        }
        var root = Path.Combine(fixture, "saved-settings");
        Directory.CreateDirectory(root);
        var choices = Path.Combine(root, "windows-choices.json");
        var revision = Guid.NewGuid().ToString("N");
        OperationFiles.Write(choices, new TweakChoiceFile(1, OperationOwner.Current(), revision, []));
        Strand(choices);
        string? read;
        try { read = new TweakChoiceStore(choices).Read().Revision; }
        catch (Exception error) { read = error.GetType().Name; }
        Soft(read == revision, "Saved Windows choices left under their temporary name load from that record");

        var store = Path.Combine(BrandCompatibility.LocalDataRoot, "settings", "custom-windows-settings.json");
        if (!Path.GetFullPath(store).StartsWith(Path.GetDirectoryName(Path.GetFullPath(fixture))! + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) || OperationFiles.WriteStarted<CustomTweakFile>(store))
        {
            Soft(false, "Custom switches checks run in an empty fixture data folder");
            return;
        }
        var constructor = Path.Combine(root, "constructor.json");
        File.WriteAllText(constructor, """{"switches":{"fixture":{"Type":"Registry","Header":"Saved settings fixture","Params":{"Section":"User","Path":"Software\\RooIndustriesSavedSettingsFixture","Name":"Fixture","ValueOn":"1","ValueOff":"0"}}}}""");
        try
        {
            var imported = CustomTweaks.Import(new TweakCatalog(1, "saved-settings-fixture", [], []), constructor).Settings.Select(setting => setting.Id).ToArray();
            Strand(store);
            string[] merged;
            try { merged = CustomTweaks.Merge(new TweakCatalog(1, "saved-settings-fixture", [], [])).Settings.Select(setting => setting.Id).ToArray(); }
            catch (Exception error) { merged = [error.GetType().Name]; }
            Soft(imported.Length == 1 && merged.SequenceEqual(imported), "Custom switches left under their temporary name load from that record");
        }
        finally
        {
            OperationFiles.Delete(store);
        }
    }
}
