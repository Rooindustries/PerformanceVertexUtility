using System.Text.Json;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite
{
    public static class App
    {
        public static Services.Fixture Operations { get; set; } = null!;
    }
}
namespace RooIndustries.OptimizationSuite.Services
{
    public sealed record WindowsTweakReview(TweakPlan Plan, string Path, string Hash);
    public sealed class Fixture
    {
        public static ViewModels.WindowsTweaksViewModel OpenPage() { var model = new ViewModels.WindowsTweaksViewModel(); model.SelectedSection = model.AllSettings; return model; }
        public TweakCatalog Catalog { get; }
        public TweakChoiceStore Choices { get; }
        public FileTweakStore Windows { get; }
        public TweakEngine Engine { get; }
        public bool Missing { get; set; } = true;
        public bool FailRead { get; set; }
        public bool FailApply { get; set; }
        public string? RefuseAt { get; set; }
        public TweakFixture? Held { get; set; }
        public Func<RegistryAddress, Exception?>? RegistryReadError { get; set; }
        public Func<ControlAddress, Exception?>? ControlReadError { get; set; }
        public Func<RegistryAddress, RegistryValueData, bool>? WriteRefused { get; set; }
        public TweakRecovery? Recovery { get; set; }
        public int Applies { get; private set; }
        public int Previews { get; private set; }
        public int RecoveryReads { get; private set; }
        public int OwnershipPreviews { get; private set; }
        public TweakSelection[]? LastPreviewSelections { get; private set; }
        public Func<Task>? BeforePreview { get; set; }
        public Action? AfterApply { get; set; }
        private readonly string _root;
        public Fixture(string root, TweakCatalog? catalog = null, int build = 26200, string edition = "Professional")
        {
            _root = root; Directory.CreateDirectory(root);
            var address = new RegistryAddress("CurrentUser", "Registry64", @"Software\RooIndustriesUiModelFixture", "value", "Enabled");
            var setting = new TweakDefinition("setting", "Office setting", "Apps", "Fixture", 10240, 26200, ["*"], "none",
                [new("on", "On", [new(address, 1)]), new("off", "Off", [new(address, 0)])], [new("Fixture", "fixture", "isolated UI validation")]);
            Catalog = catalog ?? new(1, "fixture", [setting], [new("fixture-preset", "Fixture preset", [new("setting", "off")])]);
            Choices = new(Path.Combine(root, "settings", "choices.json")); Windows = FileTweakStore.Create(Path.Combine(root, "windows.json"), build, edition);
            if (catalog is not null)
            {
                var path = Path.Combine(root, "windows.json");
                OperationFiles.Write(path, OperationFiles.Read<TweakFixture>(path) with { EdgeMajor = 150, EdgeProfileMajor = 150, OfficeMajor = 16 });
            }
            Engine = new(Catalog, new FaultingStore(Path.Combine(root, "windows.json"), this));
        }
        public Fixture WithProtectionControls()
        {
            var path = Path.Combine(_root, "windows.json"); var data = OperationFiles.Read<TweakFixture>(path);
            var mitigations = new ControlAddress("mitigations", "system", "policy"); var launch = new ControlAddress("boot-configuration", "current", "hypervisorlaunchtype");
            data.Controls[mitigations.Key] = new(mitigations, "mitigations:fixture", "fixture-binding", MitigationControl.Snapshot(null, null, null), "Fixture mitigations");
            data.Controls[launch.Key] = new(launch, "boot-configuration:fixture", "fixture-binding", ControlValues.From(1), "Fixture boot configuration");
            var updates = new ControlAddress("service", "wuauserv", "running"); var addresses = Catalog.Settings.Single(setting => setting.Id == "windows.baef2bd52b7956ed").Options[0].Controls![0].Address;
            data.Controls[updates.Key] = new(updates, "service:wuauserv", "fixture-binding", ControlValues.From(true), "Fixture service");
            data.Controls[addresses.Key] = new(addresses, "firewall-blocklist:fixture", "fixture-binding", ControlValues.From(new { enabled = false, addresses = Array.Empty<string>() }), "Fixture addresses");
            OperationFiles.Write(path, data); return this;
        }
        public TweakEngine EngineFor(TweakCatalog catalog) => new(catalog, new FaultingStore(Path.Combine(_root, "windows.json"), this));
        sealed class FaultingStore(string path, Fixture fixture) : FileTweakStore(path), ITweakStore
        {
            protected override TweakFixture Load() => fixture?.Held ?? base.Load();
            public new TweakRead Read(RegistryAddress address) => fixture.RegistryReadError?.Invoke(address) is { } error ? throw error : base.Read(address);
            public new TweakControlRead ReadControl(ControlAddress address) => fixture.ControlReadError?.Invoke(address) is { } error ? throw error : base.ReadControl(address);
            protected override void Write(TweakFixture data, TweakRead before, RegistryValueData? after, List<TweakCreatedKey> created)
            {
                if (after is not null && fixture.WriteRefused?.Invoke(before.Address, after) == true) throw new UnauthorizedAccessException("Access is denied.");
                base.Write(data, before, after, created);
            }
        }
        public Task<TweakCatalogResult> ReadWindowsTweakCatalogAsync(bool fresh = false) { var catalog = OwnershipPreviews > 0 && OwnershipCatalog is { } owned ? owned : Catalog; return Task.FromResult(new TweakCatalogResult(catalog, catalog.Digest)); }
        public Func<Task>? BeforeChoices { get; set; }
        public async Task<TweakChoiceFile> ReadWindowsChoicesAsync()
        {
            if (BeforeChoices is { } wait) await wait();
            return Choices.Read();
        }
        public Task<TweakChoiceFile> SaveWindowsChoicesAsync(TweakCatalog catalog, string id, TweakSelection[] selections, string? revision)
        {
            using var change = DataGeneration.BeginChange();
            return Task.FromResult(Choices.Save(catalog, id, selections, revision));
        }
        public Action? BeforeSave { get; set; }
        public Action? AfterSave { get; set; }
        public bool FailPutBack { get; set; }
        public Task<(TweakChoiceFile Saved, TweakChoiceKept Kept)> SaveWindowsChoicesKeepingAsync(TweakCatalog catalog, string id, TweakSelection[] selections, string? revision, bool keepEmpty = false)
        {
            BeforeSave?.Invoke();
            using var change = DataGeneration.BeginChange();
            var saved = Choices.Save(catalog, id, selections, revision, out var kept, keepEmpty);
            AfterSave?.Invoke();
            return Task.FromResult((saved, kept));
        }
        public Exception? FolderLeft { get; private set; }
        public Task<bool> PutBackWindowsChoicesAsync(TweakChoiceKept kept)
        {
            if (FailPutBack) return Task.FromException<bool>(new IOException("Controlled put-back failure"));
            using var change = DataGeneration.BeginChange();
            var putBack = Choices.PutBack(kept, out var folderLeft); FolderLeft = folderLeft; return Task.FromResult(putBack);
        }
        public Task<TweakRecovery> ReadWindowsRecoveryAsync(bool fresh = false)
        {
            RecoveryReads++;
            return FailRead
                ? Task.FromException<TweakRecovery>(new IOException("Controlled recovery read failure"))
                : Task.FromResult(Recovery ?? new TweakRecovery(Windows.ReadState(), null, null));
        }
        public event Action<TweakInspection, long>? WindowsTweaksPartial;
        public (TweakInspection Inspection, long Generation)? PendingWindowsTweaks { get; private set; }
        public Func<Task>? BeforeStatus { get; set; }
        public Func<Task>? AfterStatus { get; set; }
        public Func<TweakInspection, TweakInspection>? TransformStatus { get; set; }
        public Func<TweakPlan, TweakPlan>? TransformPlan { get; set; }
        public int StatusReads { get; private set; }
        public bool AllowOwnership { get; set; }
        public TweakCatalog? OwnershipCatalog { get; set; }
        public string OwnershipId { get; set; } = "file-permissions-0123456789abcdef";
        public void RaisePartial(TweakInspection partial, long generation) { PendingWindowsTweaks = (partial, generation); WindowsTweaksPartial?.Invoke(partial, generation); }
        public async Task<TweakInspection> ReadWindowsTweaksAsync(bool fresh = false, bool streamed = true)
        {
            if (BeforeStatus is not null) await BeforeStatus();
            PendingWindowsTweaks = null;
            StatusReads++;
            var inspection = Engine.Detect();
            if (AfterStatus is not null) await AfterStatus();
            if (TransformStatus is not null) inspection = TransformStatus(inspection);
            return Missing ? inspection with { Settings = [new("setting", "Office setting", false, [], [], "A supported Microsoft Office installation could not be identified.", [])] } : inspection;
        }
        public bool FailChangedRead { get; set; }
        public List<string[]> ChangedReads { get; } = [];
        public Task<TweakInspection> ReadChangedWindowsTweaksAsync(string[] ids)
        {
            ChangedReads.Add(ids);
            if (FailChangedRead) return Task.FromException<TweakInspection>(new IOException("Controlled changed settings read failure"));
            var inspection = Engine.Detect(only: ids.ToHashSet());
            return Task.FromResult(TransformStatus is null ? inspection : TransformStatus(inspection));
        }
        public async Task<WindowsTweakReview> PreviewWindowsTweaksAsync(string id, TweakSelection[] selections)
        {
            Previews++;
            LastPreviewSelections = selections;
            if (BeforePreview is not null) await BeforePreview();
            var plan = Engine.Preview(id, selections); var path = Path.Combine(_root, plan.OperationId + ".json"); OperationFiles.Write(path, plan);
            return new(TransformPlan is null ? plan : TransformPlan(plan), path, OperationFiles.HashFile(path));
        }
        public async Task<TweakApplyResult> ApplyWindowsTweaksAsync(WindowsTweakReview review, bool accepted, Func<Task>? beforeChange = null)
        {
            Applies++;
            if (RefuseAt == "check") throw new InvalidOperationException(AppLog.FullLanguageRequired);
            if (beforeChange is not null) await beforeChange();
            if (RefuseAt == "helper") throw new InvalidOperationException(AppLog.Refusal("Windows control helper exited 1: FULL_LANGUAGE_REQUIRED")!);
            if (FailApply) throw new IOException("Controlled native apply failure");
            using (DataGeneration.BeginChange()) { var result = (OwnershipPreviews > 0 && OwnershipCatalog is { } owned ? EngineFor(owned) : Engine).Apply(review.Path, review.Hash, accepted); AfterApply?.Invoke(); return result; }
        }
        public Task<JsonElement> RecoverWindowsTweaksAsync(string hash, bool scripted) => throw new InvalidOperationException("Unexpected recovery call");
        public Task<WindowsTweakReview> PreviewOwnershipAsync(string path)
        {
            OwnershipPreviews++;
            if (!AllowOwnership) throw new InvalidOperationException("Unexpected ownership call");
            using (DataGeneration.BeginChange())
            {
                var plan = OwnershipCatalog is { } owned ? EngineFor(owned).Preview(OwnershipId, owned.Presets[^1].Selections) : Engine.Preview(OwnershipId, [new("setting", "on")]); var file = Path.Combine(_root, plan.OperationId + ".json"); OperationFiles.Write(file, plan);
                return Task.FromResult(new WindowsTweakReview(plan, file, OperationFiles.HashFile(file)));
            }
        }
    }
}
