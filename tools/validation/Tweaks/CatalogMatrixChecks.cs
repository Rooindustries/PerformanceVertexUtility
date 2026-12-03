using System.Text;
using RooIndustries.Optimizer;

static class CatalogMatrixChecks
{
    private sealed record Context(int Build, string Edition, int? Edge, int Profile);
    public static void Run(string root, TweakCatalog catalog, string output)
    {
        var results = new List<object>(); var failed = 0; var total = 0;
        foreach (var definition in catalog.Settings)
        foreach (var option in definition.Options)
        {
            total++;
            var directory = Path.Combine(root, "matrix-" + total); Directory.CreateDirectory(directory);
            try
            {
                var subset = catalog with { Settings = [definition], Presets = [], Incompatible = null };
                Exercise(directory, subset, [new(definition.Id, option.Id)]);
                results.Add(new { setting = definition.Id, option = option.Id, result = "passed" });
            }
            catch (Exception error) { failed++; results.Add(new { setting = definition.Id, option = option.Id, result = "failed", error = error.Message }); }
            finally { Directory.Delete(directory, true); }
            if (total % 100 == 0) Console.WriteLine($"Catalog choices checked: {total}; failures: {failed}");
        }
        OperationFiles.Write(output, new { settings = catalog.Settings.Length, choices = total, passed = total - failed, failed, results });
        if (total != catalog.Settings.Sum(setting => setting.Options.Length) || failed != 0) throw new InvalidOperationException($"Catalog matrix failed {failed} of {total} choices. See {output}");
        Console.WriteLine($"PASS all {total} catalog choices apply, share ownership, replay and restore in isolated file fixtures");
    }
    public static void Presets(string root, TweakCatalog catalog, string output)
    {
        var results = new List<object>(); var failed = 0; var total = 0; var refused = 0;
        var expectedRefusals = ControlPlanning.HiddenPresets.ToDictionary(id => id, _ => ControlPlanning.HypervisorTogether, StringComparer.Ordinal);
        foreach (var preset in catalog.Presets)
        {
            total++;
            var directory = Path.Combine(root, "preset-" + total); Directory.CreateDirectory(directory);
            try
            {
                var definitions = preset.Selections.Select(selection => catalog.Resolve(selection).Definition).DistinctBy(item => item.Id).ToArray();
                var subset = catalog with { Settings = definitions, Presets = [preset], Incompatible = null };
                Exercise(directory, subset, preset.Selections, preset);
                if (expectedRefusals.ContainsKey(preset.Id)) { failed++; results.Add(new { preset = preset.Id, result = "failed", error = "Applied although this preset must be refused." }); }
                else results.Add(new { preset = preset.Id, choices = preset.Selections.Length, result = "passed" });
            }
            catch (InvalidDataException error) when (expectedRefusals.TryGetValue(preset.Id, out var reason) && error.Message == reason) { refused++; results.Add(new { preset = preset.Id, result = "refused", error = error.Message }); }
            catch (Exception error) { failed++; results.Add(new { preset = preset.Id, result = "failed", error = error.Message }); }
            finally { Directory.Delete(directory, true); }
            if (total % 100 == 0) Console.WriteLine($"Catalog presets checked: {total}; failures: {failed}");
        }
        OperationFiles.Write(output, new { presets = total, passed = total - failed - refused, refused, failed, results });
        if (total != catalog.Presets.Length || failed != 0 || refused != expectedRefusals.Count) throw new InvalidOperationException($"Preset matrix failed {failed} of {total} presets and refused {refused} of {expectedRefusals.Count} expected. See {output}");
        Console.WriteLine($"PASS {total - refused} presets apply, share ownership, replay and restore in isolated file fixtures; {refused} presets hidden from the app are refused as expected");
    }
    private static bool Supported(TweakDefinition definition, TweakOption option, Context context)
    {
        bool Requirement(string text)
        {
            if (text == "legacy-edge") return context.Edge is null;
            if (!text.StartsWith("edge:", StringComparison.Ordinal) && !text.StartsWith("edge-profile:", StringComparison.Ordinal)) return text is "office" or "office16" or "local-session";
            var parts = text.Split(':'); var version = parts[0] == "edge" ? context.Edge : context.Profile;
            return version >= int.Parse(parts[1]) && version <= int.Parse(parts[2]);
        }
        bool Gate(int minimum, int? maximum, string[] editions, string[]? requirements) => context.Build >= minimum && context.Build <= (maximum ?? int.MaxValue) &&
            editions.Any(edition => edition.EndsWith('*') ? context.Edition.StartsWith(edition[..^1], StringComparison.OrdinalIgnoreCase) : string.Equals(edition, context.Edition, StringComparison.OrdinalIgnoreCase)) && (requirements ?? []).All(Requirement);
        return Gate(definition.MinimumBuild, definition.MaximumBuild, definition.Editions, definition.Requirements) &&
            (option.Availability is null || option.Availability.Any(gate => Gate(gate.MinimumBuild, gate.MaximumBuild, gate.Editions, gate.Requirements))) &&
            (option.ValidUntilUtc is null || option.ValidUntilUtc > DateTime.UtcNow);
    }
    private static Context ContextFor(TweakCatalog catalog, TweakSelection[] selections, bool partial, TweakSelection[]? optional)
    {
        var options = selections.Select(catalog.Resolve).ToArray();
        var gates = options.SelectMany(item => item.Option.Availability ?? []).ToArray();
        var builds = options.Select(item => item.Definition.MinimumBuild).Concat(gates.Select(gate => gate.MinimumBuild)).Append(26200).Distinct().OrderDescending();
        var editions = gates.SelectMany(gate => gate.Editions).Concat(options.SelectMany(item => item.Definition.Editions)).Where(edition => edition != "*").Select(edition => edition == "Server*" ? "ServerStandard" : edition.TrimEnd('*')).Prepend("Professional").Append("Enterprise").Distinct();
        var requirements = gates.SelectMany(gate => gate.Requirements ?? []).Concat(options.SelectMany(item => item.Definition.Requirements ?? []));
        var edge = requirements.Where(text => text.StartsWith("edge:", StringComparison.Ordinal) || text.StartsWith("edge-profile:", StringComparison.Ordinal)).Select(text => (int?)int.Parse(text.Split(':')[1])).Append(150).Append(null).Distinct().ToArray();
        var contexts = from build in builds from edition in editions from version in edge select new Context(build, edition, version, version ?? 150);
        return contexts.OrderByDescending(context => options.Count(item => Supported(item.Definition, item.Option, context))).FirstOrDefault(context => partial || options.Where((_, index) => optional?.Contains(selections[index]) != true).All(item => Supported(item.Definition, item.Option, context)))
            ?? throw new InvalidDataException("The preset has no common Windows, edition and product context.");
    }
    private static void Exercise(string directory, TweakCatalog catalog, TweakSelection[] selections, TweakPreset? preset = null)
    {
        var context = ContextFor(catalog, selections, preset?.AvailableOnly == true, preset?.OptionalSelections);
        var expectedSelections = selections.Where(selection => { var item = catalog.Resolve(selection); return Supported(item.Definition, item.Option, context); }).Distinct().ToArray();
        var path = Path.Combine(directory, "fixture.json");
        var store = FileTweakStore.Create(path, context.Build, context.Edition);
        var fixture = CatalogSeed.Seed(OperationFiles.Read<TweakFixture>(path) with { OfficeMajor = 16, EdgeMajor = context.Edge, EdgeProfileMajor = context.Profile }, catalog);
        OperationFiles.Write(path, fixture);
        var originalKeys = ControlValues.From(fixture.Keys);
        var originalControls = fixture.Controls.ToDictionary(item => item.Key, item => item.Value);
        var engine = new TweakEngine(catalog, store);
        TweakApplyResult Apply(string profile, TweakSelection[] choices)
        {
            var review = preset is not null && choices.Length > 0 ? engine.PreviewPreset(profile, preset.Id) : engine.Preview(profile, choices);
            if (choices.Length > 0) Require(review.Selections.OrderBy(item => item.SettingId).SequenceEqual(expectedSelections.OrderBy(item => item.SettingId)), "Preset applicability differs from the independently selected context");
            var file = Path.Combine(directory, review.OperationId + ".json");
            OperationFiles.Write(file, review); var result = engine.Apply(file, OperationFiles.HashFile(file), acceptDataLoss: true);
            var writes = OperationFiles.Read<TweakFixture>(path).Writes;
            var replay = engine.Apply(file, OperationFiles.HashFile(file), acceptDataLoss: true);
            Require(replay.Replayed && OperationFiles.Read<TweakFixture>(path).Writes == writes, "Replay wrote a setting again");
            return result;
        }
        Apply("first", selections);
        foreach (var change in expectedSelections.SelectMany(selection => catalog.Resolve(selection).Option.Changes).SelectMany(store.Resolve)) AssertRegistry(store.Read(change.Address with { KeyPath = change.Address.KeyPath.Replace("{user-sid}", fixture.Context.Owner.UserSid, StringComparison.Ordinal) }).Value, change);
        var applied = OperationFiles.Read<TweakFixture>(path);
        Apply("second", selections);
        Require(OperationFiles.Read<TweakFixture>(path).Writes == applied.Writes, "A shared owner wrote the same value again");
        Apply("first", []);
        Require(OperationFiles.Read<TweakFixture>(path).Writes == applied.Writes, "Removing one owner reverted a shared value");
        Apply("second", []);
        var restored = OperationFiles.Read<TweakFixture>(path);
        Require(restored.State?.Profiles.Length == 0 && restored.State.Held.Length == 0 && restored.State.Controls?.Length == 0, "Restored profiles retained ownership");
        Require(ControlValues.Equal(ControlValues.From(restored.Keys), originalKeys), "Registry restore differs from independently seeded bytes, types or keys");
        Require(originalControls.All(item => restored.Controls.TryGetValue(item.Key, out var actual) && actual.Same(item.Value)), "Native-control fixture restore differs from original state");
    }
    private static void Require(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private static void AssertRegistry(RegistryValueData? actual, TweakAssignment change)
    {
        if (change.Token is { } token)
        {
            var text = actual is { Type: 1 } ? Encoding.Unicode.GetString(actual.Bytes).TrimEnd('\0') : "";
            var parts = text.Split(';', StringSplitOptions.RemoveEmptyEntries);
            Require(parts.Contains("Unrelated=kept") && (token.Value is null ? !parts.Any(part => part.StartsWith(token.Name + "=", StringComparison.Ordinal)) : parts.Contains(token.Name + "=" + token.Value)), "Token selection changed unrelated data or did not match its requested field");
        }
        else if (change.Bits is { } bits) Require(actual is { Type: 4, Bytes.Length: 4 } && (BitConverter.ToUInt32(actual.Bytes) & bits.Mask) == bits.Value && (BitConverter.ToUInt32(actual.Bytes) & ~bits.Mask) == (0xa5a55a5au & ~bits.Mask), "Bit selection changed unrelated flags");
        else
        {
            var expected = change.Dword is { } dword ? new RegistryValueData(change.Address.ValueName!, 4, BitConverter.GetBytes(dword)) : change.Value;
            Require(expected is null ? actual is null : actual is not null && actual.Type == expected.Type && actual.Bytes.SequenceEqual(expected.Bytes), "Applied registry type or bytes differ from the requested catalog value");
        }
    }
}
